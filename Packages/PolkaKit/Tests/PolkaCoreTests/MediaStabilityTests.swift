import Foundation
import Testing

@testable import PolkaCore

@Suite struct MediaStabilityTests {
    @Test func positionSurvivesPauseAndResume() {
        let start = Date(timeIntervalSince1970: 100)
        var item = NowPlaying(
            bundleIdentifier: "test", title: "Song", duration: 300, elapsedTime: 15,
            timestamp: start, isPlaying: true, playbackRate: 1.5)
        item.setPlaying(false, at: start + 10)
        #expect(item.elapsed(at: start + 100) == 30)
        item.setPlaying(true, at: start + 300)
        #expect(item.elapsed(at: start + 310) == 45)
        item.setPlaying(false, at: start + 400, stalledSince: start + 310)
        #expect(item.elapsed(at: start + 410) == 45)
    }

    @Test func ignoresUnsupportedTimesWithoutDiscardingTheTrack() throws {
        let line = #"{"type":"data","payload":{"bundleIdentifier":"test","title":"Song","durationMicros":1e100,"elapsedTimeMicros":-100,"playing":true}}"#
        guard case .update(let item?) = NowPlaying.parse(line: Data(line.utf8)) else {
            Issue.record("Missing track")
            return
        }
        #expect(item.title == "Song")
        #expect(item.duration == nil)
        #expect(item.elapsedTime == nil)
    }
}
