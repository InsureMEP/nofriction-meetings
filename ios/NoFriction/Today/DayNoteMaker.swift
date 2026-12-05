import CryptoKit
import Foundation
import SwiftData

/// Your day (docs/AUTO_RECORDING.md §5.7, E3, Pro): one page of notes for a
/// day: what was decided, to-dos, follow-ups, people, and a line per
/// conversation and meeting. Made from the day's recordings: each gets its
/// notes first (the notes pipeline), then one request through the iOS AI
/// client makes the page from those notes and the typed notes, at most 40
/// recordings and 1,500 characters of notes each. Saved only if no source's
/// transcript changed meanwhile (the guide's fingerprint check).
@MainActor
enum DayNoteMaker {
    static let maxRecordings = 40
    static let maxNotesChars = 1_500

    enum Failure: LocalizedError, Equatable {
        case notPro, noAI, nothing, empty, sourceChanged

        var errorDescription: String? {
            switch self {
            case .notPro: "Your day is part of noFriction Pro."
            case .noAI: "Set up AI in Settings first."
            case .nothing: "No recordings that day yet."
            case .empty: "Couldn't make Your day: the AI gave no answer. Try again."
            case .sourceChanged: "A recording changed while Your day was being made. Make again."
            }
        }
    }

    static let system = """
        You write one page of notes for a person's day from the notes of each conversation and meeting \
        they recorded. Answer in Markdown with exactly these sections:
        ## Decided
        (bullets; "Nothing decided." if none)
        ## To do
        (bullets as "- task (who, when)" only with who and when stated; never invent them)
        ## Follow up
        (bullets: people to get back to and what about; "None." if none)
        ## People
        (bullets: who came up and in what)
        ## The day
        (one bullet per recording, in time order, starting with its time: what it was about, in one line)
        Use only what the notes say. Never invent names, numbers, owners or dates.
        """

    /// The day's recordings (Always on conversations and every other one
    /// that started that day and is finished), the 40 longest, in time order.
    static func recordings(day: String, context: ModelContext, timeZone: TimeZone = .current) -> [Meeting] {
        guard let start = dayStart(day, timeZone: timeZone) else { return [] }
        let end = TodayPlan.dayBounds(of: start, timeZone: timeZone).end
        let all = (try? context.fetch(FetchDescriptor<Meeting>(predicate: #Predicate { $0.startedAt >= start && $0.startedAt < end }))) ?? []
        return all.filter { $0.endedAt != nil && StudyInput(meeting: $0).hasTranscript }
            .sorted { ($0.duration ?? 0) > ($1.duration ?? 0) }
            .prefix(maxRecordings)
            .sorted { $0.startedAt < $1.startedAt }
    }

    /// The sources as they read now: ids and each transcript's fingerprint.
    static func fingerprint(_ meetings: [Meeting]) -> String {
        let text = meetings.map { "\($0.id.uuidString):\(StudyInput(meeting: $0).fingerprint)" }.joined(separator: "\n")
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The request's user message: per recording its time, title, notes (cut
    /// to 1,500 characters) and typed notes.
    static func userMessage(_ meetings: [Meeting], day: String, timeZone: TimeZone = .current) -> String {
        let time = DateFormatter()
        time.locale = Locale(identifier: "en_US_POSIX")
        time.timeZone = timeZone
        time.dateFormat = "h:mm a"
        var out = "Day: \(day)\n"
        for m in meetings {
            let what = m.isAlwaysOn ? "conversation" : m.kind.label.lowercased()
            out += "\n### \(time.string(from: m.startedAt)) · \(m.title) (\(what))\n"
            let notes = (m.aiNotes ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            out += notes.isEmpty ? "(no notes)\n" : StudyInput.clip(notes, to: maxNotesChars) + "\n"
            let typed = m.typedNotes.compactMap(\.note).filter { !$0.isEmpty }
            if !typed.isEmpty { out += "Typed notes: " + typed.joined(separator: " · ") + "\n" }
        }
        return out
    }

    /// Make (or make again) Your day for `day`.
    @discardableResult
    static func make(day: String, isPro: Bool, endpoint: AIEndpoint?, context: ModelContext,
                     complete: MeetingAI.Complete? = nil, timeZone: TimeZone = .current) async throws -> DayNote {
        guard isPro else { throw Failure.notPro }
        guard let endpoint else { throw Failure.noAI }
        let ask = complete ?? MeetingAI.liveComplete(endpoint)
        var meetings = recordings(day: day, context: context, timeZone: timeZone)
        guard !meetings.isEmpty else { throw Failure.nothing }
        // Each recording's notes first (skipped when they're current)
        for m in meetings where m.aiNotes == nil || m.aiNotesStale {
            _ = try? await NotesStore.make(m, contextTokens: endpoint.contextTokens, complete: ask, context: context)
        }
        meetings = meetings.filter { $0.modelContext != nil && !$0.isDeleted }
        let before = fingerprint(meetings)
        let messages = [ChatMessage(role: "system", content: system),
                        ChatMessage(role: "user", content: userMessage(meetings, day: day, timeZone: timeZone))]
        let raw = try await ask(messages, 1_500, 0.3)
        let markdown = ResponseParser.stripThinking(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !markdown.isEmpty else { throw Failure.empty }
        // The check and the save are one step on the model context
        let now = meetings.filter { $0.modelContext != nil && !$0.isDeleted }
        guard now.count == meetings.count, fingerprint(now) == before else { throw Failure.sourceChanged }
        return try DayNoteStore.save(day: day, markdown: markdown, modelUsed: endpoint.model,
                                     sources: meetings.map(\.id), context: context)
    }

    private static func dayStart(_ day: String, timeZone: TimeZone) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return TodayPlan.gregorian(timeZone).date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }
}

/// Your day's notes: saving, and the purge (docs/REDACTION.md step 5). Text
/// made from transcripts, so any Delete or Strike in one of its recordings
/// removes it whole (it paraphrases them, like a guide); the day keeps a
/// marker. Called where `ChatStore.purge` is.
@MainActor
enum DayNoteStore {
    static func note(day: String, context: ModelContext) -> DayNote? {
        (try? context.fetch(FetchDescriptor<DayNote>(predicate: #Predicate { $0.day == day })))?.first
    }

    static func all(context: ModelContext) -> [DayNote] {
        ((try? context.fetch(FetchDescriptor<DayNote>())) ?? []).sorted { $0.day > $1.day }
    }

    @discardableResult
    static func save(day: String, markdown: String, modelUsed: String?, sources: [UUID], context: ModelContext) throws -> DayNote {
        let ids = sources.map(\.uuidString)
        // Used in a Your day counts as opened: "90 days if unused" keeps the
        // conversation, and `openedAt` syncs, so on the Mac too
        for id in sources {
            if let m = (try? context.fetch(FetchDescriptor<Meeting>(predicate: #Predicate { $0.id == id })))?.first,
               m.isAlwaysOn, m.openedAt == nil {
                m.openedAt = .now
            }
        }
        if let existing = note(day: day, context: context) {
            existing.markdown = markdown
            existing.modelUsed = modelUsed
            existing.sourceMeetingIDs = ids
            existing.createdAt = .now
            existing.removedNote = nil
            try context.save()
            return existing
        }
        let note = DayNote(day: day, markdown: markdown, modelUsed: modelUsed, sourceMeetingIDs: ids)
        context.insert(note)
        try context.save()
        return note
    }

    /// Every Your day made from this recording goes (the marker stays).
    /// Returns how many. Doesn't save: the caller's transaction does.
    @discardableResult
    static func purge(meetingID: UUID, context: ModelContext) -> Int {
        let id = meetingID.uuidString
        var removed = 0
        for note in (try? context.fetch(FetchDescriptor<DayNote>())) ?? [] where note.sourceMeetingIDs.contains(id) {
            note.markdown = ""
            note.modelUsed = nil
            note.sourceMeetingIDs = []
            note.removedNote = "edited"
            removed += 1
        }
        return removed
    }
}
/// Your day by itself (§5.7 "Automatically"), under the automatic-notes
/// rules: Make notes automatically on, Pro, AI set up and consent already
/// given. Made for day D when the plan for D+1 is made, or when quiet hours
/// start on D (a start before noon belongs to the evening before), whichever
/// is first; once per day per run, only when D has no Your day yet. Every
/// request waits while something is recorded. A failure is silent: Make
/// Your day is there.
@MainActor
final class YourDayAuto {
    static let shared = YourDayAuto()
    /// Days tried this run
    private(set) var tried: Set<String> = []
    /// The days due (pure; the Mac's `day_notes::auto::due_days`).
    nonisolated static func dueDays(today: String, lastPlanDay: String?, quietStartedAt: Date?,
                                    timeZone: TimeZone = .current) -> [String] {
        var out: [String] = []
        let cal = TodayPlan.gregorian(timeZone)
        func day(_ d: Date) -> String { TodayPlan.localDay(d, timeZone: timeZone) }
        func previous(_ key: String) -> String? {
            let p = key.split(separator: "-").compactMap { Int($0) }
            guard p.count == 3, let d = cal.date(from: DateComponents(year: p[0], month: p[1], day: p[2])),
                  let y = cal.date(byAdding: .day, value: -1, to: d) else { return nil }
            return day(y)
        }
        if lastPlanDay == today, let y = previous(today) { out.append(y) }
        if let t = quietStartedAt {
            let d = cal.component(.hour, from: t) < 12 ? previous(day(t)) : day(t)
            if let d, !out.contains(d) { out.append(d) }
        }
        return out
    }
    /// Make what's due. `isRecording`: a recording runs or an Always on
    /// conversation is being written (every request waits while it's true).
    @discardableResult
    func run(days: [String], isPro: Bool, endpoint: AIEndpoint?, context: ModelContext,
             complete: MeetingAI.Complete? = nil, poll: Duration = .seconds(5),
             isRecording: @escaping @MainActor @Sendable () -> Bool = { false }) -> Task<Void, Never>? {
        let days = days.filter { !tried.contains($0) }
        guard !days.isEmpty, AutoNotes.isOn, isPro, let endpoint, !endpoint.needsConsent || endpoint.consentGranted else { return nil }
        tried.formUnion(days)
        let ask = complete ?? MeetingAI.liveComplete(endpoint)
        let run: MeetingAI.Complete = { messages, maxTokens, temperature in
            while await isRecording() { try await Task.sleep(for: poll) }
            return try await ask(messages, maxTokens, temperature)
        }
        return Task { @MainActor in
            for day in days where DayNoteStore.note(day: day, context: context) == nil {
                guard !DayNoteMaker.recordings(day: day, context: context).isEmpty else { continue }
                _ = try? await DayNoteMaker.make(day: day, isPro: isPro, endpoint: endpoint, context: context, complete: run)
            }
        }
    }
}
