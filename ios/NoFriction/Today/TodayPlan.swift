import Foundation

/// Today (docs/AUTO_RECORDING.md §5.1-5.4): the pure twin of the Mac's
/// `src-tauri/src/autorecord.rs`. Is a plan due (`planDue`), what the plan
/// is (`makePlan`: the §5.2 rules and the merge), what to do now
/// (`dueAction`) and which state moves are legal (`advance`). Every function
/// takes `now`. `TodayFixtureTests` replays the Rust golden fixtures
/// (`NoFrictionTests/TodayFixtures`), so the two can't drift.
enum TodayPlan {
    /// The plan lists at most this many meetings a day
    static let maxItems = 40
    static let maxRules = 200
    static let maxTitle = 200
    /// "Recorded before" looks back this far
    static let pastDays = 90
    /// A Today recording starts this long before its event
    static let startEarly: TimeInterval = 60
    /// An item learned of late still starts with more than this left
    static let minLeft: TimeInterval = 5 * 60
    /// Back to back: the running recording stops when its event ends within this
    static let switchWithin: TimeInterval = 2 * 60
    /// The countdown is shown this long after the event's end
    static let hardStopAfter: TimeInterval = 30 * 60
    /// A running app plans at or after this hour (the refresh task too)
    static let planHour = 4
    /// A Missed item whose last tick was this long ago missed it asleep
    static let asleepGap: TimeInterval = 60
    /// `EKParticipantStatus.declined`
    static let statusDeclined = 3

    // MARK: Types (stored and wire format: the Mac's snake_case strings)

    enum ItemState: String, Codable, CaseIterable, Sendable { case planned, recording, recorded, missed, canceled }
    enum Screens: String, Codable, CaseIterable, Sendable { case none, whole, window, ask }
    enum RecordOn: String, Codable, CaseIterable, Sendable { case mac, iphone, watch }
    enum Why: String, Codable, Sendable {
        case rule, declined, none, picked
        case recordedBefore = "recorded_before"
        case callLink = "call_link"
    }
    enum MissReason: String, Codable, Sendable {
        case overlap, asleep, mic, model
        case busyUser = "busy_user"
        case startFailed = "start_failed"

        /// The reason line on the iPhone (§7.3, §11)
        var label: String {
            switch self {
            case .busyUser: "You were recording"
            case .overlap: "Another meeting was recording"
            case .asleep: "Not started: the app wasn't open"
            case .mic: "Microphone access is off"
            case .model: "Speech recognition isn't available"
            case .startFailed: "Couldn't start recording"
            }
        }
    }
    enum RuleKind: String, Codable, Sendable {
        case series, person
        case callLink = "call_link"
    }
    enum RuleAction: String, Codable, Sendable { case always, never }

    /// Someone on an event other than you.
    struct Attendee: Codable, Equatable, Sendable {
        /// Lowercased
        var email: String
        var name: String?
    }

    /// A calendar event as the plan sees it.
    struct Event: Codable, Equatable, Sendable {
        /// EventKit `eventIdentifier` (this device only)
        var eventID: String
        /// `calendarItemExternalIdentifier` (the same on every device)
        var externalID: String?
        var title: String
        var start: Date
        var end: Date
        var allDay = false
        var meetingURL: String?
        /// Your own `participantStatus`, when you're on the invite
        var selfStatus: Int?
        var attendees: [Attendee] = []

        enum CodingKeys: String, CodingKey {
            case title, start, end, attendees
            case eventID = "event_id", externalID = "external_id", allDay = "all_day"
            case meetingURL = "meeting_url", selfStatus = "self_status"
        }

        init(eventID: String, externalID: String? = nil, title: String, start: Date, end: Date, allDay: Bool = false,
             meetingURL: String? = nil, selfStatus: Int? = nil, attendees: [Attendee] = []) {
            self.eventID = eventID
            self.externalID = externalID
            self.title = title
            self.start = start
            self.end = end
            self.allDay = allDay
            self.meetingURL = meetingURL
            self.selfStatus = selfStatus
            self.attendees = attendees
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            eventID = try c.decode(String.self, forKey: .eventID)
            externalID = try c.decodeIfPresent(String.self, forKey: .externalID)
            title = try c.decode(String.self, forKey: .title)
            start = try c.decode(Date.self, forKey: .start)
            end = try c.decode(Date.self, forKey: .end)
            allDay = try c.decodeIfPresent(Bool.self, forKey: .allDay) ?? false
            meetingURL = try c.decodeIfPresent(String.self, forKey: .meetingURL)
            selfStatus = try c.decodeIfPresent(Int.self, forKey: .selfStatus)
            attendees = try c.decodeIfPresent([Attendee].self, forKey: .attendees) ?? []
        }
    }

    /// A recording of the last 90 days.
    struct PastRecording: Codable, Equatable, Sendable {
        var calendarEventID: String?
        var title: String
        var startedAt: Date
        var recordingKind: String?
        var notebook: String?

        enum CodingKeys: String, CodingKey {
            case title, notebook
            case calendarEventID = "calendar_event_id", startedAt = "started_at", recordingKind = "recording_kind"
        }
    }

    /// A standing rule (E1).
    struct Rule: Codable, Equatable, Sendable {
        var id: String
        var syncID: String
        var kind: RuleKind
        /// Series: the external id or event id; person: the lowercased email; call link: ""
        var value: String
        var label: String
        var action: RuleAction
        var recordOn: RecordOn
        var screens: Screens
        var createdAt: Date
        var modifiedAt: Date

        enum CodingKeys: String, CodingKey {
            case id, kind, value, label, action, screens
            case syncID = "sync_id", recordOn = "record_on", createdAt = "created_at", modifiedAt = "modified_at"
        }
    }

    /// One meeting of the day's plan (the `PlanItem` model's values).
    struct Item: Codable, Equatable, Sendable {
        var id: String
        var syncID: String
        var day: String
        var eventKey: String
        var eventID: String?
        var title: String
        var startAt: Date
        var endAt: Date
        var meetingURL: String?
        var record: Bool
        var recordOn: RecordOn
        var screens: Screens
        var why: Why
        var userSet: Bool
        var recordingKind: String?
        var notebook: String?
        var state: ItemState
        var reason: MissReason?
        var meetingID: String?
        var modifiedAt: Date

        enum CodingKeys: String, CodingKey {
            case id, day, title, record, screens, why, notebook, state, reason
            case syncID = "sync_id", eventKey = "event_key", eventID = "event_id", startAt = "start_at", endAt = "end_at"
            case meetingURL = "meeting_url", recordOn = "record_on", userSet = "user_set", recordingKind = "recording_kind"
            case meetingID = "meeting_id", modifiedAt = "modified_at"
        }
    }

    /// What the plan is made in.
    struct Context: Codable, Equatable, Sendable {
        /// The plan's local day, `YYYY-MM-DD`
        var day: String
        /// Its local 00:00 and the next day's 00:00 (DST-aware, from the caller)
        var dayStart: Date
        var dayEnd: Date
        var now: Date
        /// The device making the plan
        var device: RecordOn
        /// Synced with the other device (E2)
        var paired: Bool
        var screensLink: Screens
        var screensOther: Screens

        enum CodingKeys: String, CodingKey {
            case day, now, device, paired
            case dayStart = "day_start", dayEnd = "day_end", screensLink = "screens_link", screensOther = "screens_other"
        }
    }

    /// The plan and how many of the day's events didn't fit ("+N more").
    struct Outcome: Codable, Equatable, Sendable {
        var items: [Item]
        var more: Int
    }

    // MARK: planDue (§5.1)

    /// What happened that could make the day's plan.
    enum Trigger: Equatable, Sendable {
        case launch
        /// `scenePhase == .active`
        case front
        /// A tick of the running app (the Mac's rule; kept for the shared fixtures)
        case tick(woke: Bool, active: Bool)
        /// The background refresh task ran
        case refresh
    }

    /// `YYYY-MM-DD` of `now` in `timeZone`.
    static func localDay(_ now: Date, timeZone: TimeZone = .current) -> String {
        let c = gregorian(timeZone).dateComponents([.year, .month, .day], from: now)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 1, c.day ?? 1)
    }

    /// Should this trigger make the plan for `now`'s day? Once per local day:
    /// a stored day other than today (older, or in the future after the clock
    /// moved back) means today's plan wasn't made.
    static func planDue(lastPlanDay: String?, now: Date, timeZone: TimeZone = .current, trigger: Trigger) -> Bool {
        if lastPlanDay == localDay(now, timeZone: timeZone) { return false }
        let hour = gregorian(timeZone).component(.hour, from: now)
        switch trigger {
        case .launch, .front: return true
        case .tick(let woke, let active): return hour >= planHour && (woke || active)
        case .refresh: return hour >= planHour
        }
    }

    /// Local 00:00 of `day`'s date and of the next day (23 or 25 hours apart across DST).
    static func dayBounds(of now: Date, timeZone: TimeZone = .current) -> (start: Date, end: Date) {
        let cal = gregorian(timeZone)
        let start = cal.startOfDay(for: now)
        let end = cal.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
        return (start, end)
    }

    // MARK: eventKey and makePlan (§5.2, §6.2, §6.3)

    /// `x:<external id>@<start minute UTC>` when EventKit has an external
    /// identifier, else `l:<event id>@<start minute UTC>`.
    static func eventKey(externalID: String?, eventID: String, start: Date) -> String {
        let minute = minuteFormatter.string(from: start)
        if let x = externalID?.trimmingCharacters(in: .whitespacesAndNewlines), !x.isEmpty {
            return "x:\(x)@\(minute)"
        }
        return "l:\(eventID)@\(minute)"
    }

    /// The key without its start minute: the same event after it moved.
    static func keyIdentity(_ key: String) -> Substring {
        guard let at = key.lastIndex(of: "@") else { return Substring(key) }
        return key[..<at]
    }

    /// The external id inside a key (`x:` keys only).
    static func externalID(ofKey key: String) -> String? {
        guard key.hasPrefix("x:") else { return nil }
        return String(keyIdentity(key).dropFirst(2))
    }

    static func key(of e: Event) -> String { eventKey(externalID: e.externalID, eventID: e.eventID, start: e.start) }

    /// Trimmed, at most `maxTitle` characters (Unicode scalars, as the Mac counts).
    static func cleanTitle(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: trimmed.unicodeScalars.prefix(maxTitle))
        return trimEnd(String(scalars))
    }

    private struct Pick {
        var record = false
        var why = Why.none
        var recordOn: RecordOn
        var screens: Screens
        var recordingKind: String?
        var notebook: String?
    }

    private static func ruleMatches(_ rule: Rule, _ e: Event) -> Bool {
        switch rule.kind {
        case .series: !rule.value.isEmpty && (e.externalID == rule.value || e.eventID == rule.value)
        case .person: e.attendees.contains { asciiCaseEqual($0.email, rule.value) }
        case .callLink: e.meetingURL != nil
        }
    }

    /// A series rule beats a person rule beats the call-link rule.
    private static func ruleRank(_ kind: RuleKind) -> Int {
        switch kind {
        case .series: 0
        case .person: 1
        case .callLink: 2
        }
    }

    /// Without sync the device records its own items (an iPhone may name its watch).
    private static func deviceFor(_ wanted: RecordOn, _ ctx: Context) -> RecordOn {
        ctx.paired || (ctx.device == .iphone && wanted == .watch) ? wanted : ctx.device
    }

    private static func sameTitle(_ a: String, _ b: String) -> Bool {
        let a = a.trimmingCharacters(in: .whitespacesAndNewlines), b = b.trimmingCharacters(in: .whitespacesAndNewlines)
        return !a.isEmpty && a.lowercased() == b.lowercased()
    }

    /// "class" / " Personal " → that type; anything else → meeting (the Mac's
    /// `RecordingKind::parse(..).unwrap_or_default()`).
    private static func kindString(_ stored: String?) -> String {
        let k = stored?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["meeting", "class", "personal"].contains(k ?? "") ? k! : "meeting"
    }

    private static func pick(_ e: Event, past: [PastRecording], rules: [Rule], ctx: Context) -> Pick {
        let hasLink = e.meetingURL != nil
        let defaultOn: RecordOn = ctx.paired ? (hasLink ? .mac : .iphone) : ctx.device
        let since = ctx.now.addingTimeInterval(-Double(pastDays) * 86_400)
        // Most recent recording of this series or title in the last 90 days (the last of equals, as Rust's max_by_key)
        var last: PastRecording?
        for p in past where p.startedAt >= since && p.startedAt <= ctx.now
            && (p.calendarEventID == e.eventID || sameTitle(p.title, e.title)) {
            if last == nil || p.startedAt >= last!.startedAt { last = p }
        }
        var out = Pick(recordOn: defaultOn, screens: hasLink ? ctx.screensLink : ctx.screensOther,
                       recordingKind: kindString(last?.recordingKind),
                       notebook: last?.notebook.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 })
        let matching = rules.filter { ruleMatches($0, e) }.sorted { a, b in
            if ruleRank(a.kind) != ruleRank(b.kind) { return ruleRank(a.kind) < ruleRank(b.kind) }
            if a.createdAt != b.createdAt { return a.createdAt < b.createdAt }
            return bytesLess(a.id, b.id)
        }
        if matching.contains(where: { $0.action == .never }) {
            out.why = .rule
        } else if e.selfStatus == statusDeclined {
            out.why = .declined
        } else if let r = matching.first(where: { $0.action == .always }) {
            out.record = true
            out.why = .rule
            out.recordOn = deviceFor(r.recordOn, ctx)
            out.screens = r.screens
        } else if last != nil {
            out.record = true
            out.why = .recordedBefore
        } else if hasLink {
            out.record = true
            out.why = .callLink
        }
        return out
    }

    private static func apply(_ p: Pick, to item: inout Item) {
        item.record = p.record
        item.why = p.why
        item.recordOn = p.recordOn
        item.screens = p.screens
        item.recordingKind = p.recordingKind
        item.notebook = p.notebook
    }

    /// Refresh an existing item from its event: a planned (or canceled, now
    /// back) item takes the event's new title, times and link, and the rules'
    /// values unless the owner set it by hand. Started items are history.
    private static func mergeExisting(_ item: Item, _ e: Event, _ p: Pick, _ ctx: Context) -> Item {
        var it = item
        let declined = e.selfStatus == statusDeclined
        if it.state == .planned && declined && it.why != .declined {
            // Declined after the plan was made: it left the day
            it.state = .canceled
        } else if it.state == .planned || (it.state == .canceled && !declined) {
            if it.state == .canceled {
                it.state = (try? advance(.canceled, to: .planned)) ?? .planned
                it.reason = nil
            }
            it.eventKey = key(of: e)
            it.eventID = e.eventID
            it.title = cleanTitle(e.title)
            it.startAt = e.start
            it.endAt = e.end
            it.meetingURL = e.meetingURL
            if !it.userSet { apply(p, to: &it) }
        }
        if it != item { it.modifiedAt = ctx.now }
        return it
    }

    /// The day's plan: the §5.2 rules for new events, merged with `existing`
    /// (the day's items as stored). Items are matched by `eventKey`, then by
    /// the event's identity (a moved event keeps its item); an item whose
    /// event left the day is Canceled unless it already started. `newID`
    /// makes the ids of new items (an id, then a sync id).
    static func makePlan(events: [Event], past: [PastRecording], rules: [Rule], existing: [Item], ctx: Context,
                         newID: () -> String) -> Outcome {
        var inDay = events.filter { !$0.allDay && $0.start < ctx.dayEnd && $0.end > ctx.dayStart && $0.end > $0.start }
        inDay.sort { a, b in a.start != b.start ? a.start < b.start : bytesLess(a.eventID, b.eventID) }
        // The same event in two calendars has one key: keep the first
        var seen = Set<String>()
        inDay = inDay.filter { seen.insert(key(of: $0)).inserted }
        let more = max(0, inDay.count - maxItems)

        let olds = existing.filter { $0.day == ctx.day }
        var taken = [Bool](repeating: false, count: olds.count)
        var matched = [Int?](repeating: nil, count: inDay.count)
        // Exact key first, then the same event at another time
        for (i, e) in inDay.enumerated() {
            let k = key(of: e)
            if let j = olds.indices.first(where: { !taken[$0] && olds[$0].eventKey == k }) {
                taken[j] = true
                matched[i] = j
            }
        }
        for (i, e) in inDay.enumerated() where matched[i] == nil {
            let k = keyIdentity(key(of: e))
            if let j = olds.indices.first(where: { !taken[$0] && keyIdentity(olds[$0].eventKey) == k }) {
                taken[j] = true
                matched[i] = j
            }
        }

        var items: [Item] = []
        for (i, e) in inDay.enumerated() {
            let p = pick(e, past: past, rules: rules, ctx: ctx)
            if let j = matched[i] {
                items.append(mergeExisting(olds[j], e, p, ctx))
            } else if i < maxItems {
                let id = newID()
                let syncID = newID()
                var it = Item(id: id, syncID: syncID, day: ctx.day, eventKey: key(of: e), eventID: e.eventID,
                              title: cleanTitle(e.title), startAt: e.start, endAt: e.end, meetingURL: e.meetingURL,
                              record: false, recordOn: ctx.device, screens: .none, why: .none, userSet: false,
                              recordingKind: nil, notebook: nil, state: .planned, reason: nil, meetingID: nil,
                              modifiedAt: ctx.now)
                apply(p, to: &it)
                items.append(it)
            }
        }
        for (j, old) in olds.enumerated() where !taken[j] {
            var it = old
            if it.state == .planned {
                it.state = .canceled
                it.modifiedAt = ctx.now
            }
            items.append(it)
        }
        items.sort { a, b in
            if a.startAt != b.startAt { return a.startAt < b.startAt }
            if a.title != b.title { return bytesLess(a.title, b.title) }
            return bytesLess(a.id, b.id)
        }
        return Outcome(items: items, more: more)
    }

    /// The §5.1 notification for a new plan: ("Today: 4 meetings, 3 will
    /// record", "Tap to change."). nil with no meetings.
    static func planNotice(_ items: [Item], device: RecordOn, body: String = "Tap to change.") -> (title: String, body: String)? {
        let live = items.filter { $0.state != .canceled }
        guard !live.isEmpty else { return nil }
        let will = live.filter { $0.record && $0.recordOn == device && ($0.state == .planned || $0.state == .recording) }.count
        return ("Today: \(live.count) meeting\(live.count == 1 ? "" : "s"), \(will) will record", body)
    }

    // MARK: dueAction (§5.3, §6.4)

    /// What is recording now, as Today sees it (Always on is nothing).
    enum ActiveRecording: Equatable, Sendable {
        case none
        case alwaysOn
        /// A recording the owner started: never stopped by Today
        case owner
        /// A Today recording. `meetingID` nil for one started this tick.
        case today(itemID: String, eventKey: String, meetingID: String?, endAt: Date)
    }

    enum DueAction: Equatable, Sendable {
        case start(itemID: String)
        /// Back to back: stop `fromMeetingID`, then start `toItemID`
        case switchTo(fromMeetingID: String, toItemID: String)
        /// `withItemID`: the item that was recording (double-booked)
        case miss(itemID: String, reason: MissReason, withItemID: String?)
        /// Past the event's end + 30 min: show the countdown
        case hardStop(meetingID: String)
    }

    /// The actions for `items` (the day's plan) at `now`. At most one Start or
    /// Switch; a meeting starting with another already due is double-booked.
    static func dueAction(_ items: [Item], now: Date, active: ActiveRecording, device: RecordOn, lastTick: Date?) -> [DueAction] {
        var out: [DueAction] = []
        var active = active
        if case .today(_, _, let meetingID?, let endAt) = active, now >= endAt.addingTimeInterval(hardStopAfter) {
            out.append(.hardStop(meetingID: meetingID))
        }
        let asleep = lastTick.map { now.timeIntervalSince($0) > asleepGap } ?? true
        let due = items
            .filter { $0.state == .planned && $0.record && $0.recordOn == device && now >= $0.startAt.addingTimeInterval(-startEarly) }
            .sorted { a, b in a.startAt != b.startAt ? a.startAt < b.startAt : bytesLess(a.id, b.id) }
        for it in due {
            if now >= it.endAt.addingTimeInterval(-minLeft) {
                out.append(.miss(itemID: it.id, reason: asleep ? .asleep : .startFailed, withItemID: nil))
                continue
            }
            let startHere = ActiveRecording.today(itemID: it.id, eventKey: it.eventKey, meetingID: nil, endAt: it.endAt)
            switch active {
            case .none, .alwaysOn:
                out.append(.start(itemID: it.id))
                active = startHere
            case .owner:
                out.append(.miss(itemID: it.id, reason: .busyUser, withItemID: nil))
            case .today(let itemID, let eventKey, let meetingID, let endAt):
                // The same event on yesterday's plan is recording it
                if keyIdentity(eventKey) == keyIdentity(it.eventKey) { continue }
                if let m = meetingID, endAt.timeIntervalSince(now) <= switchWithin {
                    out.append(.switchTo(fromMeetingID: m, toItemID: it.id))
                    active = startHere
                } else {
                    out.append(.miss(itemID: it.id, reason: .overlap, withItemID: itemID))
                }
            }
        }
        return out
    }

    // MARK: advance (§12.1: state only moves forward)

    struct IllegalMove: Error, Equatable {
        var from: ItemState
        var to: ItemState
    }

    /// `to` if moving there is legal: planned → recording | missed | canceled,
    /// recording → recorded | missed (the start failed), canceled → planned
    /// (the event came back). Everything else, staying put included, is refused.
    static func advance(_ from: ItemState, to: ItemState) throws -> ItemState {
        switch (from, to) {
        case (.planned, .recording), (.planned, .missed), (.planned, .canceled),
             (.recording, .recorded), (.recording, .missed), (.canceled, .planned):
            return to
        default:
            throw IllegalMove(from: from, to: to)
        }
    }

    // MARK: Helpers

    static func gregorian(_ timeZone: TimeZone) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = timeZone
        return c
    }

    private static let minuteFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm'Z'"
        return f
    }()

    /// Byte order, as Rust compares strings.
    static func bytesLess(_ a: String, _ b: String) -> Bool { a.utf8.lexicographicallyPrecedes(b.utf8) }

    private static func asciiCaseEqual(_ a: String, _ b: String) -> Bool {
        func lower(_ u: UInt8) -> UInt8 { (65...90).contains(u) ? u + 32 : u }
        return a.utf8.count == b.utf8.count && zip(a.utf8, b.utf8).allSatisfy { lower($0) == lower($1) }
    }

    private static func trimEnd(_ s: String) -> String {
        var s = Substring(s)
        while let last = s.unicodeScalars.last, CharacterSet.whitespacesAndNewlines.contains(last) {
            s = Substring(s.unicodeScalars.dropLast())
        }
        return String(s)
    }
}

// MARK: - Tagged JSON (the Mac's serde shapes; sync and fixtures)

extension TodayPlan.Trigger: Codable {
    private enum K: String, CodingKey { case kind, woke, active }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "launch": self = .launch
        case "front": self = .front
        case "refresh": self = .refresh
        case "tick": self = .tick(woke: try c.decode(Bool.self, forKey: .woke), active: try c.decode(Bool.self, forKey: .active))
        case let other: throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "trigger \(other)")
        }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: K.self)
        switch self {
        case .launch: try c.encode("launch", forKey: .kind)
        case .front: try c.encode("front", forKey: .kind)
        case .refresh: try c.encode("refresh", forKey: .kind)
        case .tick(let woke, let active):
            try c.encode("tick", forKey: .kind)
            try c.encode(woke, forKey: .woke)
            try c.encode(active, forKey: .active)
        }
    }
}

extension TodayPlan.ActiveRecording: Codable {
    private enum K: String, CodingKey {
        case kind
        case itemID = "item_id", eventKey = "event_key", meetingID = "meeting_id", endAt = "end_at"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "none": self = .none
        case "always_on": self = .alwaysOn
        case "owner": self = .owner
        case "today":
            self = .today(itemID: try c.decode(String.self, forKey: .itemID), eventKey: try c.decode(String.self, forKey: .eventKey),
                          meetingID: try c.decodeIfPresent(String.self, forKey: .meetingID), endAt: try c.decode(Date.self, forKey: .endAt))
        case let other: throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "active \(other)")
        }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: K.self)
        switch self {
        case .none: try c.encode("none", forKey: .kind)
        case .alwaysOn: try c.encode("always_on", forKey: .kind)
        case .owner: try c.encode("owner", forKey: .kind)
        case .today(let itemID, let eventKey, let meetingID, let endAt):
            try c.encode("today", forKey: .kind)
            try c.encode(itemID, forKey: .itemID)
            try c.encode(eventKey, forKey: .eventKey)
            try c.encode(meetingID, forKey: .meetingID)
            try c.encode(endAt, forKey: .endAt)
        }
    }
}

extension TodayPlan.DueAction: Codable {
    private enum K: String, CodingKey {
        case action, reason
        case itemID = "item_id", fromMeetingID = "from_meeting_id", toItemID = "to_item_id"
        case withItemID = "with_item_id", meetingID = "meeting_id"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        switch try c.decode(String.self, forKey: .action) {
        case "start": self = .start(itemID: try c.decode(String.self, forKey: .itemID))
        case "switch":
            self = .switchTo(fromMeetingID: try c.decode(String.self, forKey: .fromMeetingID), toItemID: try c.decode(String.self, forKey: .toItemID))
        case "miss":
            self = .miss(itemID: try c.decode(String.self, forKey: .itemID), reason: try c.decode(TodayPlan.MissReason.self, forKey: .reason),
                         withItemID: try c.decodeIfPresent(String.self, forKey: .withItemID))
        case "hard_stop": self = .hardStop(meetingID: try c.decode(String.self, forKey: .meetingID))
        case let other: throw DecodingError.dataCorruptedError(forKey: .action, in: c, debugDescription: "action \(other)")
        }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: K.self)
        switch self {
        case .start(let itemID):
            try c.encode("start", forKey: .action)
            try c.encode(itemID, forKey: .itemID)
        case .switchTo(let from, let to):
            try c.encode("switch", forKey: .action)
            try c.encode(from, forKey: .fromMeetingID)
            try c.encode(to, forKey: .toItemID)
        case .miss(let itemID, let reason, let withItemID):
            try c.encode("miss", forKey: .action)
            try c.encode(itemID, forKey: .itemID)
            try c.encode(reason, forKey: .reason)
            try c.encode(withItemID, forKey: .withItemID)
        case .hardStop(let meetingID):
            try c.encode("hard_stop", forKey: .action)
            try c.encode(meetingID, forKey: .meetingID)
        }
    }
}
