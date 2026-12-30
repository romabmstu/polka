import AppKit
import Observation
import OSLog
import PolkaCore
import PolkaSystem

protocol UpdateSource: Sendable {
    func latest(on channel: UpdateChannel) async throws -> UpdateManifest
    func prepare(_ manifest: UpdateManifest, bundleIdentifier: String) async throws -> URL
}

extension Updater: UpdateSource {}

@MainActor
@Observable
final class UpdateModel {
    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(UpdateManifest)
        case downloading(UpdateManifest)
        case failed(String)
    }

    private(set) var state: State = .idle
    private(set) var lastChecked: Date?

    let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    let currentBuild = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0

    /// Called when a build newer than the last announced one shows up.
    @ObservationIgnored var onNewUpdate: (UpdateManifest) -> Void = { _ in }
    @ObservationIgnored var beforeInstall: () async throws -> Void = {}
    @ObservationIgnored private var announcedBuild = 0
    @ObservationIgnored private var checkSequence = 0
    @ObservationIgnored private let updater: (any UpdateSource)?
    @ObservationIgnored private var schedule: Task<Void, Never>?
    @ObservationIgnored private let log = Logger(subsystem: "Polka", category: "updates")

    init() {
        updater = (Bundle.main.object(forInfoDictionaryKey: "PolkaUpdatePublicKey") as? String).map {
            Updater(publicKey: $0)
        }
        Task.detached(priority: .background) { Updater.removeLeftovers() }
    }

    init(updater: any UpdateSource) {
        self.updater = updater
    }

    var available: UpdateManifest? {
        switch state {
        case .available(let manifest), .downloading(let manifest): manifest
        default: nil
        }
    }

    var isInstalling: Bool {
        if case .downloading = state { return true }
        return false
    }

    /// Checks shortly after launch and then every 15 minutes while enabled.
    func startAutomaticChecks(preferences: Preferences) {
        schedule?.cancel()
        guard preferences.checkForUpdatesAutomatically else { return }
        schedule = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            while !Task.isCancelled {
                await self?.check(channel: preferences.updateChannel, quietly: true)
                try? await Task.sleep(for: .seconds(15 * 60))
            }
        }
    }

    func check(channel: UpdateChannel, quietly: Bool = false) async {
        guard let updater else {
            state = .failed(String(localized: "The update key is missing. Reinstall Polka from the official release."))
            return
        }
        guard !isInstalling, !(quietly && state == .checking) else { return }
        checkSequence += 1
        let sequence = checkSequence
        if !quietly { state = .checking }
        defer {
            if sequence == checkSequence, state == .checking { state = .idle }
        }
        do {
            let latest = try await updater.latest(on: channel)
            guard isCurrentCheck(sequence) else { return }
            lastChecked = .now
            if UpdatePolicy.shouldOffer(
                latest, currentBuild: currentBuild, skippedBuild: UpdateRecovery.skippedBuild(), automatic: quietly,
                system: ProcessInfo.processInfo.operatingSystemVersion)
            {
                state = .available(latest)
                if latest.build > announcedBuild {
                    announcedBuild = latest.build
                    onNewUpdate(latest)
                }
            } else {
                state = .upToDate
            }
        } catch UpdateVerifier.Failure.badMetadataSignature {
            guard isCurrentCheck(sequence) else { return }
            state = .failed(String(localized: "The update information could not be verified. Check the official release page."))
        } catch Updater.Failure.badResponse(404) {
            guard isCurrentCheck(sequence) else { return }
            lastChecked = .now
            state = .failed(String(localized: "No signed update is available for this channel. Check the release page or choose another channel."))
        } catch is URLError {
            guard isCurrentCheck(sequence) else { return }
            if quietly, available?.channel == channel { return }
            state = .failed(String(localized: "Could not connect to GitHub. Check your connection and VPN settings, then try again."))
        } catch {
            guard isCurrentCheck(sequence) else { return }
            log.error("Update check failed: \(error.localizedDescription, privacy: .private)")
            state = .failed(String(localized: "Couldn’t check for updates. Check your connection and try again."))
        }
    }

    private func isCurrentCheck(_ sequence: Int) -> Bool {
        guard sequence == checkSequence, !Task.isCancelled else { return false }
        if case .downloading = state { return false }
        return true
    }

    func install() async {
        guard !Task.isCancelled, let updater, case .available(let manifest) = state,
            let id = Bundle.main.bundleIdentifier else { return }
        checkSequence += 1
        state = .downloading(manifest)
        do {
            let app = try await updater.prepare(manifest, bundleIdentifier: id)
            defer { Updater.discardPreparedApp(app) }
            try Task.checkCancellation()
            do {
                try await beforeInstall()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                state = .failed(String(localized: "Could not save tabs, so the update was not installed. Check disk space and permissions, then try again."))
                return
            }
            try Task.checkCancellation()
            try Updater.installAndRelaunch(app, replacing: Bundle.main.bundleURL, newBuild: manifest.build)
        } catch where Task.isCancelled || error is CancellationError {
            state = .available(manifest)
        } catch Updater.Failure.notInstalledInApplications {
            state = .failed(String(localized: "Move Polka to the Applications folder, open it from there and try again."))
        } catch is URLError {
            state = .failed(String(localized: "Could not connect to GitHub. Check your connection and VPN settings, then try again."))
        } catch {
            log.error("Update failed: \(error.localizedDescription, privacy: .private)")
            state = .failed(String(localized: "The update couldn’t be completed. Check Polka in Applications and try again."))
        }
    }

    var hasFailed: Bool {
        if case .failed = state { return true }
        return false
    }

    var versionDescription: String { "\(currentVersion) (\(currentBuild))" }
}
