import AppKit
import Observation
import OSLog
import PolkaCore
import PolkaSystem

/// What is playing and the controls for it.
///
/// Reads real "Now Playing" information through the bundled MediaRemote
/// adapter, so the panel always shows which app it controls. If the adapter
/// is unavailable, it falls back to the keyboard's media keys.
@MainActor
@Observable
final class MediaModel {
    private(set) var nowPlaying: NowPlaying?
    private(set) var artwork: NSImage?
    /// `false` only when the adapter is missing and media keys are not allowed.
    private(set) var canControl = true
    private(set) var usesMediaKeys = false
    private(set) var startMessage: String?
    private(set) var isStartingPlayer = false
    /// Ticks once a second while something plays, to move the progress bar.
    private(set) var clock = Date.now
    /// The player says it is playing, but no sound is coming out: it lost its
    /// connection and is waiting for data, for example.
    private(set) var isStalled = false
    /// The Mac has no network connection while playback is stalled.
    private(set) var isOffline = false

    @ObservationIgnored private let adapter = NowPlayingAdapter(bundle: .main)
    @ObservationIgnored private var session: UUID?
    @ObservationIgnored private var playbackRevision = 0
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var playerLaunch: Task<Void, Never>?
    @ObservationIgnored private var watch = PlaybackWatch()
    @ObservationIgnored private var soundIsOut: Bool?
    @ObservationIgnored private let network = NetworkStatus()
    @ObservationIgnored private let log = Logger(subsystem: "Polka", category: "media")

    /// What the player itself says, true or not.
    var reportsPlaying: Bool { nowPlaying?.isPlaying ?? false }
    /// Music is actually playing.
    var isPlaying: Bool { reportsPlaying && !isStalled }

    /// Position in the track. It stands still while playback is stalled,
    /// whatever the player reports.
    var elapsed: TimeInterval? {
        nowPlaying?.elapsed(at: isStalled ? (watch.quietSince ?? clock) : clock)
    }

    var progress: Double? {
        guard let duration = nowPlaying?.duration, duration > 0, let elapsed = elapsed else { return nil }
        return min(max(elapsed / duration, 0), 1)
    }

    func start() {
        guard session == nil else { return }
        network.start()
        guard let adapter else {
            usesMediaKeys = true
            canControl = MediaKeys.isAllowed
            log.error("MediaRemote adapter not found in the app bundle; using media keys")
            return
        }
        let id = UUID()
        session = id
        adapter.start { [weak self] item in
            Task { @MainActor in
                guard let self, self.session == id else { return }
                self.apply(item)
            }
        }
    }

    func stop() {
        session = nil
        adapter?.stop()
        playerLaunch?.cancel()
        playerLaunch = nil
        isStartingPlayer = false
        apply(nil)
    }

    private func apply(_ item: NowPlaying?) {
        playbackRevision += 1
        if item?.appBundleIdentifier != nowPlaying?.appBundleIdentifier || item?.title != nowPlaying?.title {
            watch = PlaybackWatch()
            soundIsOut = nil
        }
        if item?.artwork != nowPlaying?.artwork || item?.title != nowPlaying?.title {
            artwork = item?.artwork.flatMap(NSImage.init(data:))
        }
        nowPlaying = item
        if item?.appBundleIdentifier == YandexMusicControl.bundleID, item?.isPlaying == true {
            startMessage = nil
        }
        clock = .now
        updateTicker()
    }

    private func updateTicker() {
        checkPlayback()
        if reportsPlaying, ticker == nil {
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    // A Bluetooth disconnect can make the hardware query slow.
                    let running = await Task.detached { AudioActivity.isOutputRunning() }.value
                    guard !Task.isCancelled, self != nil else { return }
                    self?.tick(soundIsOut: running)
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        } else if !reportsPlaying {
            ticker?.cancel()
            ticker = nil
            soundIsOut = nil
        }
    }

    private func tick(soundIsOut: Bool?) {
        self.soundIsOut = soundIsOut
        checkPlayback()
        if !isStalled { clock = .now }
    }

    /// Compares what the player says with what can be heard.
    private func checkPlayback() {
        let state = watch.update(
            reportsPlaying: reportsPlaying,
            playbackRate: nowPlaying?.playbackRate ?? 1,
            soundIsOut: soundIsOut)
        let stalled = state == .stalled
        let offline = stalled && !network.isOnline
        if stalled != isStalled {
            isStalled = stalled
            log.info("Playback \(stalled ? "stalled" : "resumed", privacy: .public)")
        }
        if offline != isOffline { isOffline = offline }
    }

    // MARK: Commands

    func playPause() { send(.togglePlayPause, key: .playPause) }
    func next() { send(.nextTrack, key: .next) }
    func previous() { send(.previousTrack, key: .previous) }
    func play() { send(.play, key: .playPause, onlyIf: !reportsPlaying) }
    func pause() { send(.pause, key: .playPause, onlyIf: reportsPlaying) }

    func seek(to fraction: Double) {
        guard let adapter, fraction.isFinite, var item = nowPlaying, let duration = item.duration, duration > 0 else {
            return
        }
        let target = duration * min(max(fraction, 0), 1)
        item.elapsedTime = target
        item.timestamp = .now
        perform(prediction: item) { try await adapter.seek(to: target) }
    }

    private func send(_ command: NowPlayingAdapter.Command, key: MediaKeys.Key, onlyIf condition: Bool = true) {
        guard condition else { return }
        if let adapter {
            var prediction = nowPlaying
            let stalledSince = isStalled ? watch.quietSince : nil
            switch command {
            case .togglePlayPause: prediction?.setPlaying(!reportsPlaying, stalledSince: stalledSince)
            case .play: prediction?.setPlaying(true)
            case .pause: prediction?.setPlaying(false, stalledSince: stalledSince)
            case .previousTrack, .nextTrack: prediction = nil
            }
            perform(prediction: prediction) { try await adapter.send(command) }
        } else if MediaKeys.isAllowed {
            MediaKeys.press(key)
        } else {
            MediaKeys.requestPermission()
        }
    }

    /// A failed command can undo only its own prediction. A fresh report
    /// from the player or a more recent user action takes precedence.
    private func perform(prediction: NowPlaying?, command: @escaping @Sendable () async throws -> Void) {
        let previous = nowPlaying
        if let prediction {
            playbackRevision += 1
            nowPlaying = prediction
            clock = .now
            updateTicker()
        }
        let revision = playbackRevision
        Task { [weak self, log] in
            do {
                try await command()
            } catch {
                log.error("Media command failed: \(error.localizedDescription, privacy: .private)")
                guard let self, prediction != nil, playbackRevision == revision else { return }
                apply(previous)
            }
        }
    }

    // MARK: Apps

    /// Starts the preferred player when nothing is playing.
    func openPlayer(bundleID: String) {
        guard !bundleID.isEmpty, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    func playPreferredPlayer(bundleID: String) {
        guard !isStartingPlayer else { return }
        guard bundleID == YandexMusicControl.bundleID else {
            openPlayer(bundleID: bundleID)
            return
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            startMessage = String(localized: "The selected player could not be found.")
            return
        }
        guard MediaKeys.isAllowed else {
            // Opening a player does not require Accessibility access. Keep it
            // usable even if macOS has a stale or denied permission entry.
            openPlayer(bundleID: bundleID)
            MediaKeys.requestPermission()
            startMessage = String(localized: "Allow Accessibility access for Polka, then press play again.")
            return
        }
        startMessage = nil
        isStartingPlayer = true
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        playerLaunch = Task { [weak self] in
            guard let self else { return }
            do {
                let application = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
                guard !Task.isCancelled else { return }
                let result = await YandexMusicControl.start(pid: application.processIdentifier)
                guard !Task.isCancelled else { return }
                self.isStartingPlayer = false
                if nowPlaying?.appBundleIdentifier == bundleID && reportsPlaying { return }
                switch result {
                case .started, .alreadyPlaying: self.startMessage = nil
                case .permissionRequired: self.startMessage = String(localized: "Allow Accessibility access for Polka, then press play again.")
                case .notReady: self.startMessage = String(localized: "Could not start Yandex Music. Open the player and check that a track is selected.")
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.isStartingPlayer = false
                self.startMessage = String(localized: "The selected player could not be opened.")
            }
        }
    }

    /// Brings the app that is playing to the front.
    func showPlayingApp() {
        guard let id = nowPlaying?.appBundleIdentifier,
            let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
        else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    static func appName(bundleID: String) -> String? {
        guard !bundleID.isEmpty, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return nil
        }
        return FileManager.default.displayName(atPath: url.path(percentEncoded: false))
            .replacingOccurrences(of: ".app", with: "")
    }

    static func appIcon(bundleID: String) -> NSImage? {
        guard !bundleID.isEmpty, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return nil
        }
        return NSWorkspace.shared.icon(forFile: url.path(percentEncoded: false))
    }
}
