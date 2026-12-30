import AppKit
import EventKit
import PolkaCore

public struct CalendarInfo: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let source: String
    public let colorHex: String?
}

public struct AgendaItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let start: Date
    public let end: Date
    public let isAllDay: Bool
    public let location: String?
    public let calendarColorHex: String?
    public let meeting: MeetingLink.Match?

    public func isHappening(at date: Date) -> Bool { start <= date && date < end }
}

/// Today's events from the system calendar database. Google, iCloud and Exchange
/// calendars added in System Settings › Internet Accounts all appear here, so
/// no separate sign-in or network access is needed.
@MainActor
public final class CalendarService {
    public enum Access: Equatable, Sendable {
        case notDetermined, denied, granted
    }

    private let store = EKEventStore()

    public init() {}

    public var access: Access {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .notDetermined: .notDetermined
        case .fullAccess, .authorized: .granted
        default: .denied
        }
    }

    public func requestAccess() async -> Bool {
        // Xcode 16 imports the async overload as nonisolated. Keep the store
        // on the main actor and pass only the result back from EventKit.
        await withCheckedContinuation { continuation in
            store.requestFullAccessToEvents { @Sendable granted, _ in
                continuation.resume(returning: granted)
            }
        }
    }

    /// Calls `handler` whenever events change on any synced calendar.
    /// Keep the returned token for as long as updates are wanted.
    public func observeChanges(_ handler: @escaping @MainActor () -> Void) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { _ in
            MainActor.assumeIsolated { handler() }
        }
    }

    public func calendars() -> [CalendarInfo] {
        guard access == .granted else { return [] }
        return store.calendars(for: .event)
            .map {
                CalendarInfo(
                    id: $0.calendarIdentifier, title: $0.title, source: $0.source?.title ?? "",
                    colorHex: $0.color.flatMap(AgendaItem.hex))
            }
            .sorted { ($0.source, $0.title) < ($1.source, $1.title) }
    }

    /// EventKit treats nil as "all calendars". Do not issue a query at all
    /// when the last visible calendar has been turned off.
    static func queryVisible<C, Event>(
        _ calendars: [C], excluding hidden: Set<String>, id: (C) -> String, query: ([C]) -> [Event]
    ) -> [Event] {
        let visible = calendars.filter { !hidden.contains(id($0)) }
        return visible.isEmpty ? [] : query(visible)
    }

    private func events(from start: Date, to end: Date, excluding hidden: Set<String>) -> [EKEvent] {
        func matching(_ calendars: [EKCalendar]?) -> [EKEvent] {
            let predicate = store.predicateForEvents(withStart: start, end: end, calendars: calendars)
            return store.events(matching: predicate)
        }
        if hidden.isEmpty { return matching(nil) }
        return Self.queryVisible(
            store.calendars(for: .event), excluding: hidden, id: { $0.calendarIdentifier }, query: matching)
    }

    public func agenda(on day: Date, excluding hidden: Set<String> = [], calendar: Calendar = .current) -> [AgendaItem] {
        guard access == .granted else { return [] }
        let start = calendar.startOfDay(for: day)
        guard let end = calendar.date(byAdding: .day, value: 1, to: start) else { return [] }
        return events(from: start, to: end, excluding: hidden)
            .filter { $0.status != .canceled }
            .sorted { lhs, rhs in
                if lhs.isAllDay != rhs.isAllDay { return lhs.isAllDay }
                return (lhs.startDate ?? .distantPast) < (rhs.startDate ?? .distantPast)
            }
            .map { AgendaItem($0) }
    }

    /// The first timed event that has not ended yet within the next `horizon`.
    public func nextEvent(
        after date: Date = .now, horizon: TimeInterval = 24 * 60 * 60, excluding hidden: Set<String> = []
    ) -> AgendaItem? {
        guard access == .granted else { return nil }
        return events(from: date, to: date.addingTimeInterval(horizon), excluding: hidden)
            .filter { !$0.isAllDay && $0.status != .canceled && $0.endDate > date }
            .min { ($0.startDate ?? .distantPast) < ($1.startDate ?? .distantPast) }
            .map { AgendaItem($0) }
    }
}

extension AgendaItem {
    @MainActor
    fileprivate init(_ event: EKEvent) {
        self.init(
            id: event.calendarItemIdentifier + "@" + String(event.startDate.timeIntervalSince1970),
            title: event.title ?? "",
            start: event.startDate,
            end: event.endDate,
            isAllDay: event.isAllDay,
            location: event.location,
            calendarColorHex: event.calendar?.color.flatMap(Self.hex),
            meeting: MeetingLink.find(url: event.url, location: event.location, notes: event.notes)
        )
    }

    fileprivate static func hex(_ color: NSColor) -> String? {
        guard let rgb = color.usingColorSpace(.sRGB) else { return nil }
        let r = Int((rgb.redComponent * 255).rounded())
        let g = Int((rgb.greenComponent * 255).rounded())
        let b = Int((rgb.blueComponent * 255).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}
