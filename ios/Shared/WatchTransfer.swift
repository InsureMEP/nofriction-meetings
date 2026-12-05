import Foundation

// Compiled into both the iPhone app and the Apple Watch app: the contract
// for a recording made on the watch and imported on the phone
// (docs/WATCH_APP.md). Pure Foundation; nothing here touches audio,
// transcript text or the network.

/// How the watch records, and the keys of the transfer metadata.
enum WatchTransfer {
    /// Bump only for an incompatible change. The phone imports any version
    /// whose required fields decode, so additive changes keep `1`.
    static let metadataVersion = 1

    /// AAC, mono, 16 kHz: the rate speech recognition works at, about
    /// 14 MB per hour at 32 kbit/s, so an hour-long meeting transfers in minutes.
    static let sampleRate: Double = 16_000
    static let channels = 1
    static let bitRate = 32_000
    static let fileExtension = "m4a"

    /// The watch app's bundle id (embedded in the iPhone app under Watch/).
    static let watchBundleID = "com.nofriction.meetings.watchkitapp"

    enum Key {
        static let recordingID = "recordingId"
        static let startedAt = "startedAt"
        static let endedAt = "endedAt"
        static let duration = "duration"
        static let appVersion = "appVersion"
        static let pauses = "pauses"
        static let part = "part"
        static let partCount = "parts"
        static let version = "v"
        /// iPhone → watch user info: `["ack": ["<recordingId>#<part>", …]]`,
        /// sent once a part is stored on the iPhone. Only then does the
        /// watch delete its copy.
        static let ack = "ack"

        // Optional, added with recording types (all additive: an iPhone app
        // without them ignores them, and a watch app without them still
        // imports, as a meeting with no notebook, limit or markers).
        /// "What is it?": `meeting` / `class` / `personal`
        static let kind = "kind"
        /// The notebook picked on the watch (one of the iPhone's recent notebooks)
        static let notebook = "notebook"
        /// "How long?" in minutes when the recording ended (after any +15 min);
        /// absent = no limit
        static let plannedMinutes = "plannedMinutes"
        /// Moments marked on the watch: `[["id": uuid, "kind": "important" |
        /// "question" | "test", "at": Date, "offset": seconds]]`. Every part
        /// carries the list; the iPhone merges them by id.
        static let markers = "markers"
        /// iPhone → watch application context (latest wins):
        /// `["recentNotebooks": ["Acme project", "BIO 101", …]]`. Names only.
        static let recentNotebooks = "recentNotebooks"

        // Always on and Today (docs/AUTO_RECORDING.md §8.2, §8.5). Additive:
        // `v` stays 1. Always on parts go only to an iPhone whose context
        // `caps` contains `alwaysOn1`, so an older iPhone never gets one.
        /// `"always_on"` on an Always on part; absent on an ordinary recording
        static let mode = "mode"
        /// The Always on run (= `recordingId` of its parts)
        static let sessionID = "sessionId"
        /// 0, 1, 2, … within the session (= `part`)
        static let seq = "seq"
        /// Wall-clock start and end of this part
        static let partStart = "partStart"
        static let partEnd = "partEnd"
        /// `true` on the session's last part
        static let final = "final"
        /// An ordinary recording started from a watch Today item: the item's id
        static let planItemID = "planItemId"
        /// iPhone → watch context: what this iPhone app can take (`["alwaysOn1"]`)
        static let caps = "caps"
        /// iPhone → watch context: `[[id, title, start, end, recordOn, record, state]]`, today only
        static let todayPlan = "todayPlan"
        /// iPhone → watch context: `"off"` or `"HH:MM-HH:MM"`
        static let quietHours = "quietHours"
        /// Watch → iPhone user info: `["todayChange": [id, recordOn]]`
        static let todayChange = "todayChange"
    }

    /// The `mode` of an Always on part
    static let alwaysOnMode = "always_on"
    /// The capability an iPhone app that imports Always on parts lists in `caps`
    static let alwaysOnCap = "alwaysOn1"
    /// Always on parts per session (§12)
    static let maxSeq = 100_000
    /// An Always on part is at most this long (5-minute rotation plus slack)
    static let maxPartSeconds: TimeInterval = 6 * 60
    /// …and doesn't start or end later than this after the iPhone's clock
    static let maxFuture: TimeInterval = 5 * 60
    /// Today items sent to the watch, and the length of their titles (§8.5)
    static let maxTodayItems = 40
    static let maxTodayTitle = 80

    /// What an iPhone app lists in `caps` (cleaned: strings only).
    static func caps(fromContext context: [String: Any]) -> Set<String> {
        Set((context[Key.caps] as? [Any])?.compactMap { $0 as? String } ?? [])
    }

    /// The iPhone imports Always on parts.
    static func acceptsAlwaysOn(_ context: [String: Any]) -> Bool {
        caps(fromContext: context).contains(alwaysOnCap)
    }

    /// Quiet hours from the context; `"off"` when absent or not valid.
    static func quietHours(fromContext context: [String: Any]) -> String {
        guard let value = context[Key.quietHours] as? String, (try? QuietHours.parse(value)) != nil else { return QuietHours.off }
        return value
    }

    /// The whole application context the iPhone sends (latest wins, so every
    /// key goes every time): notebooks, what it can take, today's watch
    /// plan and quiet hours.
    static func phoneContext(notebooks: [String], today: [WatchTodayItem], quietHours: String) -> [String: Any] {
        var context = notebookContext(notebooks)
        context[Key.caps] = [alwaysOnCap]
        context[Key.todayPlan] = WatchTodayItem.context(today)
        context[Key.quietHours] = (try? QuietHours.parse(quietHours)) != nil ? quietHours : QuietHours.off
        return context
    }

    /// Markers per recording (each one is a few dozen bytes of metadata)
    static let maxMarkers = 500
    /// Notebook names the iPhone sends the watch
    static let maxRecentNotebooks = 8

    /// The application context the iPhone sends: the recent notebook names
    /// (cleaned, one per name ignoring case, at most `maxRecentNotebooks`)
    /// and nothing else.
    static func notebookContext(_ names: [String]) -> [String: Any] {
        [Key.recentNotebooks: cleanNotebooks(names)]
    }

    /// The names in a received application context (cleaned again: the
    /// watch never trusts the shape of what arrives).
    static func notebooks(fromContext context: [String: Any]) -> [String] {
        cleanNotebooks((context[Key.recentNotebooks] as? [Any])?.compactMap { $0 as? String } ?? [])
    }

    private static func cleanNotebooks(_ names: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for case let name? in names.map(Notebook.normalize) where seen.insert(name.lowercased()).inserted {
            out.append(name)
            if out.count == maxRecentNotebooks { break }
        }
        return out
    }

    /// Identifies one part of one recording ("<uuid>#<part>"), in acks and transfer bookkeeping.
    static func partKey(_ id: UUID, _ part: Int) -> String { "\(id.uuidString)#\(part)" }

    static func parsePartKey(_ key: String) -> (id: UUID, part: Int)? {
        let pieces = key.split(separator: "#")
        guard pieces.count == 2, let id = UUID(uuidString: String(pieces[0])), let part = Int(pieces[1]) else { return nil }
        return (id, part)
    }

    /// Parts a recording may be split into (one per pause, plus one)
    static let maxParts = 500
}

/// Sent with every file in `WCSession.transferFile(_:metadata:)`. Times,
/// ids, the recording's type, the notebook name the user picked, the
/// planned length and marker times; never transcript or audio content.
struct WatchRecordingMetadata: Codable, Equatable, Sendable {
    /// One per recording, made on the watch. The phone imports each id once.
    var recordingID: UUID
    /// Wall-clock start and end of the recording (pauses included)
    var startedAt: Date
    var endedAt: Date
    /// Seconds of audio in the file (pauses excluded)
    var duration: TimeInterval
    /// Watch app version that made the recording ("1.0.0 (4)")
    var appVersion: String
    /// Where the recording was paused, so file time maps back to wall-clock time.
    var pauses: [Pause] = []
    /// The watch closes the audio file at every pause (so a paused recording
    /// survives the app being ended) and continues in a new one: the
    /// recording arrives as `partCount` files, this one being `part`
    /// (0-based). The phone joins them in order. Times above are for the
    /// whole recording.
    var part: Int = 0
    var partCount: Int = 1
    var version: Int = WatchTransfer.metadataVersion
    /// What the recording is; nil from a watch app before recording types
    /// (the iPhone then treats it as a meeting).
    var kind: RecordingKind?
    /// The notebook picked on the watch; nil = none.
    var notebook: String?
    /// "How long?" in minutes when it ended; nil = no limit (or an older watch app).
    var plannedMinutes: Int?
    /// Moments marked on the watch, in time order.
    var markers: [WatchMarker] = []
    /// `"always_on"` for an Always on part (then `recordingID` is the
    /// session, `part` its `seq`, and `startedAt`/`endedAt` this part's
    /// times); nil for an ordinary recording.
    var mode: String?
    /// The session's last part (Always on)
    var final: Bool = false
    /// The watch Today item an ordinary recording was started for
    var planItemID: String?

    var isAlwaysOn: Bool { mode == WatchTransfer.alwaysOnMode }

    struct Pause: Codable, Equatable, Sendable {
        /// Seconds into the audio file where the pause happened
        var at: Double
        /// How long it lasted (wall-clock seconds)
        var length: Double
    }

    enum CodingKeys: String, CodingKey {
        case recordingID, startedAt, endedAt, duration, appVersion, pauses, part, partCount, version
        case kind, notebook, plannedMinutes, markers
        case mode, final, planItemID
    }

    /// Fields added after the first version decode with their defaults.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        recordingID = try c.decode(UUID.self, forKey: .recordingID)
        startedAt = try c.decode(Date.self, forKey: .startedAt)
        endedAt = try c.decode(Date.self, forKey: .endedAt)
        duration = try c.decode(Double.self, forKey: .duration)
        appVersion = try c.decodeIfPresent(String.self, forKey: .appVersion) ?? "unknown"
        pauses = try c.decodeIfPresent([Pause].self, forKey: .pauses) ?? []
        part = try c.decodeIfPresent(Int.self, forKey: .part) ?? 0
        partCount = try c.decodeIfPresent(Int.self, forKey: .partCount) ?? 1
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? WatchTransfer.metadataVersion
        // Never fail a recording over these: a bad value is dropped
        let kind: String? = try? c.decodeIfPresent(String.self, forKey: .kind)
        self.kind = kind.flatMap(RecordingKind.init(rawValue:))
        let notebook: String? = try? c.decodeIfPresent(String.self, forKey: .notebook)
        self.notebook = Notebook.normalize(notebook)
        let planned: Int? = try? c.decodeIfPresent(Int.self, forKey: .plannedMinutes)
        plannedMinutes = Self.validMinutes(planned.map(Double.init))
        let markers: [WatchMarker]? = try? c.decodeIfPresent([WatchMarker].self, forKey: .markers)
        self.markers = WatchMarker.merged([markers ?? []])
        let mode: String? = try? c.decodeIfPresent(String.self, forKey: .mode)
        self.mode = mode == WatchTransfer.alwaysOnMode ? mode : nil
        let final: Bool? = try? c.decodeIfPresent(Bool.self, forKey: .final)
        self.final = final ?? false
        let planItemID: String? = try? c.decodeIfPresent(String.self, forKey: .planItemID)
        self.planItemID = Self.cleanItemID(planItemID)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(recordingID, forKey: .recordingID)
        try c.encode(startedAt, forKey: .startedAt)
        try c.encode(endedAt, forKey: .endedAt)
        try c.encode(duration, forKey: .duration)
        try c.encode(appVersion, forKey: .appVersion)
        try c.encode(pauses, forKey: .pauses)
        try c.encode(part, forKey: .part)
        try c.encode(partCount, forKey: .partCount)
        try c.encode(version, forKey: .version)
        try c.encodeIfPresent(kind, forKey: .kind)
        try c.encodeIfPresent(notebook, forKey: .notebook)
        try c.encodeIfPresent(plannedMinutes, forKey: .plannedMinutes)
        try c.encode(markers, forKey: .markers)
        try c.encodeIfPresent(mode, forKey: .mode)
        if final { try c.encode(final, forKey: .final) }
        try c.encodeIfPresent(planItemID, forKey: .planItemID)
    }

    /// A plan item id: 1 to 64 characters, letters, digits, `-` and `_`.
    static func cleanItemID(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.count <= 64,
              value.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }),
              value.allSatisfy(\.isASCII) else { return nil }
        return value
    }

    /// Wall-clock time of a position in the audio file: the start, plus the
    /// audio before it, plus every pause that happened before it.
    func wallClock(atFileOffset t: Double) -> Date {
        let paused = pauses.filter { $0.at <= t }.reduce(0) { $0 + max(0, $1.length) }
        return startedAt.addingTimeInterval(max(0, t) + paused)
    }

    // MARK: Property-list form (WCSession metadata allows only plist types)

    /// The first-version keys keep their names and types. The optional keys
    /// are added only when set (a property list has no null).
    var dictionary: [String: Any] {
        var d: [String: Any] = [
            WatchTransfer.Key.recordingID: recordingID.uuidString,
            WatchTransfer.Key.startedAt: startedAt,
            WatchTransfer.Key.endedAt: endedAt,
            WatchTransfer.Key.duration: duration,
            WatchTransfer.Key.appVersion: appVersion,
            WatchTransfer.Key.pauses: pauses.map { [$0.at, $0.length] },
            WatchTransfer.Key.part: part,
            WatchTransfer.Key.partCount: partCount,
            WatchTransfer.Key.version: version,
        ]
        if let kind { d[WatchTransfer.Key.kind] = kind.rawValue }
        if let notebook { d[WatchTransfer.Key.notebook] = notebook }
        if let plannedMinutes { d[WatchTransfer.Key.plannedMinutes] = plannedMinutes }
        if !markers.isEmpty { d[WatchTransfer.Key.markers] = markers.map(\.dictionary) }
        if let planItemID { d[WatchTransfer.Key.planItemID] = planItemID }
        if isAlwaysOn {
            // An Always on session is never imported as one recording: no `parts`
            d[WatchTransfer.Key.partCount] = nil
            d[WatchTransfer.Key.mode] = WatchTransfer.alwaysOnMode
            d[WatchTransfer.Key.sessionID] = recordingID.uuidString
            d[WatchTransfer.Key.seq] = part
            d[WatchTransfer.Key.partStart] = startedAt
            d[WatchTransfer.Key.partEnd] = endedAt
            d[WatchTransfer.Key.final] = final
        }
        return d
    }

    init(recordingID: UUID, startedAt: Date, endedAt: Date, duration: TimeInterval,
         appVersion: String, pauses: [Pause] = [], part: Int = 0, partCount: Int = 1,
         version: Int = WatchTransfer.metadataVersion, kind: RecordingKind? = nil,
         notebook: String? = nil, plannedMinutes: Int? = nil, markers: [WatchMarker] = [],
         mode: String? = nil, final: Bool = false, planItemID: String? = nil) {
        self.recordingID = recordingID
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.duration = duration
        self.appVersion = appVersion
        self.pauses = pauses
        self.part = part
        self.partCount = partCount
        self.version = version
        self.kind = kind
        self.notebook = notebook
        self.plannedMinutes = plannedMinutes
        self.markers = markers
        self.mode = mode
        self.final = final
        self.planItemID = planItemID
    }

    /// One Always on part (§8.2): `recordingID` is the session, `part` the
    /// `seq`, the times are this part's.
    static func alwaysOnPart(session: UUID, seq: Int, start: Date, end: Date, duration: TimeInterval,
                             appVersion: String, final: Bool, markers: [WatchMarker]) -> WatchRecordingMetadata {
        WatchRecordingMetadata(recordingID: session, startedAt: start, endedAt: end, duration: duration,
                               appVersion: appVersion, part: seq, partCount: seq + 1, kind: .personal,
                               markers: markers, mode: WatchTransfer.alwaysOnMode, final: final)
    }

    /// The same recording, labeled as one of its parts.
    func forPart(_ index: Int, of count: Int) -> WatchRecordingMetadata {
        var copy = self
        copy.part = index
        copy.partCount = count
        return copy
    }

    /// nil when a required field is missing or out of range. Unknown keys are ignored.
    init?(dictionary d: [String: Any]) {
        if (d[WatchTransfer.Key.mode] as? String) == WatchTransfer.alwaysOnMode {
            self.init(alwaysOnDictionary: d)
            return
        }
        guard let idString = d[WatchTransfer.Key.recordingID] as? String,
              let id = UUID(uuidString: idString),
              let start = Self.date(d[WatchTransfer.Key.startedAt]),
              let end = Self.date(d[WatchTransfer.Key.endedAt]),
              let duration = Self.number(d[WatchTransfer.Key.duration])
        else { return nil }
        let pauses = ((d[WatchTransfer.Key.pauses] as? [Any]) ?? []).compactMap { item -> Pause? in
            guard let pair = item as? [Any], pair.count == 2,
                  let at = Self.number(pair[0]), let length = Self.number(pair[1]) else { return nil }
            return Pause(at: at, length: length)
        }
        self.init(recordingID: id, startedAt: start, endedAt: end, duration: duration,
                  appVersion: (d[WatchTransfer.Key.appVersion] as? String) ?? "unknown",
                  pauses: pauses,
                  part: Self.number(d[WatchTransfer.Key.part]).map { Int($0) } ?? 0,
                  partCount: Self.number(d[WatchTransfer.Key.partCount]).map { Int($0) } ?? 1,
                  version: (d[WatchTransfer.Key.version] as? Int) ?? WatchTransfer.metadataVersion,
                  // Optional keys: a missing or invalid value is dropped, never the recording
                  kind: (d[WatchTransfer.Key.kind] as? String).flatMap(RecordingKind.init(rawValue:)),
                  notebook: Notebook.normalize(d[WatchTransfer.Key.notebook] as? String),
                  plannedMinutes: Self.validMinutes(Self.number(d[WatchTransfer.Key.plannedMinutes])),
                  markers: WatchMarker.merged([((d[WatchTransfer.Key.markers] as? [Any]) ?? []).compactMap {
                      ($0 as? [String: Any]).flatMap(WatchMarker.init(dictionary:))
                  }]),
                  planItemID: Self.cleanItemID(d[WatchTransfer.Key.planItemID] as? String))
        guard isValid else { return nil }
    }

    /// An Always on part (§12): `sessionId` a UUID (and the same as
    /// `recordingId`), `seq` 0 to 100,000 (and the same as `part`),
    /// `partStart < partEnd`, at most 6 minutes. nil otherwise.
    private init?(alwaysOnDictionary d: [String: Any]) {
        guard let session = (d[WatchTransfer.Key.sessionID] as? String).flatMap(UUID.init(uuidString:)),
              let seqNumber = Self.number(d[WatchTransfer.Key.seq]), seqNumber.rounded() == seqNumber,
              seqNumber >= 0, seqNumber <= Double(WatchTransfer.maxSeq),
              let start = Self.date(d[WatchTransfer.Key.partStart]),
              let end = Self.date(d[WatchTransfer.Key.partEnd]),
              let duration = Self.number(d[WatchTransfer.Key.duration])
        else { return nil }
        let seq = Int(seqNumber)
        if let id = d[WatchTransfer.Key.recordingID] as? String, UUID(uuidString: id) != session { return nil }
        if let part = Self.number(d[WatchTransfer.Key.part]), Int(part) != seq { return nil }
        self.init(recordingID: session, startedAt: start, endedAt: end, duration: duration,
                  appVersion: (d[WatchTransfer.Key.appVersion] as? String) ?? "unknown",
                  part: seq, partCount: seq + 1,
                  version: (d[WatchTransfer.Key.version] as? Int) ?? WatchTransfer.metadataVersion,
                  kind: .personal,
                  markers: WatchMarker.merged([((d[WatchTransfer.Key.markers] as? [Any]) ?? []).compactMap {
                      ($0 as? [String: Any]).flatMap(WatchMarker.init(dictionary:))
                  }]),
                  mode: WatchTransfer.alwaysOnMode, final: (d[WatchTransfer.Key.final] as? Bool) ?? false)
        guard isValid else { return nil }
    }

    /// The iPhone's check before it stores (and so acknowledges) a part:
    /// valid, and an Always on part not from the future by more than
    /// 5 minutes (§12). A part that fails stays on the watch.
    func acceptable(now: Date) -> Bool {
        guard isValid else { return false }
        guard isAlwaysOn else { return true }
        return startedAt <= now.addingTimeInterval(WatchTransfer.maxFuture) && endedAt <= now.addingTimeInterval(WatchTransfer.maxFuture)
    }

    /// 1 minute … 12 hours, whole minutes; anything else reads as no limit.
    private static func validMinutes(_ value: Double?) -> Int? {
        guard let value, value.isFinite, value >= 1, value <= Double(RecordingLimit.maxMinutes) else { return nil }
        return Int(value.rounded())
    }

    /// Sane values: ends no earlier than it starts, finite non-negative audio
    /// length, pauses with finite non-negative times, a real part number.
    /// (No upper limit on length: a recording paused overnight is still valid.)
    var isValid: Bool {
        if isAlwaysOn {
            return duration.isFinite && duration >= 0 && endedAt > startedAt
                && endedAt.timeIntervalSince(startedAt) <= WatchTransfer.maxPartSeconds
                && part >= 0 && part <= WatchTransfer.maxSeq && partCount == part + 1
        }
        guard duration.isFinite, duration >= 0, endedAt >= startedAt,
              partCount >= 1, partCount <= WatchTransfer.maxParts, part >= 0, part < partCount else { return false }
        return pauses.allSatisfy { $0.at.isFinite && $0.length.isFinite && $0.at >= 0 && $0.length >= 0 }
    }

    fileprivate static func date(_ value: Any?) -> Date? {
        if let d = value as? Date { return d }
        if let n = value as? Double, n.isFinite { return Date(timeIntervalSince1970: n) }
        return nil
    }

    fileprivate static func number(_ value: Any?) -> Double? {
        if let n = value as? Double { return n.isFinite ? n : nil }
        if let n = value as? Int { return Double(n) }
        if let n = value as? NSNumber { return n.doubleValue.isFinite ? n.doubleValue : nil }
        return nil
    }
}

/// One of today's meetings as the watch sees it (§8.5): what the iPhone
/// sends in `todayPlan`. Times, a title cut to 80 characters, which device
/// records it, whether it is ticked and where it is, and for a missed one
/// why (an optional 8th field: older watches read 7, older iPhones send 7). Today only.
struct WatchTodayItem: Equatable, Sendable, Identifiable {
    var id: String
    var title: String
    var start: Date
    var end: Date
    /// `"iphone"` | `"watch"` | `"mac"`
    var recordOn: String
    var record: Bool
    /// `planned` | `recording` | `recorded` | `missed` | `canceled`
    var state: String
    /// Why it was missed, in the iPhone's words ("You were recording"); missed only, ≤ 80 characters
    var reason: String? = nil

    static let recordOnValues: Set<String> = ["iphone", "watch", "mac"]

    var onWatch: Bool { recordOn == "watch" }

    /// The context form: an array per item, at most 40, titles cut.
    static func context(_ items: [WatchTodayItem]) -> [[Any]] {
        items.prefix(WatchTransfer.maxTodayItems).map {
            var row: [Any] = [$0.id, String($0.title.prefix(WatchTransfer.maxTodayTitle)), $0.start, $0.end, $0.recordOn, $0.record, $0.state]
            if $0.state == "missed", let reason = $0.reason, !reason.isEmpty { row.append(String(reason.prefix(WatchTransfer.maxTodayTitle))) }
            return row
        }
    }

    /// Today's items from a received context, checked again (the watch never
    /// trusts the shape): bad rows are skipped, at most 40, titles cut, by start.
    static func items(fromContext context: [String: Any]) -> [WatchTodayItem] {
        let rows = (context[WatchTransfer.Key.todayPlan] as? [Any]) ?? []
        var out: [WatchTodayItem] = []
        for case let row as [Any] in rows {
            guard row.count >= 7,
                  let id = WatchRecordingMetadata.cleanItemID(row[0] as? String),
                  let title = row[1] as? String,
                  let start = WatchRecordingMetadata.date(row[2]),
                  let end = WatchRecordingMetadata.date(row[3]), end >= start,
                  let recordOn = row[4] as? String, recordOnValues.contains(recordOn),
                  let record = row[5] as? Bool,
                  let state = row[6] as? String else { continue }
            let reason = row.count >= 8 && state == "missed" ? (row[7] as? String).map { String($0.prefix(WatchTransfer.maxTodayTitle)) } : nil
            out.append(WatchTodayItem(id: id, title: String(title.prefix(WatchTransfer.maxTodayTitle)), start: start, end: end,
                                      recordOn: recordOn, record: record, state: state, reason: reason?.isEmpty == false ? reason : nil))
            if out.count == WatchTransfer.maxTodayItems { break }
        }
        return out.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
    }

    /// The watch's **On Apple Watch** switch: `["todayChange": [id, recordOn]]`.
    static func change(id: String, onWatch: Bool) -> [String: Any] {
        [WatchTransfer.Key.todayChange: [id, onWatch ? "watch" : "iphone"]]
    }

    /// The iPhone's read of a `todayChange` (§12: `recordOn` `watch` | `iphone`).
    static func parseChange(_ userInfo: [String: Any]) -> (id: String, recordOn: String)? {
        guard let pair = userInfo[WatchTransfer.Key.todayChange] as? [Any], pair.count == 2,
              let id = WatchRecordingMetadata.cleanItemID(pair[0] as? String),
              let on = pair[1] as? String, on == "watch" || on == "iphone" else { return nil }
        return (id, on)
    }
}

/// A moment marked on the watch (★ Important, ? Question, ✎ the third kind).
/// `at` is wall-clock time on the watch's clock, the clock of the
/// recording's `startedAt`, so it lands on the right transcript line however
/// the parts are joined. `offset` is the seconds of audio before it (pauses
/// excluded); `WatchRecordingMetadata.wallClock(atFileOffset:)` maps it back
/// to `at`. Times and a kind only: there are no notes on the watch.
struct WatchMarker: Codable, Equatable, Sendable, Identifiable {
    var id: UUID
    var kind: MarkerKind
    var at: Date
    var offset: Double?

    enum Key {
        static let id = "id"
        static let kind = "kind"
        static let at = "at"
        static let offset = "offset"
    }

    init(id: UUID = UUID(), kind: MarkerKind = .default, at: Date, offset: Double? = nil) {
        self.id = id
        self.kind = kind
        self.at = at
        self.offset = offset
    }

    enum CodingKeys: String, CodingKey { case id, kind, at, offset }

    /// A kind from a newer build reads as ★ Important (the moment is kept).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        at = try c.decode(Date.self, forKey: .at)
        let kind: String? = try? c.decodeIfPresent(String.self, forKey: .kind)
        // The watch makes the three marks only (typed notes are an iPhone and Mac thing)
        self.kind = kind.flatMap(MarkerKind.mark(rawValue:)) ?? .default
        let offset: Double? = try? c.decodeIfPresent(Double.self, forKey: .offset)
        self.offset = offset.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    }

    var dictionary: [String: Any] {
        var d: [String: Any] = [Key.id: id.uuidString, Key.kind: kind.rawValue, Key.at: at]
        if let offset { d[Key.offset] = offset }
        return d
    }

    /// nil without a valid id and time.
    init?(dictionary d: [String: Any]) {
        guard let id = (d[Key.id] as? String).flatMap(UUID.init(uuidString:)),
              let at = WatchRecordingMetadata.date(d[Key.at]) else { return nil }
        let offset = WatchRecordingMetadata.number(d[Key.offset]).flatMap { $0 >= 0 ? $0 : nil }
        self.init(id: id, kind: (d[Key.kind] as? String).flatMap(MarkerKind.mark(rawValue:)) ?? .default,
                  at: at, offset: offset)
    }

    /// The markers of every part as one list: one per id (the first seen),
    /// in time order, at most `WatchTransfer.maxMarkers`.
    static func merged(_ lists: [[WatchMarker]]) -> [WatchMarker] {
        var seen = Set<UUID>()
        var out: [WatchMarker] = []
        for m in lists.joined() where seen.insert(m.id).inserted { out.append(m) }
        return Array(out.sorted { ($0.at, $0.id.uuidString) < ($1.at, $1.id.uuidString) }.prefix(WatchTransfer.maxMarkers))
    }
}

/// Text shown before the first recording, on the phone and on the watch.
enum RecordingNotice {
    static let text = "Recording laws differ — in many places everyone in the conversation must agree to be recorded. Tell participants you're recording."
}

/// "1:15", "1:02:05"
enum ClockText {
    static func format(_ seconds: TimeInterval) -> String {
        let s = Int(max(0, seconds).rounded(.down))
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }
}
