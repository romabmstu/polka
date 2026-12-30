import Foundation
import Testing

@MainActor
@Suite struct CalendarTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    @Test func reloadBeforeFirstTickAfterMidnightFollowsToday() {
        let midnight = Date(timeIntervalSince1970: 86_400)
        var dates = AgendaModel.Dates(now: midnight - 1, calendar: calendar)
        let changed = dates.refresh(at: midnight + 1, calendar: calendar)
        #expect(changed)
        #expect(dates.day == midnight)
        let tick = dates.refresh(at: midnight + 30, calendar: calendar)
        #expect(!tick)
        #expect(dates.day == midnight)
    }

    @Test func browsingAnotherDaySurvivesMidnight() {
        let midnight = Date(timeIntervalSince1970: 86_400)
        var dates = AgendaModel.Dates(now: midnight - 60, calendar: calendar)
        let selected = midnight + 86_400
        dates.refresh(at: midnight - 1, showing: selected, calendar: calendar)
        dates.refresh(at: midnight + 1, calendar: calendar)
        #expect(dates.day == selected)
        // Selecting yesterday just after midnight must also take precedence.
        dates.refresh(at: selected + 1, showing: midnight, calendar: calendar)
        #expect(dates.day == midnight)
    }
}
