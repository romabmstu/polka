import Foundation
import PolkaCore

/// Reads "Now Playing" information and sends playback commands for whatever
/// app is playing.
///
/// Since macOS 15.4 only Apple-signed processes may use the MediaRemote
/// framework, so this runs the bundled MediaRemote Adapter inside
/// `/usr/bin/perl` (see `Vendor/MediaRemoteAdapter`). Arguments are fixed;
/// nothing user-provided reaches the process.
public final class NowPlayingAdapter: @unchecked Sendable {
    public enum Failure: Error, Equatable {
        case invalidPosition
    }

    public enum Command: Int, Sendable {
        case play = 0
        case pause = 1
        case togglePlayPause = 2
        case nextTrack = 4
        case previousTrack = 5
    }

    private static let perl = "/usr/bin/perl"
    private let script: URL
    private let framework: URL
    private let runner = CommandRunner()
    /// Guards the mutable state below, which is touched from pipe and
    /// termination callbacks on arbitrary threads.
    private let lock = NSLock()
    private var session: UUID?
    private var process: Process?
    private var buffer = StreamBuffer()
    private var restarts = 0

    /// Looks for the adapter inside an app bundle: the script in Resources and
    /// the framework in Frameworks.
    public convenience init?(bundle: Bundle) {
        guard
            let script = bundle.url(forResource: "mediaremote-adapter", withExtension: "pl"),
            let frameworks = bundle.privateFrameworksURL
        else { return nil }
        let framework = frameworks.appending(path: "MediaRemoteAdapter.framework")
        guard FileManager.default.fileExists(atPath: framework.path(percentEncoded: false)) else { return nil }
        self.init(script: script, framework: framework)
    }

    public init(script: URL, framework: URL) {
        self.script = script
        self.framework = framework
    }

    deinit { stop() }

    /// Starts streaming updates. `onUpdate` receives `nil` when nothing plays.
    /// The helper is restarted if it exits, with a growing delay.
    public func start(onUpdate: @escaping @Sendable (NowPlaying?) -> Void) {
        let id = UUID()
        let started = lock.withLock {
            guard session == nil else { return false }
            session = id
            restarts = 0
            return true
        }
        guard started else { return }
        launch(session: id, onUpdate: onUpdate)
    }

    public func stop() {
        let running = lock.withLock {
            session = nil
            buffer = StreamBuffer()
            defer { process = nil }
            return process
        }
        if let running, running.isRunning { running.terminate() }
    }

    public func send(_ command: Command) async throws {
        try await run(["send", String(command.rawValue)])
    }

    public func seek(to seconds: TimeInterval) async throws {
        guard seconds >= 0, let micros = Int(exactly: (seconds * 1_000_000).rounded()) else {
            throw Failure.invalidPosition
        }
        try await run(["seek", String(micros)])
    }

    private func run(_ arguments: [String]) async throws {
        try await runner.runChecked(
            Self.perl,
            [script.path(percentEncoded: false), framework.path(percentEncoded: false)] + arguments,
            timeout: .seconds(5))
    }

    private func launch(session id: UUID, onUpdate: @escaping @Sendable (NowPlaying?) -> Void) {
        let process = Process()
        process.executableURL = URL(filePath: Self.perl)
        process.arguments = [
            script.path(percentEncoded: false), framework.path(percentEncoded: false),
            "stream", "--no-diff", "--micros", "--debounce=120",
        ]
        process.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        output.fileHandleForReading.readabilityHandler = { [weak self, weak process] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            guard let self, let process else { return }
            let lines = self.lock.withLock {
                self.process === process ? self.buffer.append(chunk) : []
            }
            for line in lines {
                guard case .update(let item) = NowPlaying.parse(line: line) else { continue }
                let current = self.lock.withLock {
                    guard self.process === process else { return false }
                    self.restarts = 0
                    return true
                }
                guard current else { return }
                onUpdate(item)
            }
        }

        let reader = UncheckedBox(output.fileHandleForReading)
        process.terminationHandler = { [weak self] finished in
            reader.value.readabilityHandler = nil
            self?.finished(finished, session: id, onUpdate: onUpdate)
        }

        do {
            // Keep run and registration atomic with respect to stop, early
            // exits, and retries scheduled before a new session started.
            let launched = try lock.withLock {
                guard session == id, self.process == nil else { return false }
                self.process = process
                try process.run()
                return true
            }
            if !launched { reader.value.readabilityHandler = nil }
        } catch {
            reader.value.readabilityHandler = nil
            finished(process, session: id, onUpdate: onUpdate)
        }
    }

    private func finished(_ ended: Process, session id: UUID, onUpdate: @escaping @Sendable (NowPlaying?) -> Void) {
        let attempt: Int? = lock.withLock {
            guard session == id, process === ended else { return nil }
            process = nil
            buffer = StreamBuffer()
            restarts = min(restarts + 1, 9)
            return restarts
        }
        guard let attempt else { return }
        if attempt == 1 { onUpdate(nil) }
        let delay = min(300.0, pow(2.0, Double(attempt)))
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.launch(session: id, onUpdate: onUpdate)
        }
    }

    /// Scan each byte once, even for large artwork. If a line overflows,
    /// skip its entire remainder rather than parsing it as another update.
    struct StreamBuffer {
        private let limit: Int
        private var pending = Data()
        private var dropping = false

        init(limit: Int = 16 * 1024 * 1024) {
            self.limit = limit
        }

        mutating func append(_ chunk: Data) -> [Data] {
            var lines: [Data] = []
            var start = chunk.startIndex
            while start < chunk.endIndex {
                let end = chunk[start...].firstIndex(of: 0x0A) ?? chunk.endIndex
                if !dropping && end - start <= limit - pending.count {
                    pending.append(chunk[start..<end])
                } else {
                    dropping = true
                    pending = Data()
                }
                guard end < chunk.endIndex else { break }
                if !dropping && !pending.isEmpty { lines.append(pending) }
                dropping = false
                pending = Data()
                start = end + 1
            }
            return lines
        }
    }
}

/// Carries a reference across a `@Sendable` boundary where the value is only
/// used in a thread-safe way (here: clearing a file handle's callback).
private final class UncheckedBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
