import AVFoundation
import Foundation
import Observation
import SwiftData
import UIKit

/// The live meeting: owns the mic, the transcription engine, the calendar
/// match and the store writes. The UI only reads its published state.
@MainActor
@Observable
final class RecordingSession {
    enum Phase: Equatable { case idle, starting, recording, paused, stopping }

    private(set) var phase: Phase = .idle
    private(set) var meeting: Meeting?
    /// Words being spoken right now (not yet final)
    private(set) var partial = ""
    /// Something the user should know (permission, model download)
    private(set) var notice: String?
    private(set) var level: Float = 0
    private(set) var startedAt: Date?
    private(set) var engineName = ""
    /// Meeting-end countdown in progress ("stopping in 30 s"), for the banner
    private(set) var endCountdown: (reason: MeetingEndDetector.Reason, deadline: Date)?
    /// Time limit of this recording ("how long?"), keyed to its meeting
    private(set) var timeLimit = TimeLimitSlot()
    /// "5 minutes left" is showing (cleared by +15, No limit, OK or stop)
    private(set) var timeWarningVisible = false
    /// Today (docs/AUTO_RECORDING.md §7.3): who started this recording
    /// (`Meeting.StartedBy`; nil = the owner) and the plan item it records
    private(set) var startedBy: String?
    private(set) var planItem: TodayPlan.Item?
    /// A Today item with Screens "Ask me": the Record screen offers Capture screen
    private(set) var offersScreenCapture = false
    /// Why the last start didn't record (Today marks the item Missed with it)
    enum StartFailure: Error, Equatable { case busy, microphone, failed }
    private(set) var lastStartFailure: StartFailure?

    /// A recording that stopped, and how: the user's own Stop opens it on
    /// its Notes; a stop by itself (time limit, the meeting ended, a
    /// notification's Stop now) leaves the screen alone. Either way its
    /// notes may be made automatically (docs/design/FADELL_V2.md).
    struct Stopped: Equatable {
        var meetingID: UUID
        var byUser: Bool
        var at: Date
    }
    private(set) var lastStopped: Stopped?
    /// The in-app "Stop now" was tapped: the stop that follows is the user's
    private var userStopRequested = false
    /// Called at the very start of `stop()`, while the recording still
    /// counts as running: a line still in the note field is kept on this
    /// recording, at this moment, whatever stopped it
    @ObservationIgnored var beforeStop: (() -> Void)?

    private var context: ModelContext?
    private var capture: AudioCapture?
    private var engine: TranscriptionEngine?
    private var eventsTask: Task<Void, Never>?
    private var meterTask: Task<Void, Never>?
    private var pausedTotal: TimeInterval = 0
    private var pausedAt: Date?
    /// Meeting-end detection (nil when not recording)
    private var detector: MeetingEndDetector?
    private var detectorTask: Task<Void, Never>?
    /// Ticks the time limit every second (recording or paused)
    private var limitTask: Task<Void, Never>?
    private var levels = LevelHistory()
    /// Last kept segment, for the duplicate-filler check
    private var lastKeptText: String?
    /// Set when stopping after a detected end, so the engines' final flush
    /// is filtered as post-meeting audio
    private var endWasDetected = false
    /// Injectable for tests
    var clock: () -> Date = Date.init
    /// Screen capture (docs/SCREEN_CAPTURE_IOS.md): told when a recording
    /// starts, pauses and stops, so a broadcast attaches to it and ends with it
    @ObservationIgnored weak var screenCapture: ScreenCaptureCenter?
    /// Always on (docs/AUTO_RECORDING.md §7.5): a start takes its running
    /// microphone (same engine, so iOS allows it in the background) and
    /// gives it back at stop
    @ObservationIgnored weak var alwaysOn: AlwaysOnController?
    /// The capture is Always on's, borrowed for this recording
    private var borrowedCapture = false
    /// After a stop, with the stopped meeting (Today marks its item Recorded)
    @ObservationIgnored var afterStop: ((Meeting) -> Void)?

    var isActive: Bool { phase == .recording || phase == .paused || phase == .starting }

    func attach(_ context: ModelContext) { self.context = context }

    /// Elapsed recording time, excluding pauses.
    /// A line on the Record screen ("Tell people you're recording." after a Today tap)
    func showNotice(_ text: String) { notice = text }

    func elapsed(at now: Date = .now) -> TimeInterval {
        guard let startedAt else { return 0 }
        let pausedNow = pausedAt.map { now.timeIntervalSince($0) } ?? 0
        return max(0, now.timeIntervalSince(startedAt) - pausedTotal - pausedNow)
    }

    // MARK: - Start / stop

    /// `limit` / `kind` nil: the remembered choices (starts that skip the
    /// Record sheet). The sheet passes its choices and an optional notebook.
    /// `captureScreen`: the screen will be captured too, so Bluetooth
    /// headphones keep high-quality playback (no hands-free mic).
    /// `startedBy` / `planItem`: a Today start (docs/AUTO_RECORDING.md §7.3):
    /// no limit, automatic stop forced on with the hard stop at the event's
    /// end + 30 min, the item's event for the calendar match, its type and
    /// notebook. Returns whether it is recording.
    @discardableResult
    func start(limit: RecordingLimit? = nil, kind: RecordingKind? = nil, notebook: String? = nil, captureScreen: Bool = false,
               startedBy: String? = nil, planItem: TodayPlan.Item? = nil) async -> Bool {
        guard phase == .idle, let context else {
            lastStartFailure = .busy
            return false
        }
        lastStartFailure = nil
        #if DEBUG
        // Film footage (-NFFilm) and UI tests (-NFDemoRecord): a demo recording; the Simulator has no speech recognition
        if FilmDemo.demoRecord {
            FilmDemo.startRecording(session: self, limit: limit ?? RecordingLimitStore.remembered(),
                                    kind: kind ?? RecordingKindStore.remembered(),
                                    notebook: Notebook.normalize(notebook), context: context)
            return isActive
        }
        #endif
        phase = .starting
        notice = nil
        let today = planItem != nil
        let limit: RecordingLimit = today ? .noLimit : (limit ?? RecordingLimitStore.remembered())
        let kind = (planItem?.recordingKind).flatMap(RecordingKind.init(rawValue:)) ?? kind ?? RecordingKindStore.remembered()
        let notebook = Notebook.normalize(planItem?.notebook ?? notebook)

        guard await AudioCapture.requestPermission() else {
            notice = "Microphone access is off. Turn it on in Settings → noFriction."
            lastStartFailure = .microphone
            phase = .idle
            return false
        }

        // Calendar: name the meeting and prime recognition with names. A
        // Today recording takes its item's event.
        let now = Date()
        let calendar = CalendarService.shared
        let event = calendar.isAuthorized ? (Self.event(of: planItem, calendar: calendar) ?? calendar.currentEvent(at: now)) : nil
        let title = event?.title ?? notebook.map { Self.notebookTitle($0, at: now) } ?? Self.defaultTitle(for: now, kind: kind)
        let meeting = Meeting(title: title, startedAt: now)
        meeting.courseName = notebook
        meeting.plannedMinutes = limit.minutes
        meeting.kind = kind
        meeting.startedBy = startedBy
        meeting.planItemID = planItem?.id
        context.insert(meeting)
        if let event { MeetingLinker.link(meeting, to: event, in: context) }

        let audioName = "\(meeting.id.uuidString).m4a"
        meeting.audioFileName = audioName
        try? context.save()

        // Always on listening: its conversation ends and this recording takes
        // the same running engine (§7.5)
        let shared = await alwaysOn?.yieldForRecording()
        let capture = shared ?? AudioCapture()
        capture.keepsPlaybackQuality = captureScreen || (screenCapture?.isCapturing ?? false)
        let engine = TranscriptionEngines.best()
        do {
            if shared == nil { try capture.configureSession() }
            let events = try await engine.start(format: capture.inputFormat, vocabulary: Self.vocabulary(for: event))
            let feed: @Sendable (AVAudioPCMBuffer) -> Void = { [weak engine] buffer in engine?.append(buffer) }
            if shared != nil {
                try capture.record(to: Storage.audio.appending(path: audioName), onBuffer: feed)
            } else {
                capture.onBuffer = feed
                try capture.start(recordingTo: Storage.audio.appending(path: audioName))
            }
            self.consume(events)
        } catch {
            notice = error.localizedDescription
            if let shared {
                try? shared.record(to: nil, onBuffer: nil)
                alwaysOn?.resumeAfterRecording(shared)
            } else {
                capture.stop()
            }
            // Keep the meeting only if something was captured
            context.delete(meeting)
            try? context.save()
            lastStartFailure = .failed
            phase = .idle
            return false
        }

        self.borrowedCapture = shared != nil
        self.startedBy = startedBy
        self.planItem = planItem
        self.offersScreenCapture = planItem?.screens == .ask
        self.capture = capture
        self.engine = engine
        self.meeting = meeting
        self.engineName = engine.name
        self.startedAt = now
        self.pausedTotal = 0
        self.pausedAt = nil
        UIApplication.shared.isIdleTimerDisabled = true
        phase = .recording
        startMeter()
        startEndDetection(scheduledEnd: event?.end ?? planItem?.endAt, forced: today,
                          hardStopAt: planItem.map { $0.endAt.addingTimeInterval(TodayPlan.hardStopAfter) })
        startTimeLimit(meeting: meeting, limit: limit, startedAt: now)
        screenCapture?.recordingStarted(meeting)
        RecordingActivityCenter.shared.recordingStarted(kind: kind, at: now, offersScreen: offersScreenCapture)
        return true
    }

    /// The Today item's event, by its id on this device.
    private static func event(of item: TodayPlan.Item?, calendar: CalendarService) -> CalendarEventInfo? {
        guard let item, let id = item.eventID else { return nil }
        return calendar.events(from: item.startAt.addingTimeInterval(-60), to: item.endAt.addingTimeInterval(60)).first { $0.id == id }
    }

    /// The Ask me prompt was answered (Capture screen or dismissed).
    func dismissScreenCaptureOffer() { offersScreenCapture = false }

    /// `byUser`: the Stop button (or the in-app "Stop now"), as opposed to a
    /// stop the app made by itself. Same path either way.
    func stop(byUser: Bool = false) async {
        guard phase == .recording || phase == .paused else { return }
        let byUser = byUser || userStopRequested
        userStopRequested = false
        beforeStop?()
        phase = .stopping
        meterTask?.cancel()
        detectorTask?.cancel()
        detectorTask = nil
        endWasDetected = detector?.endDetected ?? false
        detector = nil
        endCountdown = nil
        MeetingEndNotifier.shared.clear()
        // The time limit ends with the recording, whatever stopped it
        limitTask?.cancel()
        limitTask = nil
        timeLimit.clear()
        timeWarningVisible = false
        TimeLimitNotifier.cancel()
        let borrowed = borrowedCapture ? capture : nil
        if let borrowed {
            // Always on's engine keeps running: only this recording's file and transcriber let go
            try? borrowed.record(to: nil, onBuffer: nil)
        } else {
            capture?.stop()
        }
        await engine?.stop()
        await eventsTask?.value
        // End a screen capture attached to this recording and import its screens
        if let meeting { await screenCapture?.recordingWillStop(meeting) }

        if let meeting {
            meeting.endedAt = .now
            // A recording that started before the calendar event was found
            // (e.g. access granted mid-meeting) gets matched now
            if meeting.calendarEventID == nil, CalendarService.shared.isAuthorized, let context {
                let events = CalendarService.shared.events(from: meeting.startedAt.addingTimeInterval(-3600), to: .now.addingTimeInterval(3600))
                if let event = CalendarMatching.bestEvent(start: meeting.startedAt, end: .now, in: events) {
                    MeetingLinker.link(meeting, to: event, in: context)
                }
            }
            try? context?.save()
        }

        UIApplication.shared.isIdleTimerDisabled = false
        RecordingActivityCenter.shared.recordingEnded()
        if let meeting { afterStop?(meeting) }
        capture = nil
        borrowedCapture = false
        startedBy = nil
        planItem = nil
        offersScreenCapture = false
        engine = nil
        eventsTask = nil
        partial = ""
        level = 0
        levels = LevelHistory()
        lastKeptText = nil
        endWasDetected = false
        let stopped = meeting.map { Stopped(meetingID: $0.id, byUser: byUser, at: .now) }
        meeting = nil
        startedAt = nil
        phase = .idle
        lastStopped = stopped
        // Always on carries on with the same engine (or starts, if it was turned on meanwhile)
        if let borrowed { alwaysOn?.resumeAfterRecording(borrowed) } else { alwaysOn?.recordingEnded() }
    }

    func togglePause() {
        switch phase {
        case .recording:
            capture?.setPaused(true)
            pausedAt = .now
            partial = ""
            phase = .paused
            screenCapture?.recordingPaused(true)
            RecordingActivityCenter.shared.recordingPaused(true)
            // Paused on purpose: no countdown while nothing is being recorded
            apply(detector?.cancelCountdown())
        case .paused:
            capture?.setPaused(false)
            if let pausedAt { pausedTotal += Date().timeIntervalSince(pausedAt) }
            pausedAt = nil
            phase = .recording
            screenCapture?.recordingPaused(false)
            RecordingActivityCenter.shared.recordingPaused(false)
            apply(detector?.resetIdle())
        default:
            break
        }
    }

    // MARK: - Snapshots

    /// File a photo (slide, whiteboard, screen) into the live meeting.
    /// Saved smaller unless Settings → Storage → New photos says Original:
    /// a camera photo at full size is several megabytes.
    func addSnapshot(_ image: UIImage) {
        guard let meeting, let context else { return }
        guard var data = image.jpegData(compressionQuality: 0.85) else { return }
        if SpaceSettings.newPhotosSmaller(), let smaller = PictureShrinker.shrunk(data), smaller.count < data.count {
            data = smaller
        }
        let name = "\(UUID().uuidString).jpg"
        do {
            try data.write(to: Storage.snapshots.appending(path: name), options: .atomic)
            let snapshot = Snapshot(fileName: name)
            context.insert(snapshot)
            snapshot.meeting = meeting
            try context.save()
        } catch {
            notice = "Couldn't save the photo — \(error.localizedDescription)"
        }
    }

    // MARK: - Internals

    private func consume(_ events: AsyncStream<TranscriptEvent>) {
        eventsTask = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                switch event {
                case .partial(let text):
                    if self.phase != .paused { self.partial = text }
                case .final(let text, let start, let duration, let audioOffset, let words):
                    self.appendFinal(text: text, start: start, duration: duration, audioOffset: audioOffset, words: words)
                case .status(let message):
                    self.notice = message
                }
            }
        }
    }

    private func appendFinal(text rawText: String, start: Date, duration: TimeInterval, audioOffset: TimeInterval?, words rawWords: [WordTiming]) {
        guard let meeting, let context else { return }
        // Hallucination / repetition filter (both engines arrive here).
        // Near silence: the meter stayed under the speech threshold while
        // this was "heard", or the meeting was already judged over.
        let threshold = detector?.config.speechLevel ?? MeetingEndDetector.Config().speechLevel
        let peak = levels.peak(from: start.addingTimeInterval(-1), to: start.addingTimeInterval(max(duration, 0) + 1))
        let nearSilence = endWasDetected || (detector?.endDetected ?? false) || (peak.map { $0 < threshold } ?? false)
        let text: String, words: [WordTiming]
        switch TranscriptFilter.clean(rawText, words: rawWords, nearSilence: nearSilence, previous: lastKeptText) {
        case .drop:
            return
        case .keep(let cleaned, let cleanedWords, let substantive):
            text = cleaned
            words = cleanedWords
            if substantive { apply(detector?.noteSpeech()) }
        }
        lastKeptText = text
        let segment = Segment(text: text, start: start, duration: duration, audioOffset: audioOffset, wordTimings: words)
        context.insert(segment)
        segment.meeting = meeting
        // Save as we go: a crash or kill mid-meeting loses at most a line
        try? context.save()
    }

    private func startMeter() {
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(80))
                guard let self else { return }
                let target = self.phase == .recording ? (self.capture?.level ?? 0) : 0
                self.level = self.level * 0.6 + target * 0.4
                if self.phase == .recording {
                    let now = self.clock()
                    self.levels.append(target, at: now)
                    self.detector?.noteLevel(target)
                }
            }
        }
    }

    // MARK: - Meeting-end detection

    private func startEndDetection(scheduledEnd: Date?, forced: Bool = false, hardStopAt: Date? = nil) {
        detector = MeetingEndDetector(config: .load(), scheduledEnd: scheduledEnd, forced: forced, hardStopAt: hardStopAt,
                                      clock: { [weak self] in self?.clock() ?? .now })
        endCountdown = nil
        MeetingEndNotifier.shared.session = self
        if MeetingEndDetector.Config.load().enabled || forced {
            Task { await MeetingEndNotifier.shared.requestAuthorizationIfNeeded() }
        }
        detectorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                guard self.phase == .recording, self.detector != nil else { continue }
                self.detector?.config = .load()
                // Picks up a calendar match made after the recording started
                if let end = self.meeting?.scheduledEnd { self.detector?.scheduledEnd = end }
                self.apply(self.detector?.tick())
            }
        }
    }

    /// Banner / notification: "Keep recording" — cancel and snooze 10 min.
    func keepRecording() {
        apply(detector?.keepRecording())
    }

    /// Banner / notification: "Stop now". `byUser`: tapped on the banner in
    /// the app (the notification's action stops without opening anything).
    func stopNow(byUser: Bool = false) {
        guard detector != nil else { return }
        userStopRequested = byUser
        apply(detector?.stopNow())
    }

    private func apply(_ action: MeetingEndDetector.Action?) {
        switch action ?? .none {
        case .beginCountdown(let reason, let deadline):
            endCountdown = (reason, deadline)
            if MeetingEndNotifier.shared.isInBackground { MeetingEndNotifier.shared.post(deadline: deadline) }
        case .cancelCountdown:
            endCountdown = nil
            MeetingEndNotifier.shared.clear()
        case .stop:
            endCountdown = nil
            MeetingEndNotifier.shared.clear()
            Task {
                await self.stop()
                self.notice = "Recording stopped — it seemed to have ended. Everything said was saved."
            }
        case .none:
            break
        }
    }

    /// The app left the screen mid-countdown: carry the prompt to a notification.
    func sceneDidChange(active: Bool) {
        guard let endCountdown else { return }
        if active {
            MeetingEndNotifier.shared.clear()
        } else {
            MeetingEndNotifier.shared.post(deadline: endCountdown.deadline)
        }
    }

    // MARK: - Time limit ("how long?")

    /// When the recording stops by itself; nil without a limit.
    var timeDeadline: Date? { timeLimit.plan?.deadline }

    /// Seconds left; nil without a limit.
    func timeRemaining(at now: Date = .now) -> TimeInterval? { timeLimit.plan?.remaining(at: now) }

    private func startTimeLimit(meeting: Meeting, limit: RecordingLimit, startedAt: Date) {
        limitTask?.cancel()
        limitTask = nil
        timeLimit.arm(meetingID: meeting.id, plan: TimeLimitPlan(startedAt: startedAt, limit: limit))
        timeWarningVisible = false
        guard limit.minutes != nil else { return }
        let id = meeting.id
        // The warning notification: ask in context (first timed recording), never at launch
        Task { [weak self] in
            await TimeLimitNotifier.requestAuthorizationIfNeeded()
            await self?.scheduleTimeWarning(for: id)
        }
        limitTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                self.tickTimeLimit(meetingID: id)
            }
        }
    }

    /// One tick of the timer armed for `meetingID`. Wall-clock: it runs
    /// while paused too. At the deadline it stops through `stop()`, the
    /// same path as the Stop button, and only that meeting's recording.
    func tickTimeLimit(meetingID: UUID) {
        guard phase == .recording || phase == .paused, meeting?.id == meetingID else { return }
        switch timeLimit.tick(meetingID: meetingID, now: clock()) {
        case .none:
            break
        case .warn:
            timeWarningVisible = true
        case .stop:
            let planned = timeLimit.plan?.plannedMinutes
            timeWarningVisible = false
            Task {
                guard self.meeting?.id == meetingID else { return }
                await self.stop()
                self.notice = planned.map { "Recording stopped at its \($0)-minute limit. Everything said was saved." }
                    ?? "Recording stopped at its time limit. Everything said was saved."
            }
        }
    }

    /// "+15 min" (screen or notification)
    func extendTimeLimit() {
        guard let meeting, timeLimit.extend(meetingID: meeting.id, now: clock()) else { return }
        meeting.plannedMinutes = timeLimit.plan?.plannedMinutes
        try? context?.save()
        timeWarningVisible = timeLimit.plan?.warned ?? false
        let id = meeting.id
        Task { await scheduleTimeWarning(for: id) }
    }

    /// "No limit" (screen or notification)
    func removeTimeLimit() {
        guard let meeting, timeLimit.removeLimit(meetingID: meeting.id) else { return }
        meeting.plannedMinutes = nil
        try? context?.save()
        timeWarningVisible = false
        TimeLimitNotifier.cancel()
    }

    func dismissTimeWarning() { timeWarningVisible = false }

    private func scheduleTimeWarning(for meetingID: UUID) async {
        guard timeLimit.meetingID == meetingID, let plan = timeLimit.plan, !plan.warned, let meeting else {
            TimeLimitNotifier.cancel()
            return
        }
        await TimeLimitNotifier.schedule(for: plan, title: meeting.title)
    }

    #if DEBUG
    /// Screenshots / layout checks: show `meeting` as if it were being
    /// recorded right now. No mic, no engine; Stop just ends the demo.
    /// `limit`: a time limit counted from `startedAt` (film footage).
    func showDemo(meeting: Meeting, startedAt: Date, partial: String, level: Float = 0.4, limit: RecordingLimit? = nil) {
        guard phase == .idle else { return }
        self.meeting = meeting
        self.startedAt = startedAt
        self.partial = partial
        self.level = level
        self.pausedTotal = 0
        self.pausedAt = nil
        self.engineName = "Demo"
        if let limit {
            timeLimit.arm(meetingID: meeting.id, plan: TimeLimitPlan(startedAt: startedAt, limit: limit))
            timeWarningVisible = false
        }
        phase = .recording
    }

    /// Film footage: simulated speech (FilmDemo.startFeed) — the live text and the meter.
    func setDemoFeed(partial: String, level: Float) {
        guard isActive else { return }
        self.partial = phase == .paused ? "" : partial
        self.level = phase == .paused ? 0 : level
    }
    #endif

    /// "Meeting — Oct 7" ("Class — Oct 7", "Personal — Oct 7"): the type
    /// and the date, when no calendar event or notebook names the recording
    /// (same as the Mac). A calendar match found later still renames it
    /// (`isDefaultTitle`).
    static func defaultTitle(for date: Date, kind: RecordingKind = .meeting) -> String {
        "\(kind.label) — " + shortDate(date)
    }

    /// A title the app made up, so a calendar match may replace it (same
    /// rule as the Mac's `is_untitled_title`): "<type or notebook> — Oct 7",
    /// or "Meeting · …" from builds before types.
    static func isDefaultTitle(_ title: String) -> Bool {
        if title.hasPrefix("Meeting · ") { return true }
        guard let split = title.range(of: " — ", options: .backwards) else { return false }
        let head = title[..<split.lowerBound].trimmingCharacters(in: .whitespaces)
        var tail = title[split.upperBound...]
        // "Dec 3, 9:14 AM" (an Always on conversation), as the Mac's `is_untitled_title`
        if let comma = tail.range(of: ", "), isClock(tail[comma.upperBound...]) { tail = tail[..<comma.lowerBound] }
        let date = tail.split(separator: " ", omittingEmptySubsequences: false)
        guard !head.isEmpty, date.count == 2, months.contains(String(date[0])),
              (1...2).contains(date[1].count), let day = Int(date[1]), (1...31).contains(day) else { return false }
        return true
    }

    /// "9:14 AM"
    private static func isClock(_ s: Substring) -> Bool {
        let parts = s.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[1] == "AM" || parts[1] == "PM" else { return false }
        let hm = parts[0].split(separator: ":", omittingEmptySubsequences: false)
        guard hm.count == 2, (1...2).contains(hm[0].count), let h = Int(hm[0]), (1...12).contains(h),
              hm[1].count == 2, let m = Int(hm[1]), m < 60 else { return false }
        return true
    }

    /// "BIO 101 — Oct 7": a recording in a notebook with no calendar event
    static func notebookTitle(_ notebook: String, at date: Date) -> String {
        notebook + " — " + shortDate(date)
    }

    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    /// "Oct 7", in English whatever the device language, like the Mac
    private static func shortDate(_ date: Date) -> String {
        let c = Calendar(identifier: .gregorian).dateComponents(in: .current, from: date)
        return "\(months[max(1, min(12, c.month ?? 1)) - 1]) \(c.day ?? 1)"
    }

    /// Names and companies from the invite help the recognizer spell them.
    static func vocabulary(for event: CalendarEventInfo?) -> [String] {
        guard let event else { return [] }
        var words: [String] = []
        for p in event.participants where !p.isSelf {
            if let name = p.name { words.append(name) }
            if let company = PersonNames.company(fromEmail: p.email) { words.append(company) }
        }
        return Array(Set(words)).sorted()
    }
}

/// Attaches calendar details and attendees to a meeting.
enum MeetingLinker {
    @MainActor
    static func link(_ meeting: Meeting, to event: CalendarEventInfo, in context: ModelContext) {
        meeting.calendarEventID = event.id
        meeting.scheduledStart = event.start
        meeting.scheduledEnd = event.end
        meeting.location = event.location.flatMap { $0.hasPrefix("http") ? nil : $0 }
        meeting.meetingURL = event.meetingURL
        meeting.inviteNotes = event.notes
        if RecordingSession.isDefaultTitle(meeting.title) { meeting.title = event.title }

        for p in event.participants {
            let person = findOrCreatePerson(email: p.email, in: context)
            if let name = p.name { person.name = name }        // invite name beats a guess
            if person.company == nil { person.company = PersonNames.company(fromEmail: p.email) }
            person.isSelf = person.isSelf || p.isSelf

            let role = p.isOrganizer ? "organizer" : "attendee"
            if let existing = meeting.attendances.first(where: { $0.person?.email == person.email }) {
                existing.role = role
            } else {
                let attendance = Attendance(role: role)
                context.insert(attendance)
                attendance.meeting = meeting
                attendance.person = person
            }
        }
    }

    @MainActor
    static func findOrCreatePerson(email: String, in context: ModelContext) -> Person {
        let key = email.lowercased()
        let descriptor = FetchDescriptor<Person>(predicate: #Predicate { $0.email == key })
        if let existing = try? context.fetch(descriptor).first { return existing }
        let person = Person(email: key)
        context.insert(person)
        return person
    }

    /// Link every unlinked meeting (e.g. right after calendar access is
    /// granted). Returns how many were linked.
    @MainActor
    static func backfill(in context: ModelContext) -> Int {
        let calendar = CalendarService.shared
        guard calendar.isAuthorized else { return 0 }
        let meetings = (try? context.fetch(FetchDescriptor<Meeting>(predicate: #Predicate { $0.calendarEventID == nil }))) ?? []
        guard let lo = meetings.map(\.startedAt).min(), let hi = meetings.map({ $0.endedAt ?? $0.startedAt }).max() else { return 0 }
        let events = calendar.events(from: lo.addingTimeInterval(-86_400), to: hi.addingTimeInterval(86_400))
        var linked = 0
        for m in meetings {
            let end = m.endedAt ?? m.startedAt.addingTimeInterval(1800)
            if let event = CalendarMatching.bestEvent(start: m.startedAt, end: end, in: events) {
                link(m, to: event, in: context)
                linked += 1
            }
        }
        try? context.save()
        return linked
    }
}
