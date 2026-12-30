import Darwin
import Foundation

public struct CommandResult: Sendable {
    public let exitStatus: Int32
    public let output: String
    public let errorOutput: String

    public var succeeded: Bool { exitStatus == 0 }
}

public enum CommandError: Error, Equatable {
    case launchFailed(String)
    case timedOut
    case outputTooLarge
    case pipeFailed
    case failed(status: Int32, message: String)
}

/// Runs system tools without a shell.
///
/// The executable is an absolute path and arguments are passed as a list, so
/// nothing a user types can be interpreted by a shell. The environment is
/// reduced to a fixed `PATH` and an English locale to keep output parseable.
public struct CommandRunner: Sendable {
    public init() {}

    public func run(
        _ executable: String,
        _ arguments: [String],
        input: String? = nil,
        timeout: Duration = .seconds(20)
    ) async throws -> CommandResult {
        try Task.checkCancellation()
        let job = Job(executable: executable, arguments: arguments)
        return try await withTaskCancellationHandler {
            try await job.start(input: input, timeout: timeout)
        } onCancel: {
            job.cancel()
        }
    }

    /// Like `run`, but throws when the tool exits with a non-zero status.
    @discardableResult
    public func runChecked(
        _ executable: String,
        _ arguments: [String],
        input: String? = nil,
        timeout: Duration = .seconds(20)
    ) async throws -> CommandResult {
        let result = try await run(executable, arguments, input: input, timeout: timeout)
        guard result.succeeded else {
            let message = result.errorOutput.isEmpty ? result.output : result.errorOutput
            throw CommandError.failed(status: result.exitStatus, message: message.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return result
    }
}

/// One serial queue owns the child, its pipes and the continuation. No pipe
/// operation may block this queue, including when the tool stops reading stdin.
private final class Job: @unchecked Sendable {
    private let queue = DispatchQueue(label: "io.github.romabmstu.Polka.command")
    private let process = Process()
    private let stdout = Pipe()
    private let stderr = Pipe()
    private var readers: [DispatchSourceRead] = []
    private var writer: DispatchSourceWrite?
    private var input = Data()
    private var output = Data()
    private var errorOutput = Data()
    private var failure: (any Error)?
    private var continuation: CheckedContinuation<CommandResult, any Error>?
    private var timer: Task<Void, Never>?
    private static let maximumOutput = 4 * 1024 * 1024

    init(executable: String, arguments: [String]) {
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8"]
        process.standardOutput = stdout
        process.standardError = stderr
    }

    func start(input: String?, timeout: Duration) async throws -> CommandResult {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                if let failure {
                    continuation.resume(throwing: failure)
                    return
                }
                self.continuation = continuation
                let stdin = input.map { _ in Pipe() }
                if let stdin { process.standardInput = stdin }
                else { process.standardInput = FileHandle.nullDevice }
                process.terminationHandler = { [self] _ in
                    queue.async { self.finish() }
                }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    self.continuation = nil
                    continuation.resume(throwing: CommandError.launchFailed(error.localizedDescription))
                    return
                }
                timer = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    self?.stop(with: CommandError.timedOut)
                }
                watch(stdout)
                watch(stderr)
                if let stdin, let input { write(input, to: stdin.fileHandleForWriting) }
            }
        }
    }

    func cancel() { stop(with: CancellationError()) }

    private func stop(with error: any Error) {
        queue.async { self.abort(error) }
    }

    private func abort(_ error: any Error) {
        guard failure == nil else { return }
        failure = error
        guard process.isRunning else { return }
        process.terminate()
        // Escalate only for the direct child if graceful termination failed.
        queue.asyncAfter(deadline: .now() + .milliseconds(500)) { [weak self] in
            guard let self, self.continuation != nil, self.process.isRunning else { return }
            let pid = self.process.processIdentifier
            if pid > 0 { _ = Darwin.kill(pid, SIGKILL) }
        }
    }

    private func watch(_ pipe: Pipe) {
        let handle = pipe.fileHandleForReading
        let fd = handle.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { abort(CommandError.pipeFailed); return }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let index = readers.count
        readers.append(source)
        // Keep the descriptor alive until dispatch has removed its event source.
        // The termination handler can still drain this handle after EOF.
        source.setCancelHandler { withExtendedLifetime(handle) {} }
        source.setEventHandler { [weak self] in
            guard let self, self.continuation != nil else { return }
            if self.drain(pipe) { self.readers[index].cancel() }
        }
        source.resume()
    }

    /// Drain data already in the pipe. An inherited descriptor in a descendant
    /// must not keep us waiting for EOF after the direct child has exited.
    private func drain(_ pipe: Pipe) -> Bool {
        guard failure == nil else { return true }
        let fd = pipe.fileHandleForReading.fileDescriptor
        var buffer = [UInt8](repeating: 0, count: 32 * 1024)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count == 0 { return true }
            if count < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN { return false }
                abort(CommandError.pipeFailed)
                return true
            }
            let size = pipe === stdout ? output.count : errorOutput.count
            guard count <= Self.maximumOutput - size else {
                abort(CommandError.outputTooLarge)
                return true
            }
            if pipe === stdout { output.append(buffer, count: count) }
            else { errorOutput.append(buffer, count: count) }
        }
    }

    private func write(_ text: String, to handle: FileHandle) {
        let fd = handle.fileDescriptor
        guard fcntl(fd, F_SETNOSIGPIPE, 1) != -1, fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else {
            abort(CommandError.pipeFailed)
            return
        }
        input = Data(text.utf8)
        let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
        writer = source
        source.setCancelHandler { try? handle.close() }
        source.setEventHandler { [weak self] in
            guard let self, self.continuation != nil else { return }
            if !self.input.isEmpty {
                let written = self.input.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
                if written < 0 {
                    let code = errno
                    if code == EAGAIN || code == EINTR { return }
                    self.writer?.cancel()
                    if code != EPIPE { self.abort(CommandError.pipeFailed) }
                    return
                }
                self.input.removeFirst(written)
            }
            if self.input.isEmpty { self.writer?.cancel() }
        }
        source.resume()
    }

    private func finish() {
        guard let continuation else { return }
        self.continuation = nil
        process.terminationHandler = nil
        timer?.cancel()
        writer?.cancel()
        for reader in readers { reader.cancel() }
        _ = drain(stdout)
        _ = drain(stderr)
        if let failure {
            continuation.resume(throwing: failure)
        } else {
            continuation.resume(returning: CommandResult(
                exitStatus: process.terminationStatus,
                output: String(decoding: output, as: UTF8.self),
                errorOutput: String(decoding: errorOutput, as: UTF8.self)))
        }
    }
}
