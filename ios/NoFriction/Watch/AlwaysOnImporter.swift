import Foundation
import SwiftData
import UIKit

/// Always on parts from the Apple Watch become conversations
/// (docs/AUTO_RECORDING.md §8.3, §8.4). A sibling of `WatchImporter`, using
/// the same inbox:
///
/// 1. Each part is staged and acknowledged as it arrives (`PhoneWatchLink`).
/// 2. Parts are transcribed on this iPhone with `FileTranscription`, in
///    `seq` order per session: a later part waits for the earlier ones.
/// 3. The lines feed the session's `ConversationClock` on the parts' own
///    wall-clock time, so parts that arrive late still split where the
///    silences were. Conversations are made and finished as on the iPhone
///    (§7.5): Personal, notebook Always on, `startedBy = always_on`. A
///    conversation's audio is its whole parts, listed in `audioPartsJSON`
///    while it is open and joined into one file when it finishes.
/// 4. Parts with no line in any conversation are deleted once the clock has
///    moved past them.
/// 5. A watch Today item: the conversation that overlaps it is split at the
///    item's start and end (lines by their exact times) and the meeting side
///    becomes the item's recording. Each side's audio is the whole parts it
///    touches with the other side's stretch silenced, so no recording keeps
///    audio of words that are in another recording's transcript.
///
/// One recognizer at a time: `WatchImporter` runs this after its own queue,
/// and parts wait while this iPhone records. Progress is saved after every
/// part; a run cut short resumes at the next part. Nothing here logs text.
@MainActor
final class AlwaysOnImporter {
    struct Env {
        var inbox: WatchInbox
        var audioDirectory: URL
        /// Where the sessions' progress is kept (ids, times, file names)
        var stateURL: URL
        var events: @MainActor (Date, Date) -> [CalendarEventInfo]
        var makeTranscriber: @MainActor () -> FileTranscriber
        var isForeground: @MainActor () -> Bool
        /// False while this iPhone records (one recognizer at a time)
        var mayTranscribe: @MainActor () -> Bool
        var timeZone: () -> TimeZone = { .current }
        /// Today's planned, ticked items recorded on the watch
        var watchItems: @MainActor () -> [TodayPlan.Item] = { [] }
        /// planned → recording, once (`TodayStore.beginStart`); nil when it can't
        var claimItem: @MainActor (String) -> TodayPlan.Item? = { _ in nil }
        var itemStarted: @MainActor (String, UUID) -> Void = { _, _ in }
        var itemRecorded: @MainActor (Meeting) -> Void = { _ in }
        var join: @Sendable ([URL], URL) throws -> Void = { try AudioChunks.join($0, to: $1) }
        var silence: @Sendable (URL, [ClosedRange<Double>]) throws -> Void = { try AudioSilencer.silence($0, ranges: $1) }
        var deletions: WatchAlwaysOnDeletions = .shared
        /// Below this level a filler-only line counts as heard on silence
        var speechLevel: Float = MeetingEndDetector.Config().speechLevel
    }

    /// One part, moved out of the inbox, until no conversation needs it.
    struct PartRecord: Codable, Equatable {
        /// Under `audioDirectory`
        var file: String
        var start: Date
        var end: Date
        var duration: Double
        var final: Bool
        var markers: [WatchMarker] = []
    }

    struct ItemSpan: Codable, Equatable {
        var id: String
        var start: Date
        var end: Date
    }

    struct OpenConversation: Codable, Equatable {
        var meetingID: UUID
        var started: Date
        var lastSpeech: Date
        var firstSeq: Int
        var lastSeq: Int
        /// It began at a split (a Today item's start or end): audio before is the other side's
        var ownStart: Date?
        /// The watch Today item it records
        var item: ItemSpan?
    }

    struct SessionState: Codable, Equatable {
        var nextSeq = 0
        var parts: [Int: PartRecord] = [:]
        var open: OpenConversation?
        /// The duplicate filter's previous line. Transcript text: kept in
        /// memory only, never in the state file (Delete and Strike can't reach it).
        var lastKeptText: String?
        /// Meetings whose join failed: their parts are kept and joined again
        var held: [UUID: [Int]] = [:]
        var ended = false

        enum CodingKeys: String, CodingKey {
            case nextSeq, parts, open, held, ended
        }
    }

    struct Saved: Codable, Equatable {
        var sessions: [UUID: SessionState] = [:]
        /// Sessions done (a late duplicate of one of their parts is dropped)
        var finished: [UUID] = []
    }

    nonisolated static let folder = "watch-always-on"
    /// Shorter parts hold no audio (an empty last part only says the run ended)
    static let minimumPart = 0.05
    static let finishedKept = 200

    let context: ModelContext
    var env: Env
    /// A conversation finished (its recording is complete): automatic notes
    var onConversationFinished: ((Meeting) -> Void)?
    private var busy = false
    private var again = false

    init(context: ModelContext, env: Env) {
        self.context = context
        self.env = env
    }

    /// Part files of a watch Always on session (`watch-always-on/<session>/p<seq>.m4a`).
    nonisolated static func partFile(_ session: UUID, _ seq: Int) -> String {
        "\(folder)/\(session.uuidString)/p\(seq).\(WatchTransfer.fileExtension)"
    }

    /// The session a part file belongs to.
    nonisolated static func session(ofPartFile file: String) -> UUID? {
        let pieces = file.split(separator: "/")
        guard pieces.count == 3, pieces[0] == Substring(folder) else { return nil }
        return UUID(uuidString: String(pieces[1]))
    }

    // MARK: The run

    /// Work through every session's staged parts, in `seq` order. A call
    /// while it runs makes it go again.
    func run() async {
        guard !busy else {
            again = true
            return
        }
        busy = true
        defer { busy = false }
        repeat {
            again = false
            await pass()
        } while again && !Task.isCancelled
    }

    private var transcriber: FileTranscriber?
    /// `SessionState.lastKeptText` per session, in memory only
    private var lastKept: [UUID: String] = [:]

    private func pass() async {
        var saved = load()
        let staged = Dictionary(grouping: env.inbox.alwaysOnParts(), by: \.metadata.recordingID)
        transcriber = nil
        // Sessions with something staged or still in progress, oldest first
        let ids = Set(staged.keys).union(saved.sessions.keys)
        let order = ids.sorted { a, b in
            let ta = staged[a]?.map(\.metadata.startedAt).min() ?? saved.sessions[a]?.parts.values.map(\.start).min() ?? .distantPast
            let tb = staged[b]?.map(\.metadata.startedAt).min() ?? saved.sessions[b]?.parts.values.map(\.start).min() ?? .distantPast
            return (ta, a.uuidString) < (tb, b.uuidString)
        }
        for session in order {
            if saved.finished.contains(session) {
                for p in staged[session] ?? [] { env.inbox.removePart(session, part: p.metadata.part) }
                continue
            }
            var state = saved.sessions[session] ?? SessionState()
            state.lastKeptText = lastKept[session]
            defer { lastKept[session] = state.ended ? nil : state.lastKeptText }
            let byseq = Dictionary((staged[session] ?? []).map { ($0.metadata.part, $0) }, uniquingKeysWith: { a, _ in a })
            // A part delivered again after it was done
            for (seq, _) in byseq where seq < state.nextSeq { env.inbox.removePart(session, part: seq) }
            await retryHeld(&state)
            var stop = false
            while !state.ended {
                if Task.isCancelled || !env.mayTranscribe() {
                    stop = true
                    break
                }
                let seq = state.nextSeq
                if state.parts[seq] == nil {
                    // Not here yet: a later part waits for it
                    guard let p = byseq[seq] else { break }
                    guard take(p, session: session, into: &state) else { break }
                    saved.sessions[session] = state
                    save(saved)
                }
                guard await process(seq, session: session, state: &state) else {
                    stop = true
                    break
                }
                state.nextSeq = seq + 1
                if state.parts[seq]?.final == true {
                    finishOpen(&state, endedAt: nil, ownEnd: nil)
                    await joinPending(&state)
                    state.ended = true
                }
                sweep(&state)
                saved.sessions[session] = state
                save(saved)
            }
            if state.ended, state.open == nil, state.held.isEmpty {
                sweep(&state)
                saved.sessions[session] = nil
                saved.finished = Array((saved.finished + [session]).suffix(Self.finishedKept))
                try? FileManager.default.removeItem(at: env.audioDirectory.appending(path: "\(Self.folder)/\(session.uuidString)"))
            } else {
                saved.sessions[session] = state
            }
            save(saved)
            if stop { return }
        }
    }

    /// Move a staged part out of the inbox into the session's folder.
    private func take(_ p: WatchInbox.AlwaysOnPart, session: UUID, into state: inout SessionState) -> Bool {
        let m = p.metadata
        let file = Self.partFile(session, m.part)
        let target = env.audioDirectory.appending(path: file)
        do {
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: p.audioURL, to: target)
        } catch {
            return false
        }
        state.parts[m.part] = PartRecord(file: file, start: m.startedAt, end: m.endedAt, duration: m.duration,
                                         final: m.final, markers: m.markers)
        env.inbox.removePart(session, part: m.part)
        return true
    }

    // MARK: One part

    private struct Line {
        var text: String
        var start: Double
        var end: Double
        var words: [WordTiming]
        var nearSilence: Bool
    }

    /// Transcribe one part and feed its lines to the clock. False when it
    /// must wait (cut short, no permission yet, a recording started).
    private func process(_ seq: Int, session: UUID, state: inout SessionState) async -> Bool {
        guard let part = state.parts[seq] else { return false }
        let url = env.audioDirectory.appending(path: part.file)
        // A conversation deleted while it was still being made: its parts
        // up to the delete are not brought back
        if let open = state.open, fetch(open.meetingID) == nil { state.open = nil }
        let deletedUntil = env.deletions.deletedUntil(session)
        var lines: [Line] = []
        if part.duration >= Self.minimumPart, deletedUntil.map({ part.end > $0 }) ?? true,
           FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            do {
                lines = try await transcribe(url, duration: part.duration)
            } catch {
                return false
            }
        }
        var clock = makeClock(state)
        let tz = env.timeZone()
        var lastFinished: (id: UUID, end: Date)?
        for line in lines.sorted(by: { $0.start < $1.start }) {
            let wall = part.start.addingTimeInterval(line.start)
            if let deletedUntil, wall <= deletedUntil { continue }
            let text: String, words: [WordTiming]
            switch TranscriptFilter.clean(line.text, words: line.words, nearSilence: line.nearSilence, previous: state.lastKeptText) {
            case .drop:
                _ = clock.segment(at: wall, kept: false, timeZone: tz)
                continue
            case .keep(let cleaned, let kept, _):
                text = cleaned
                words = kept
            }
            state.lastKeptText = text
            // A watch Today item begins or ends between the open conversation and this line: split there
            var ownStart: Date?
            if let open = state.open {
                let region = itemRegion(at: wall, open: open)
                if region?.id != open.item?.id {
                    let boundary = region?.start ?? open.item?.end ?? wall
                    lastFinished = finishOpen(&state, endedAt: min(open.lastSpeech.addingTimeInterval(ConversationClock.endPad), boundary),
                                              ownEnd: boundary)
                    await joinPending(&state)
                    clock.state = .idle
                    ownStart = boundary
                }
            }
            for event in clock.segment(at: wall, kept: true, timeZone: tz) {
                switch event {
                case .finished(_, _, let endedAt):
                    lastFinished = finishOpen(&state, endedAt: endedAt, ownEnd: nil)
                    await joinPending(&state)
                case .opened(let started):
                    openConversation(&state, started: started, seq: seq, ownStart: ownStart)
                    if let id = state.open?.meetingID { clock.setID(id.uuidString) }
                case .slept:
                    break
                }
            }
            clock.extend(wall.addingTimeInterval(max(0, line.end - line.start)), timeZone: tz)
            guard var open = state.open, let meeting = fetch(open.meetingID) else { continue }
            if case .open(_, _, let last) = clock.state { open.lastSpeech = last }
            open.lastSeq = max(open.lastSeq, seq)
            state.open = open
            let offset = offsetOf(seq, in: open, state: state)
            // Saved before the app died: the same line isn't added twice
            if meeting.segments.contains(where: { abs($0.start.timeIntervalSince(wall)) < 0.001 && $0.text == text }) { continue }
            let segment = Segment(text: text, start: wall, duration: max(0, line.end - line.start), audioOffset: offset + line.start,
                                  wordTimings: words.map { WordTiming(location: $0.location, length: $0.length,
                                                                      start: $0.start + offset, end: $0.end + offset) })
            context.insert(segment)
            segment.meeting = meeting
            writeParts(meeting, open, state)
        }
        // The clock on the part's own time: silence to its end can finish it
        for event in clock.settle(part.end, timeZone: tz) {
            if case .finished(_, _, let endedAt) = event {
                lastFinished = finishOpen(&state, endedAt: endedAt, ownEnd: nil)
            }
        }
        // The marks made in this part go to the conversation they were made in
        for mark in part.markers {
            let target: UUID?
            if let open = state.open, mark.at >= open.started {
                target = open.meetingID
            } else if let last = lastFinished, mark.at <= last.end {
                target = last.id
            } else {
                target = nil
            }
            addMarker(mark, to: target)
        }
        try? context.save()
        await joinPending(&state)
        return true
    }

    private func transcribe(_ url: URL, duration: Double) async throws -> [Line] {
        if transcriber == nil {
            let t = env.makeTranscriber()
            try await t.prepare(interactive: env.isForeground())
            transcriber = t
        }
        guard let transcriber else { return [] }
        let levels = try? await Task.detached(priority: .utility) { try AudioChunks.levels(of: url) }.value
        let chunks = AudioChunks.plan(from: 0, duration: levels?.duration ?? duration,
                                      maxChunk: transcriber.preferredChunkSeconds, levels: levels)
        var out: [Line] = []
        for chunk in chunks {
            if Task.isCancelled || !env.mayTranscribe() { throw CancellationError() }
            let temp = FileManager.default.temporaryDirectory.appending(path: "nf-chunk-\(UUID().uuidString).caf")
            defer { try? FileManager.default.removeItem(at: temp) }
            try await Task.detached(priority: .utility) { try AudioChunks.export(url, range: chunk, to: temp) }.value
            for line in try await transcriber.transcribe(fileAt: temp, vocabulary: []) {
                let start = chunk.lowerBound + max(0, line.start)
                let end = chunk.lowerBound + max(line.end, line.start)
                let peak = levels?.peak(max(0, start - 1)...(end + 1))
                out.append(Line(text: line.text, start: start, end: end,
                                words: line.words.map { WordTiming(location: $0.location, length: $0.length,
                                                                   start: $0.start + chunk.lowerBound, end: $0.end + chunk.lowerBound) },
                                nearSilence: peak.map { $0 < env.speechLevel } ?? false))
            }
        }
        return out
    }

    // MARK: Conversations

    private func makeClock(_ state: SessionState) -> ConversationClock {
        var clock = ConversationClock()
        if let open = state.open {
            clock.state = .open(id: open.meetingID.uuidString, started: open.started, lastSpeech: open.lastSpeech)
        }
        return clock
    }

    /// The watch Today item a moment belongs to: the open conversation's,
    /// or one still planned and ticked.
    private func itemRegion(at t: Date, open: OpenConversation?) -> ItemSpan? {
        if let item = open?.item, t >= item.start, t < item.end { return item }
        return env.watchItems()
            .first { $0.record && $0.state == .planned && $0.recordOn == .watch && t >= $0.startAt && t < $0.endAt }
            .map { ItemSpan(id: $0.id, start: $0.startAt, end: $0.endAt) }
    }

    private func openConversation(_ state: inout SessionState, started: Date, seq: Int, ownStart: Date?) {
        let meeting = Meeting(title: AlwaysOnController.conversationTitle(started, timeZone: env.timeZone()), startedAt: started)
        meeting.kind = .personal
        meeting.courseName = AlwaysOnController.notebook
        meeting.startedBy = Meeting.StartedBy.alwaysOn
        meeting.source = Meeting.Source.watch
        var span: ItemSpan?
        if let region = itemRegion(at: started, open: nil), let item = env.claimItem(region.id) {
            // The meeting side becomes the item's recording (§8.4)
            span = region
            meeting.title = item.title
            meeting.startedBy = Meeting.StartedBy.today
            meeting.planItemID = item.id
            meeting.kind = RecordingKind(stored: item.recordingKind)
            meeting.courseName = Notebook.normalize(item.notebook)
            if let eventID = item.eventID,
               let event = env.events(item.startAt.addingTimeInterval(-60), item.endAt.addingTimeInterval(60)).first(where: { $0.id == eventID }) {
                MeetingLinker.link(meeting, to: event, in: context)
                meeting.title = item.title
            }
        }
        context.insert(meeting)
        let open = OpenConversation(meetingID: meeting.id, started: started, lastSpeech: started, firstSeq: seq, lastSeq: seq,
                                    ownStart: ownStart, item: span)
        state.open = open
        writeParts(meeting, open, state)
        try? context.save()
        if let span { env.itemStarted(span.id, meeting.id) }
    }

    /// Seconds into the conversation's audio where part `seq` starts (its
    /// whole parts, joined in order).
    private func offsetOf(_ seq: Int, in open: OpenConversation, state: SessionState) -> Double {
        guard seq > open.firstSeq else { return 0 }
        return (open.firstSeq..<seq).reduce(0) { $0 + (state.parts[$1]?.duration ?? 0) }
    }

    private func writeParts(_ meeting: Meeting, _ open: OpenConversation, _ state: SessionState) {
        meeting.audioParts = (open.firstSeq...open.lastSeq).compactMap { k in
            state.parts[k].map { Meeting.AudioPart(file: $0.file, offset: offsetOf(k, in: open, state: state)) }
        }
    }

    /// Joins waiting to run (`joinPending`), so a finish never awaits in the middle of the clock's events.
    private var joinQueue: [(id: UUID, seqs: [Int], ranges: [ClosedRange<Double>])] = []

    /// The open conversation ends. Its audio is joined (by `joinPending`) from its
    /// whole parts, with what lies outside `ownStart`…`ownEnd` silenced.
    @discardableResult
    private func finishOpen(_ state: inout SessionState, endedAt: Date?, ownEnd: Date?) -> (id: UUID, end: Date)? {
        guard let open = state.open else { return nil }
        state.open = nil
        guard let meeting = fetch(open.meetingID) else { return nil }
        let end = max(endedAt ?? open.lastSpeech.addingTimeInterval(ConversationClock.endPad), meeting.startedAt)
        meeting.endedAt = end
        if open.item == nil, meeting.calendarEventID == nil {
            let events = env.events(meeting.startedAt.addingTimeInterval(-3600), end.addingTimeInterval(3600))
            if let event = CalendarMatching.bestEvent(start: meeting.startedAt, end: end, in: events) {
                MeetingLinker.link(meeting, to: event, in: context)
            }
        }
        let seqs = Array(open.firstSeq...open.lastSeq)
        let total = seqs.reduce(0) { $0 + (state.parts[$1]?.duration ?? 0) }
        func seconds(_ t: Date) -> Double {
            for k in seqs {
                guard let p = state.parts[k] else { continue }
                if t < p.end || k == seqs.last {
                    return min(total, offsetOf(k, in: open, state: state) + max(0, min(p.duration, t.timeIntervalSince(p.start))))
                }
            }
            return 0
        }
        var ranges: [ClosedRange<Double>] = []
        if let ownStart = open.ownStart {
            let s = seconds(ownStart)
            if s > 0 { ranges.append(0...s) }
        }
        if let ownEnd {
            let s = seconds(ownEnd)
            if s < total { ranges.append(s...total) }
        }
        state.held[meeting.id] = seqs
        joinQueue.append((meeting.id, seqs, ranges))
        try? context.save()
        if open.item != nil { env.itemRecorded(meeting) }
        return (meeting.id, end)
    }

    private func joinPending(_ state: inout SessionState) async {
        while !joinQueue.isEmpty {
            let job = joinQueue.removeFirst()
            await join(job.id, seqs: job.seqs, ranges: job.ranges, state: &state)
        }
    }

    /// Joins that failed before (kept parts), tried again.
    private func retryHeld(_ state: inout SessionState) async {
        for (id, seqs) in state.held where !joinQueue.contains(where: { $0.id == id }) {
            await join(id, seqs: seqs, ranges: [], state: &state)
        }
    }

    private func join(_ id: UUID, seqs: [Int], ranges: [ClosedRange<Double>], state: inout SessionState) async {
        guard fetch(id) != nil else {
            state.held[id] = nil
            return
        }
        let urls = seqs.compactMap { state.parts[$0] }.map { env.audioDirectory.appending(path: $0.file) }
            .filter { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
        let name = "\(id.uuidString).\(WatchTransfer.fileExtension)"
        let destination = env.audioDirectory.appending(path: name)
        let join = env.join, silence = env.silence
        var ok = false
        // A Delete or Strike that silenced the parts while they were read: join again
        for _ in 0..<3 {
            let before = AlwaysOnPartsLedger.count(id)
            ok = await Task.detached(priority: .utility) { () -> Bool in
                guard !urls.isEmpty else { return false }
                try? FileManager.default.removeItem(at: destination)
                do {
                    try join(urls, destination)
                    if !ranges.isEmpty { try silence(destination, ranges) }
                    return true
                } catch {
                    try? FileManager.default.removeItem(at: destination)
                    return false
                }
            }.value
            if AlwaysOnPartsLedger.count(id) == before { break }
        }
        guard let meeting = fetch(id) else {
            try? FileManager.default.removeItem(at: destination)
            state.held[id] = nil
            return
        }
        if ok || urls.isEmpty {
            if ok { meeting.audioFileName = name }
            meeting.audioParts = []
            state.held[id] = nil
        }
        try? context.save()
        if ok || urls.isEmpty { onConversationFinished?(meeting) }
    }

    private func addMarker(_ mark: WatchMarker, to meetingID: UUID?) {
        guard let meetingID, let meeting = fetch(meetingID) else { return }
        let id = mark.id
        let known = (try? context.fetchCount(FetchDescriptor<MomentMarker>(predicate: #Predicate { $0.id == id }))) ?? 0
        guard known == 0 else { return }
        let marker = MomentMarker(id: id, at: max(mark.at, meeting.startedAt), kind: mark.kind)
        context.insert(marker)
        marker.meeting = meeting
    }

    /// Delete part files no conversation needs: before the open
    /// conversation's first part (or all processed ones with none open),
    /// and not held by a join.
    private func sweep(_ state: inout SessionState) {
        let keepFrom = state.open?.firstSeq ?? state.nextSeq
        let held = Set(state.held.values.joined())
        for (seq, part) in state.parts where seq < keepFrom && !held.contains(seq) {
            try? FileManager.default.removeItem(at: env.audioDirectory.appending(path: part.file))
            state.parts[seq] = nil
        }
    }

    // MARK: Saved progress

    private func load() -> Saved {
        guard let data = try? Data(contentsOf: env.stateURL), let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return Saved() }
        return saved
    }

    private func save(_ saved: Saved) {
        try? FileManager.default.createDirectory(at: env.stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(saved) {
            try? data.write(to: env.stateURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    private func fetch(_ id: UUID) -> Meeting? {
        (try? context.fetch(FetchDescriptor<Meeting>(predicate: #Predicate { $0.id == id })))?.first
    }
}

/// Delete Recording of a watch conversation that was still being made
/// (docs/AUTO_RECORDING.md §10.1): the session's audio up to the delete is
/// not imported into a new conversation. Ids and times only.
struct WatchAlwaysOnDeletions: @unchecked Sendable {
    let defaults: UserDefaults
    static let key = "watchAlwaysOnDeletedUntil"
    static let shared = WatchAlwaysOnDeletions(defaults: .standard)

    func deletedUntil(_ session: UUID) -> Date? {
        (defaults.dictionary(forKey: Self.key)?[session.uuidString] as? Double).map(Date.init(timeIntervalSince1970:))
    }

    func record(_ session: UUID, until date: Date) {
        var all = defaults.dictionary(forKey: Self.key) ?? [:]
        let previous = (all[session.uuidString] as? Double) ?? 0
        all[session.uuidString] = max(previous, date.timeIntervalSince1970)
        // Keep the newest 200 sessions
        if all.count > 200, let oldest = all.min(by: { (($0.value as? Double) ?? 0) < (($1.value as? Double) ?? 0) })?.key {
            all[oldest] = nil
        }
        defaults.set(all, forKey: Self.key)
    }
}

extension AlwaysOnImporter.Env {
    /// The app's real dependencies.
    @MainActor
    static func live(session: RecordingSession, today: TodayStore, alwaysOn: AlwaysOnController) -> Self {
        Self(inbox: .shared,
             audioDirectory: Storage.audio,
             stateURL: Storage.watchInbox.deletingLastPathComponent().appending(path: "watch-always-on.json"),
             events: { from, to in CalendarService.shared.isAuthorized ? CalendarService.shared.events(from: from, to: to) : [] },
             makeTranscriber: { FileTranscribers.best() },
             isForeground: { UIApplication.shared.applicationState == .active },
             // The phone's own recording and its own Always on come first (one recognizer at a time)
             mayTranscribe: { [weak session, weak alwaysOn] in !(session?.isActive ?? false) && !(alwaysOn?.isListening ?? false) },
             watchItems: { [weak today] in (today?.items ?? []).map(\.value).filter { $0.recordOn == .watch } },
             claimItem: { [weak today] id in today?.beginStart(id) },
             itemStarted: { [weak today] id, meetingID in today?.started(id, meetingID: meetingID) },
             itemRecorded: { [weak today] meeting in today?.recorded(meeting) })
    }
}
