import Foundation
import SwiftData

/// One recording. Calendar fields are filled when the recording overlaps an
/// event on the user's calendar.
@Model
final class Meeting {
    @Attribute(.unique) var id: UUID
    var title: String
    var startedAt: Date
    var endedAt: Date?

    // From the calendar invite
    var calendarEventID: String?
    var scheduledStart: Date?
    var scheduledEnd: Date?
    var location: String?
    var meetingURL: String?
    var inviteNotes: String?

    /// File name of the recorded audio (in Documents/Audio)
    var audioFileName: String?
    /// When the audio was removed to save space (Settings → Storage); the
    /// transcript, notes and photos are kept. nil = never removed. Optional,
    /// so older stores migrate without a schema version.
    var audioRemovedAt: Date?

    /// Summary / decisions / action items from the user's AI provider (Markdown)
    var aiNotes: String?
    var aiNotesAt: Date?
    /// The transcript was edited (Delete / Strike) after the notes were made:
    /// the Notes section offers to regenerate. See docs/REDACTION.md.
    var aiNotesStale: Bool = false

    // Apple Watch recordings (docs/WATCH_APP.md). All optional, so stores
    // from before the watch app migrate without a schema version.
    /// "watch" when recorded on Apple Watch; nil when recorded on this device
    var source: String?
    /// The watch's recording id. Each one is imported once.
    var sourceRecordingID: String?
    /// Transcription of an imported recording: see `ImportState`. nil = done (or recorded live).
    var importState: String?
    /// Why the last attempt failed (a system message, never transcript text)
    var importError: String?
    /// Seconds of the audio file transcribed so far: where a resumed run starts
    var importProgress: Double?
    /// Length of the audio file in seconds (imported recordings)
    var audioDuration: Double?
    /// JSON `[[at, length]]`: where the watch recording was paused (file
    /// seconds, wall-clock seconds), to map file time back to clock time
    var sourcePausesJSON: String?

    // Timed recording, type and notebook (docs/TIMED_RECORDING_AND_NOTEBOOKS.md).
    // Optional, so older stores migrate without a schema version.
    /// The **notebook** this recording belongs to ("Acme project", "BIO 101",
    /// "Health"); nil = none. Any type can have one. User-entered; deleted
    /// with the recording. The attribute keeps its first name (it was the
    /// class before notebooks; no data migration). Not `className`: Core Data
    /// resolves that key to NSObject's `className`, the object's class name.
    var courseName: String?
    /// Planned length in minutes ("how long?"); nil = no limit
    var plannedMinutes: Int?
    /// "What is it?": `meeting` / `class` / `personal` (`RecordingKind`).
    /// nil = a meeting: recordings from before types, except those with a
    /// notebook, which `RecordingKindBackfill` made `class` once.
    var recordingKind: String?

    @Relationship(deleteRule: .cascade, inverse: \Segment.meeting) var segments: [Segment] = []
    @Relationship(deleteRule: .cascade, inverse: \Snapshot.meeting) var snapshots: [Snapshot] = []
    @Relationship(deleteRule: .cascade, inverse: \Attendance.meeting) var attendances: [Attendance] = []
    /// "Stricken from the record" markers (and Delete records during their undo window)
    @Relationship(deleteRule: .cascade, inverse: \Redaction.meeting) var redactions: [Redaction] = []
    /// Links the user added (syllabus, readings, slides); docs/LINKS.md
    @Relationship(deleteRule: .cascade, inverse: \MeetingReference.meeting) var references: [MeetingReference] = []
    /// Moments marked while recording (★ / ? / ✎), the lines the user typed
    /// (kind `note`), and the study guide (docs/STUDY_TOOLS.md)
    @Relationship(deleteRule: .cascade, inverse: \MomentMarker.meeting) var markers: [MomentMarker] = []
    @Relationship(deleteRule: .cascade, inverse: \StudyMaterial.meeting) var studyMaterials: [StudyMaterial] = []
    /// Topics (docs/TOPICS_AND_CHAT.md): 1–4 short noun phrases named by the
    /// AI when notes are made or on demand, plus the user's own. Cascade.
    @Relationship(deleteRule: .cascade, inverse: \MeetingTopic.meeting) var topics: [MeetingTopic] = []
    /// Items of the notebook page the user checked off: hashes only, never
    /// the item's text (`NotebookItems`). Cascade; a new model with a
    /// to-many relationship, so older stores migrate without a schema version.
    @Relationship(deleteRule: .cascade, inverse: \NotebookItemDone.meeting) var doneItems: [NotebookItemDone] = []
    /// JSON `[key]`: AI topics the user removed, so a re-run never brings
    /// them back. Keys only (normalized labels), never transcript text.
    /// Optional, so older stores migrate without a schema version.
    var removedTopicKeysJSON: String?
    /// Screen capture (docs/SCREEN_CAPTURE_IOS.md): JSON `[{file, start,
    /// done}]`, app audio ("Transcribe what's playing") waiting to be
    /// transcribed. File names and times only; each file is deleted once
    /// transcribed, and with the recording. Optional (no schema version).
    var screenAudioJSON: String?
    // Today and Always on (docs/AUTO_RECORDING.md §7.2). Optional, so older
    // stores migrate without a schema version.
    /// Who started it: nil = the owner; `today`, `always_on` (`StartedBy`)
    var startedBy: String?
    /// First opened, or used in a Your day, on any device (synced, earliest
    /// wins): "90 days if unused" keeps an opened Always on conversation
    var openedAt: Date?
    /// The Today plan item it recorded (`PlanItem.id`)
    var planItemID: String?
    /// An Always on conversation still in 5-minute parts: JSON `[{"file":
    /// "always-on/<session>/p3.m4a", "offset": seconds}]` (file names under
    /// Storage.audio and where each starts in the conversation's audio).
    /// Cleared when the parts are joined into `audioFileName`.
    var audioPartsJSON: String?

    init(title: String, startedAt: Date = .now) {
        self.id = UUID()
        self.title = title
        self.startedAt = startedAt
    }

    var duration: TimeInterval? { endedAt.map { $0.timeIntervalSince(startedAt) } }

    var orderedSegments: [Segment] { segments.sorted { $0.start < $1.start } }
    var orderedSnapshots: [Snapshot] { snapshots.sorted { $0.takenAt < $1.takenAt } }

    /// Everyone on the invite except you, organizer first.
    var people: [(person: Person, role: String)] {
        attendances
            .compactMap { a in a.person.map { ($0, a.role) } }
            .filter { !$0.0.isSelf }
            .sorted { ($0.1 == "organizer" ? 0 : 1, $0.0.displayName) < ($1.1 == "organizer" ? 0 : 1, $1.0.displayName) }
    }

    /// Plain-text transcript, for sharing, search and AI prompts. Stricken
    /// spans read `[stricken from the record]`; struck screens appear at their
    /// capture time as `[screen stricken from the record]`.
    var transcriptText: String { RedactionText.plainTranscript(self) }

    /// Strike markers for screens, oldest first.
    var screenStrikes: [Redaction] {
        redactions.filter { $0.isStrike && $0.kind == Redaction.Kind.screen.rawValue }
            .sorted { ($0.coveredFrom ?? $0.createdAt) < ($1.coveredFrom ?? $1.createdAt) }
    }

    func redaction(id: UUID) -> Redaction? { redactions.first { $0.id == id } }

    enum Source { static let watch = "watch" }

    /// Where an imported recording's transcription stands.
    enum ImportState: String {
        /// Waiting its turn (or for the app to come to the foreground)
        case pending
        case transcribing
        /// Stopped with `importError`; Retry starts again where it stopped
        case failed
    }

    var isFromWatch: Bool { source == Source.watch }

    /// `startedBy` values
    enum StartedBy {
        static let today = "today"
        static let alwaysOn = "always_on"
    }
    var isAlwaysOn: Bool { startedBy == StartedBy.alwaysOn }

    /// One part of an Always on conversation still in parts.
    struct AudioPart: Codable, Equatable, Sendable {
        /// Under Storage.audio
        var file: String
        /// Seconds into the conversation's audio
        var offset: Double
    }
    var audioParts: [AudioPart] {
        get {
            guard let json = audioPartsJSON, let data = json.data(using: .utf8) else { return [] }
            return (try? JSONDecoder().decode([AudioPart].self, from: data)) ?? []
        }
        set {
            audioPartsJSON = newValue.isEmpty ? nil : (try? JSONEncoder().encode(newValue)).flatMap { String(data: $0, encoding: .utf8) }
        }
    }

    /// What the recording is (nil or unknown reads as Meeting).
    var kind: RecordingKind {
        get { RecordingKind(stored: recordingKind) }
        set { recordingKind = newValue.rawValue }
    }
    var importPhase: ImportState? { importState.flatMap(ImportState.init(rawValue:)) }

    /// 0…1 while an imported recording is being transcribed
    var importFraction: Double? {
        guard importPhase != nil, let total = audioDuration, total > 0 else { return nil }
        return min(1, max(0, (importProgress ?? 0) / total))
    }
}

/// A finalized stretch of transcript.
@Model
final class Segment {
    /// May contain strike marker tokens (`RedactionText.markerToken`), never the stricken words.
    var text: String
    var start: Date
    var duration: TimeInterval
    var meeting: Meeting?
    /// Where this line starts in the meeting's audio file, in seconds. nil for
    /// lines recorded before word timings were stored.
    var audioOffset: Double?
    /// JSON `[WordTiming]`: per-word audio times, so Delete / Strike can
    /// silence exactly those words. nil when the engine gave none.
    var wordTimingsJSON: String?
    /// "screen": transcribed from the audio of what was playing during
    /// screen capture (shown as "On screen"); nil = the microphone. Such a
    /// line has no audio in the recording's file. Optional (no schema version).
    var source: String?
    /// Stable id across devices (Sync with your Mac, docs/SYNC.md): given the
    /// first time the line syncs, or the Mac's id for a line from the Mac.
    /// Optional, so older stores migrate without a schema version.
    var syncID: UUID?

    init(text: String, start: Date, duration: TimeInterval, audioOffset: Double? = nil, wordTimings: [WordTiming] = []) {
        self.text = text
        self.start = start
        self.duration = duration
        self.audioOffset = audioOffset
        self.wordTimings = wordTimings
    }

    var wordTimings: [WordTiming] {
        get {
            guard let json = wordTimingsJSON, let data = json.data(using: .utf8) else { return [] }
            return (try? JSONDecoder().decode([WordTiming].self, from: data)) ?? []
        }
        set {
            wordTimingsJSON = newValue.isEmpty ? nil : (try? JSONEncoder().encode(newValue)).flatMap { String(data: $0, encoding: .utf8) }
        }
    }

    /// Heard from what was playing on screen, not from the microphone.
    var isFromScreen: Bool { source == Snapshot.Source.screen }
}

/// One word's place in the segment text (UTF-16 offsets) and in the audio file (seconds).
struct WordTiming: Codable, Equatable, Sendable {
    var location: Int
    var length: Int
    var start: Double
    var end: Double

    var range: NSRange { NSRange(location: location, length: length) }
}

/// One Delete or Strike action (docs/REDACTION.md "Data model"). Records
/// that something was removed, where and when — never what. Strike records
/// are permanent markers; Delete records exist only during the 5-second undo
/// window (so a crash in that window still finishes the purge at next launch).
@Model
final class Redaction {
    enum Kind: String { case words, line, screen }
    enum Action: String { case delete, strike }

    @Attribute(.unique) var id: UUID
    /// words | line | screen
    var kind: String
    /// delete | strike
    var action: String
    /// Seconds into the meeting's audio covered by the removal
    var mediaStart: Double
    var mediaEnd: Double
    /// Wall-clock meeting time covered (for the marker caption)
    var coveredFrom: Date?
    var coveredTo: Date?
    var createdAt: Date
    var reason: String?
    var meeting: Meeting?
    /// Delete records only, while pending: JSON `[[start, end]]` audio ranges
    /// and `[fileName]` photo files still to purge. Positions and file names, never content.
    var pendingAudioJSON: String?
    var pendingFilesJSON: String?

    init(id: UUID = UUID(), kind: Kind, action: Action, mediaStart: Double, mediaEnd: Double,
         coveredFrom: Date?, coveredTo: Date?, reason: String? = nil, createdAt: Date = .now) {
        self.id = id
        self.kind = kind.rawValue
        self.action = action.rawValue
        self.mediaStart = mediaStart
        self.mediaEnd = mediaEnd
        self.coveredFrom = coveredFrom
        self.coveredTo = coveredTo
        self.reason = reason
        self.createdAt = createdAt
    }

    var isStrike: Bool { action == Action.strike.rawValue }
}

/// A photo of a slide, whiteboard or screen taken during a meeting, or a
/// screen kept by screen capture (docs/SCREEN_CAPTURE_IOS.md).
@Model
final class Snapshot {
    var fileName: String
    var takenAt: Date
    var meeting: Meeting?
    /// "screen" when kept by screen capture; nil = a photo. Optional, so
    /// older stores migrate without a schema version.
    var source: String?
    /// Stable id across devices (Sync with your Mac, docs/SYNC.md): given the
    /// first time it syncs, or the Mac's id for a screen from the Mac. Optional.
    var syncID: UUID?

    init(fileName: String, takenAt: Date = .now) {
        self.fileName = fileName
        self.takenAt = takenAt
    }

    var fileURL: URL { Storage.snapshots.appending(path: fileName) }

    enum Source { static let screen = "screen" }

    /// Kept by screen capture, not taken with the camera or picked from Photos.
    var isScreen: Bool { source == Source.screen }
}

/// Someone from a calendar invite. One per email, shared across meetings.
@Model
final class Person {
    @Attribute(.unique) var email: String
    var name: String?
    var company: String?
    var linkedinURL: String?
    var isSelf: Bool = false
    @Relationship(deleteRule: .cascade, inverse: \Attendance.person) var attendances: [Attendance] = []

    init(email: String, name: String? = nil, company: String? = nil) {
        self.email = email.lowercased()
        self.name = name
        self.company = company
    }

    var displayName: String { name ?? PersonNames.guess(fromEmail: email) }

    var initials: String {
        let parts = displayName.split(whereSeparator: { $0 == " " || $0 == "." || $0 == "-" })
        let letters = parts.prefix(2).compactMap(\.first).map(String.init).joined()
        return letters.isEmpty ? "?" : letters.uppercased()
    }

    var meetings: [Meeting] {
        attendances.compactMap(\.meeting).sorted { $0.startedAt > $1.startedAt }
    }
}

@Model
final class Attendance {
    /// "organizer" or "attendee"
    var role: String
    var meeting: Meeting?
    var person: Person?

    init(role: String) { self.role = role }
}

enum Storage {
    static let documents = URL.documentsDirectory
    static let audio = documents.appending(path: "Audio", directoryHint: .isDirectory)
    static let snapshots = documents.appending(path: "Snapshots", directoryHint: .isDirectory)
    /// Apple Watch recordings received but not yet imported (file + metadata JSON)
    static let watchInbox = documents.appending(path: "WatchInbox", directoryHint: .isDirectory)

    static let modelTypes: [any PersistentModel.Type] = [
        Meeting.self, Segment.self, Snapshot.self, Person.self, Attendance.self, Redaction.self,
        MeetingReference.self, MomentMarker.self, StudyMaterial.self,
        MeetingTopic.self, ChatThread.self, ChatThreadMessage.self,
        NotebookItemDone.self,
        // Today and Always on (docs/AUTO_RECORDING.md §7.2)
        PlanItem.self, TodayRule.self, DayNote.self,
    ]

    /// The app's store. Opened in App.init, before any view, because Apple
    /// Watch recordings can arrive while the app runs in the background.
    @MainActor
    static func makeContainer() -> ModelContainer {
        do {
            return try ModelContainer(for: Schema(modelTypes))
        } catch {
            fatalError("Couldn't open the meeting store: \(error.localizedDescription)")
        }
    }

    static func prepare() {
        for dir in [audio, snapshots, watchInbox] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}

/// Once, at the first launch with recording types: a recording with a
/// notebook was a class (the field was "Class" until then), so it becomes
/// `class`; every other one stays nil, which means meeting. It runs once, so
/// a notebook added to a meeting later never turns it into a class.
enum RecordingKindBackfill {
    static let doneKey = "recordingKindBackfillDone"

    /// Returns how many recordings became classes.
    @MainActor
    @discardableResult
    static func run(_ context: ModelContext, defaults: UserDefaults = .standard) -> Int {
        guard !defaults.bool(forKey: doneKey) else { return 0 }
        let classes = (try? context.fetch(FetchDescriptor<Meeting>(
            predicate: #Predicate { $0.courseName != nil && $0.recordingKind == nil }))) ?? []
        for m in classes { m.recordingKind = RecordingKind.class.rawValue }
        if !classes.isEmpty {
            // Not marked done if it couldn't be saved: tried again next launch
            guard (try? context.save()) != nil else { return 0 }
        }
        defaults.set(true, forKey: doneKey)
        return classes.count
    }
}

enum PersonNames {
    /// "jane.doe@acme.com" → "Jane Doe"
    static func guess(fromEmail email: String) -> String {
        let local = email.split(separator: "@").first.map(String.init) ?? email
        return local
            .split(whereSeparator: { ".-_+".contains($0) })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }

    private static let personalDomains: Set<String> = [
        "gmail.com", "googlemail.com", "icloud.com", "me.com", "mac.com", "outlook.com",
        "hotmail.com", "live.com", "yahoo.com", "aol.com", "proton.me", "protonmail.com",
    ]

    /// "jane@acme-corp.com" → "Acme Corp"; nil for personal mail.
    static func company(fromEmail email: String) -> String? {
        guard let domain = email.split(separator: "@").last.map({ String($0).lowercased() }),
              !personalDomains.contains(domain) else { return nil }
        let labels = domain.split(separator: ".")
        guard labels.count >= 2 else { return nil }
        let name = labels[labels.count - 2]
        return name.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}

// MARK: - Today and Always on (docs/AUTO_RECORDING.md §7.2)

/// One meeting of a day's Today plan: the Mac's `autorecord_plan_items`
/// columns. Calendar data (title, times, link), like a recording's title;
/// never transcript text. `TodayStore` is its only writer.
@Model
final class PlanItem {
    #Unique<PlanItem>([\.syncID], [\.day, \.eventKey])
    @Attribute(.unique) var id: String
    /// Stable across devices (sync, E2)
    var syncID: String
    /// Local `YYYY-MM-DD` of the plan
    var day: String
    var eventKey: String
    var eventID: String?
    var title: String
    var startAt: Date
    var endAt: Date
    var meetingURL: String?
    var record: Bool
    /// `TodayPlan.RecordOn`
    var recordOn: String
    /// `TodayPlan.Screens` (`none` | `ask` on this device)
    var screens: String
    /// `TodayPlan.Why`
    var why: String
    var userSet: Bool
    var recordingKind: String?
    var notebook: String?
    /// `TodayPlan.ItemState`
    var state: String
    /// `TodayPlan.MissReason`, for Missed
    var reason: String?
    /// The recording it made (a `Meeting.id`); nil after that recording was deleted
    var meetingID: String?
    var modifiedAt: Date

    init(_ v: TodayPlan.Item) {
        id = v.id
        syncID = v.syncID
        day = v.day
        eventKey = v.eventKey
        title = v.title
        startAt = v.startAt
        endAt = v.endAt
        record = v.record
        recordOn = v.recordOn.rawValue
        screens = v.screens.rawValue
        why = v.why.rawValue
        userSet = v.userSet
        state = v.state.rawValue
        modifiedAt = v.modifiedAt
        update(from: v)
    }

    func update(from v: TodayPlan.Item) {
        syncID = v.syncID
        day = v.day
        eventKey = v.eventKey
        eventID = v.eventID
        title = v.title
        startAt = v.startAt
        endAt = v.endAt
        meetingURL = v.meetingURL
        record = v.record
        recordOn = v.recordOn.rawValue
        screens = v.screens.rawValue
        why = v.why.rawValue
        userSet = v.userSet
        recordingKind = v.recordingKind
        notebook = v.notebook
        state = v.state.rawValue
        reason = v.reason?.rawValue
        meetingID = v.meetingID
        modifiedAt = v.modifiedAt
    }

    var value: TodayPlan.Item {
        TodayPlan.Item(id: id, syncID: syncID, day: day, eventKey: eventKey, eventID: eventID, title: title,
                       startAt: startAt, endAt: endAt, meetingURL: meetingURL, record: record,
                       recordOn: TodayPlan.RecordOn(rawValue: recordOn) ?? .iphone,
                       screens: TodayPlan.Screens(rawValue: screens) ?? TodayPlan.Screens.none,
                       why: TodayPlan.Why(rawValue: why) ?? TodayPlan.Why.none, userSet: userSet,
                       recordingKind: recordingKind, notebook: notebook,
                       state: itemState, reason: reason.flatMap(TodayPlan.MissReason.init(rawValue:)),
                       meetingID: meetingID, modifiedAt: modifiedAt)
    }

    var itemState: TodayPlan.ItemState { TodayPlan.ItemState(rawValue: state) ?? .canceled }
}

/// A standing Today rule (E1): always or never record a series, a person,
/// or meetings with a call link. At most 200.
@Model
final class TodayRule {
    #Unique<TodayRule>([\.syncID], [\.kind, \.value])
    @Attribute(.unique) var id: String
    var syncID: String
    /// `TodayPlan.RuleKind`
    var kind: String
    /// Series: the external id or event id; person: the lowercased email; call link: ""
    var value: String
    /// What the list shows: the title or the person's name
    var label: String
    /// `TodayPlan.RuleAction`
    var action: String
    var recordOn: String
    var screens: String
    var createdAt: Date
    var modifiedAt: Date

    init(_ r: TodayPlan.Rule) {
        id = r.id
        syncID = r.syncID
        kind = r.kind.rawValue
        value = r.value
        label = r.label
        action = r.action.rawValue
        recordOn = r.recordOn.rawValue
        screens = r.screens.rawValue
        createdAt = r.createdAt
        modifiedAt = r.modifiedAt
    }

    var rule: TodayPlan.Rule? {
        guard let kind = TodayPlan.RuleKind(rawValue: kind), let action = TodayPlan.RuleAction(rawValue: action) else { return nil }
        return TodayPlan.Rule(id: id, syncID: syncID, kind: kind, value: value, label: label, action: action,
                              recordOn: TodayPlan.RecordOn(rawValue: recordOn) ?? .iphone,
                              screens: TodayPlan.Screens(rawValue: screens) ?? TodayPlan.Screens.none,
                              createdAt: createdAt, modifiedAt: modifiedAt)
    }
}

/// Your day (E3, Pro): one page of notes for a day, made from that day's
/// recordings. Text made from transcripts, so it joins the Delete and Strike
/// purge (`DayNoteStore.purge`, docs/REDACTION.md). Not synced.
@Model
final class DayNote {
    @Attribute(.unique) var id: UUID
    /// Local `YYYY-MM-DD`
    @Attribute(.unique) var day: String
    /// Empty after a purge removed it (`removedNote` says why)
    var markdown: String
    var modelUsed: String?
    var createdAt: Date
    /// The recordings it was made from (`Meeting.id` strings)
    var sourceMeetingIDs: [String] = []
    /// `edited`: a Delete or Strike in one of its recordings removed it
    var removedNote: String?

    init(day: String, markdown: String, modelUsed: String?, sourceMeetingIDs: [String], createdAt: Date = .now) {
        self.id = UUID()
        self.day = day
        self.markdown = markdown
        self.modelUsed = modelUsed
        self.createdAt = createdAt
        self.sourceMeetingIDs = sourceMeetingIDs
    }

    static let removedMarker = "Your day was removed because a recording changed. Make again."
    var wasRemoved: Bool { removedNote != nil && markdown.isEmpty }
}
