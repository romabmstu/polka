import AppKit
import Observation
import PolkaSystem

@MainActor
@Observable
final class AgendaModel {
    private(set) var access: CalendarService.Access
    private var dates = Dates()
    var day: Date { dates.day }
    var now: Date { dates.now }
    private(set) var items: [AgendaItem] = []
    private(set) var next: AgendaItem?
    private(set) var calendars: [CalendarInfo] = []

    @ObservationIgnored private let service = CalendarService()
    @ObservationIgnored private let preferences: Preferences
    @ObservationIgnored private var changeToken: NSObjectProtocol?
    @ObservationIgnored private var ticker: Task<Void, Never>?

    init(preferences: Preferences) {
        self.preferences = preferences
        access = service.access
    }

    var isShowingToday: Bool { Calendar.current.isDate(day, inSameDayAs: now) }

    func start() {
        guard ticker == nil else { return }
        reload()
        changeToken = service.observeChanges { [weak self] in self?.reload() }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, self != nil else { return }
                self?.tick()
            }
        }
    }

    func requestAccess() async {
        _ = await service.requestAccess()
        reload()
    }

    func reload() {
        dates.refresh()
        loadEvents()
    }

    private func loadEvents() {
        access = service.access
        let hidden = preferences.hiddenCalendarIDs
        calendars = service.calendars()
        items = service.agenda(on: day, excluding: hidden)
        next = service.nextEvent(after: now, excluding: hidden)
    }

    // MARK: Days

    func show(dayOffset: Int) {
        guard let moved = Calendar.current.date(byAdding: .day, value: dayOffset, to: day) else { return }
        show(moved)
    }

    func show(_ date: Date) {
        dates.refresh(showing: date)
        loadEvents()
    }

    func showToday() { show(.now) }

    /// Monday-to-Sunday (locale dependent) week around the shown day.
    var week: [Date] {
        let calendar = Calendar.current
        guard let interval = calendar.dateInterval(of: .weekOfYear, for: day) else { return [day] }
        return (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: interval.start) }
    }

    private func tick() {
        let dayChanged = dates.refresh()
        if dayChanged || service.access != access || next.map({ $0.end <= now }) == true {
            loadEvents()
        }
    }

    /// Opening the shelf or receiving an EventKit notification may be the
    /// first refresh after midnight, before the next timer tick.
    struct Dates {
        private(set) var day: Date
        private(set) var now: Date

        init(now: Date = .now, calendar: Calendar = .current) {
            self.now = now
            day = calendar.startOfDay(for: now)
        }

        @discardableResult
        mutating func refresh(at date: Date = .now, showing selected: Date? = nil, calendar: Calendar = .current) -> Bool {
            let changed = !calendar.isDate(now, inSameDayAs: date)
            if let selected {
                day = calendar.startOfDay(for: selected)
            } else if changed && calendar.isDate(day, inSameDayAs: now) {
                day = calendar.startOfDay(for: date)
            }
            now = date
            return changed
        }
    }

    // MARK: Actions

    func join(_ item: AgendaItem) {
        guard let meeting = item.meeting else { return }
        NSWorkspace.shared.open(meeting.url)
    }

    func openCalendarApp() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.iCal") {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}
