import EventKit
import Foundation

/// A calendar event reduced to what a meeting needs.
struct CalendarEventInfo: Sendable, Equatable {
    struct Participant: Sendable, Equatable {
        var email: String
        var name: String?
        var isOrganizer: Bool
        var isSelf: Bool
    }

    var id: String
    var title: String
    var start: Date
    var end: Date
    var isAllDay: Bool
    var location: String?
    var notes: String?
    var url: String?
    var participants: [Participant]
    /// `calendarItemExternalIdentifier`: the same id on the Mac and the
    /// iPhone (Today's event key, docs/AUTO_RECORDING.md §6.2)
    var externalID: String? = nil
    /// Your own `participantStatus` raw value, when you're on the invite
    var selfStatus: Int? = nil

    /// Join link from the URL field, location or notes (Zoom/Meet/Teams/Webex).
    var meetingURL: String? {
        if let url, url.hasPrefix("http") { return url }
        for text in [location, notes].compactMap({ $0 }) {
            if let found = CalendarEventInfo.firstMeetingLink(in: text) { return found }
        }
        return nil
    }

    static func firstMeetingLink(in text: String) -> String? {
        let hosts = ["zoom.us", "meet.google.com", "teams.microsoft.com", "teams.live.com", "webex.com", "whereby.com"]
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        return detector.matches(in: text, range: range)
            .compactMap(\.url)
            .first { url in hosts.contains { url.host?.hasSuffix($0) == true } }?
            .absoluteString
    }
}

extension CalendarEventInfo {
    /// The event as Today's plan sees it (the other attendees, lowercased).
    var planEvent: TodayPlan.Event {
        TodayPlan.Event(eventID: id, externalID: externalID, title: title, start: start, end: end, allDay: isAllDay,
                        meetingURL: meetingURL, selfStatus: selfStatus,
                        attendees: participants.filter { !$0.isSelf }.map { .init(email: $0.email.lowercased(), name: $0.name) })
    }
}

enum CalendarMatching {
    /// An event is offered, and names a recording, from 15 minutes before it starts
    static let soonMinutes = 15

    /// The events a recording made at `now` could be: the ones that are on,
    /// most recently started first (the meeting inside a longer block wins
    /// over the block), then the ones starting within 15 minutes, soonest
    /// first. All-day events are never a match: "Out of office" or a
    /// birthday isn't what is being recorded, and it used to hide the
    /// meeting that was. (Same rule as the Mac's `current_candidates`.)
    static func currentCandidates(_ events: [CalendarEventInfo], now: Date) -> [CalendarEventInfo] {
        let timed = events.filter { !$0.isAllDay }
        let on = timed.filter { now >= $0.start && now <= $0.end }.sorted { $0.start > $1.start }
        let until = now.addingTimeInterval(TimeInterval(soonMinutes * 60))
        let soon = timed.filter { $0.start > now && $0.start <= until }.sorted { $0.start < $1.start }
        return on + soon
    }

    /// The timed event this recording belongs to: most overlap, and a
    /// meaningful one, so a recording isn't pinned to a meeting it merely
    /// brushed. Recordings often start a few minutes early. (Same rules as
    /// the Mac app's people.rs.)
    static func bestEvent(start: Date, end: Date, in events: [CalendarEventInfo]) -> CalendarEventInfo? {
        let recordingLength = max(end.timeIntervalSince(start), 60)
        return events
            .filter { !$0.isAllDay && $0.end > $0.start }
            .compactMap { event -> (TimeInterval, CalendarEventInfo)? in
                let eventStart = event.start.addingTimeInterval(-600)
                let overlap = min(end, event.end).timeIntervalSince(max(start, eventStart))
                let eventLength = max(event.end.timeIntervalSince(event.start), 60)
                let meaningful = overlap >= 300 || overlap >= 0.3 * recordingLength || overlap >= 0.5 * eventLength
                return overlap > 0 && meaningful ? (overlap, event) : nil
            }
            .max { $0.0 < $1.0 }?
            .1
    }
}

/// EventKit access. Reads only; never writes to the calendar.
@MainActor
final class CalendarService {
    static let shared = CalendarService()
    private let store = EKEventStore()

    var isAuthorized: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }
    var isDenied: Bool {
        let s = EKEventStore.authorizationStatus(for: .event)
        return s == .denied || s == .restricted
    }

    func requestAccess() async -> Bool {
        (try? await store.requestFullAccessToEvents()) ?? false
    }

    func events(from start: Date, to end: Date) -> [CalendarEventInfo] {
        guard isAuthorized else { return [] }
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        return store.events(matching: predicate).map(Self.info)
    }

    /// Today's plan (docs/AUTO_RECORDING.md §5.1): every timed event that
    /// starts or is still on in [start, end), by start time, at most `limit`;
    /// `more` is how many didn't fit ("+N more in your calendar").
    func timedEvents(from start: Date, to end: Date, limit: Int = TodayPlan.maxItems) -> (events: [CalendarEventInfo], more: Int) {
        let timed = events(from: start, to: end)
            .filter { !$0.isAllDay && $0.start < end && $0.end > start && $0.end > $0.start }
            .sorted { $0.start != $1.start ? $0.start < $1.start : $0.id < $1.id }
        return (Array(timed.prefix(limit)), max(0, timed.count - limit))
    }

    /// Every event that is on now or starts within 15 minutes, best match
    /// first (`CalendarMatching.currentCandidates`). Never an all-day event.
    func currentEvents(at date: Date = .now) -> [CalendarEventInfo] {
        CalendarMatching.currentCandidates(events(from: date.addingTimeInterval(-6 * 3600), to: date.addingTimeInterval(3600)), now: date)
    }

    /// The event a recording started now belongs to: the one that is on
    /// (the most recently started, when several are), else the one about to
    /// start. It used to be the event with the most overlap, so a long
    /// block could hide the meeting inside it.
    func currentEvent(at date: Date = .now) -> CalendarEventInfo? {
        currentEvents(at: date).first
    }

    private static func info(_ event: EKEvent) -> CalendarEventInfo {
        var participants: [CalendarEventInfo.Participant] = []
        func add(_ p: EKParticipant, organizer: Bool) {
            let raw = p.url.absoluteString
            guard raw.lowercased().hasPrefix("mailto:") else { return }
            let email = (String(raw.dropFirst(7)).removingPercentEncoding ?? String(raw.dropFirst(7))).lowercased()
            guard email.contains("@") else { return }
            let name = p.name.flatMap { $0.contains("@") || $0.isEmpty ? nil : $0 }
            if let i = participants.firstIndex(where: { $0.email == email }) {
                participants[i].name = participants[i].name ?? name
                participants[i].isSelf = participants[i].isSelf || p.isCurrentUser
                participants[i].isOrganizer = participants[i].isOrganizer || organizer
            } else {
                participants.append(.init(email: email, name: name, isOrganizer: organizer, isSelf: p.isCurrentUser))
            }
        }
        if let organizer = event.organizer { add(organizer, organizer: true) }
        for attendee in event.attendees ?? [] { add(attendee, organizer: false) }

        return CalendarEventInfo(
            id: event.eventIdentifier ?? UUID().uuidString,
            title: event.title ?? "Untitled",
            start: event.startDate,
            end: event.endDate,
            isAllDay: event.isAllDay,
            location: event.location,
            notes: event.notes,
            url: event.url?.absoluteString,
            participants: participants,
            externalID: event.calendarItemExternalIdentifier.flatMap { $0.isEmpty ? nil : $0 },
            selfStatus: (event.attendees ?? []).first(where: \.isCurrentUser).map { $0.participantStatus.rawValue }
        )
    }
}
