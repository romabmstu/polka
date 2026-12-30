import Foundation
import Testing

@testable import PolkaSystem

@Suite struct CommandRunnerTests {
    private let runner = CommandRunner()

    @Test func capturesOutputAndStatus() async throws {
        let result = try await runner.run("/bin/echo", ["hello", "$HOME"])
        #expect(result.succeeded)
        #expect(result.output == "hello $HOME\n")
    }

    @Test func passesInput() async throws {
        let result = try await runner.run("/bin/cat", [], input: "piped")
        #expect(result.output == "piped")
    }

    @Test func reportsFailure() async throws {
        await #expect(throws: CommandError.self) {
            try await runner.runChecked("/usr/bin/false", [])
        }
    }

    @Test func timesOut() async throws {
        await #expect(throws: CommandError.timedOut) {
            try await runner.run("/bin/sleep", ["5"], timeout: .milliseconds(200))
        }
    }

    @Test func handlesLargeOutput() async throws {
        // Far more than a pipe buffer holds; must not deadlock.
        let result = try await runner.run("/usr/bin/seq", ["1", "200000"])
        #expect(result.output.hasSuffix("200000\n"))
    }

    @Test func cancelledBeforeLaunch() async {
        let job = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await runner.run("/bin/echo", ["cancelled"])
        }
        await #expect(throws: CancellationError.self) { try await job.value }
    }

    @Test func cancellingAnActiveCommandIsNotASuccessfulExit() async throws {
        let job = Task { try await runner.run("/bin/sleep", ["3"]) }
        try await Task.sleep(for: .milliseconds(100))
        job.cancel()
        await #expect(throws: CancellationError.self) { try await job.value }
    }

    @Test func timeoutAlsoCoversACommandIgnoringTermination() async {
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: CommandError.timedOut) {
            try await runner.run("/usr/bin/perl", ["-e", "$SIG{TERM}='IGNORE'; sleep 4"], timeout: .milliseconds(250))
        }
        #expect(start.duration(to: clock.now) < .seconds(3))
    }

    @Test func capturesBothStreamsWhileWritingLargeInput() async throws {
        let input = String(repeating: "a", count: 200_000)
        let result = try await runner.runChecked(
            "/usr/bin/perl", ["-e", "print STDERR 'b' x 200000; print while <STDIN>"], input: input)
        #expect(result.output.utf8.count == input.utf8.count)
        #expect(result.errorOutput.utf8.count == 200_000)
    }

    @Test func oversizedOutputIsNeverReportedAsComplete() async {
        await #expect(throws: CommandError.outputTooLarge) {
            _ = try await runner.runChecked("/usr/bin/perl", ["-e", "print 'x' x 5000000"])
        }
    }

    @Test func stalledInputCannotDelayTimeout() async {
        let start = ContinuousClock.now
        await #expect(throws: CommandError.timedOut) {
            _ = try await runner.run("/bin/sleep", ["4"], input: String(repeating: "x", count: 250_000),
                                     timeout: .milliseconds(200))
        }
        #expect(start.duration(to: .now) < .seconds(3))
    }

    @Test func anInheritedPipeDoesNotKeepACommandAlive() async throws {
        let start = ContinuousClock.now
        let result = try await runner.runChecked("/bin/sh", ["-c", "sleep 4 & echo done"])
        #expect(result.output == "done\n")
        #expect(start.duration(to: .now) < .seconds(3))
    }
}
