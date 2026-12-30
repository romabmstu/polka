import Foundation
import Testing
import os

@testable import PolkaSystem

@Suite struct MediaStabilityTests {
    @Test func missingDeviceCannotFallBackToDefaultOutput() {
        #expect(throws: AudioOutputs.Failure.self) {
            try OutputVolume.set(percent: 10, on: 0)
        }
    }

    @Test func dropsOnlyTheOversizedLine() {
        var buffer = NowPlayingAdapter.StreamBuffer(limit: 4)
        let a = buffer.append(Data("a\nbc".utf8))
        let b = buffer.append(Data("de\n12345".utf8))
        let c = buffer.append(Data("6\nz\n".utf8))
        #expect(a == [Data("a".utf8)])
        #expect(b == [Data("bcde".utf8)])
        #expect(c == [Data("z".utf8)])
    }

    @Test func invalidPositionIsRejectedBeforeRunningTheHelper() async {
        let fake = URL(filePath: "/nonexistent")
        let adapter = NowPlayingAdapter(script: fake, framework: fake)
        for value in [Double.nan, .infinity, .greatestFiniteMagnitude, -1] {
            await #expect(throws: NowPlayingAdapter.Failure.invalidPosition) {
                try await adapter.seek(to: value)
            }
        }
    }

    /// The first helper finishes shutting down after the second one starts.
    /// Neither its final data nor its exit should affect the new stream.
    @Test func lateExitCannotClearTheReplacementStream() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appending(path: "helper.pl")
        let source = #"""
            $| = 1;
            chdir $ARGV[0] or die;
            alarm 8;
            sub emit { print '{"type":"data","payload":{"bundleIdentifier":"test","title":"'.$_[0].'"}}'."\n"; }
            if (!-e "started") {
                open(my $marker, ">", "started") or die;
                $SIG{TERM} = sub {
                    until (-e "next") { select undef, undef, undef, 0.01; }
                    emit("stale");
                    open(my $finished, ">", "finished") or die;
                    exit 0;
                };
                emit("first");
                sleep 6;
            } else {
                emit("second");
                open(my $go, ">", "next") or die;
                until (-e "finished") { select undef, undef, undef, 0.01; }
                select undef, undef, undef, 0.2;
                emit("live");
                sleep 6;
            }
            """#
        try Data(source.utf8).write(to: script)
        let adapter = NowPlayingAdapter(script: script, framework: directory)
        defer { adapter.stop() }
        let titles = OSAllocatedUnfairLock(initialState: [String]())
        adapter.start { item in titles.withLock { $0.append(item?.title ?? "stopped") } }
        for _ in 0..<150 {
            if titles.withLock({ !$0.isEmpty }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(titles.withLock { $0 } == ["first"])
        adapter.stop()
        adapter.start { item in titles.withLock { $0.append(item?.title ?? "stopped") } }
        for _ in 0..<150 {
            if titles.withLock({ $0.contains("live") }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(titles.withLock { $0 } == ["first", "second", "live"])
    }
}
