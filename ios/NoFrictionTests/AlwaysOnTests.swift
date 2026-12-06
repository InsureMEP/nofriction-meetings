import AVFoundation
import SwiftData
import XCTest
@testable import noFriction

/// The microphone, scripted: parts open and close when the test says.
final class FakeAlwaysOnCapture: AlwaysOnCapturing {
    let inputFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    var level: Float = 0.4
    /// Seconds heard since the microphone started
    var heard: Double = 0
    var restartError: Error?
    private(set) var stopped = false
    private var writer: PartWriter?

    func startListening(parts: PartWriter) throws {
        writer = parts
        parts.open(at: 0)
    }
    func resumeParts(_ w: PartWriter) {
        w.open(at: heard)
        writer = w
    }
    func rotatePart() { writer?.rotate(at: heard) }
    func stopParts() {
        writer?.close()
        writer = nil
    }
    func swapHandler(_ new: (@Sendable (AVAudioPCMBuffer) -> Void)?) -> Double { heard }
    func restartEngine() throws { if let restartError { throw restartError } }
    func stop() {
        stopped = true
        stopParts()
    }
}

/// A transcriber that counts its sessions; the test delivers its lines.
final class FakeAlwaysOnEngine: TranscriptionEngine, @unchecked Sendable {
    let name = "Fake"
    nonisolated(unsafe) static var sessions = 0
    func start(format: AVAudioFormat, vocabulary: [String]) async throws -> AsyncStream<TranscriptEvent> {
        Self.sessions += 1
        return AsyncStream { _ in }
    }
    func append(_ buffer: AVAudioPCMBuffer) {}
    func stop() async {}
}

/// docs/AUTO_RECORDING.md §13.0: AlwaysOnController with a scripted engine
/// and audio: 5-minute parts, conversation audio = its whole parts joined,
/// unspoken parts deleted, line offsets in joined-file seconds, interruptions.
@MainActor
final class AlwaysOnControllerTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!
    private var dir: URL!
    private var defaults: UserDefaults!
    private var capture: FakeAlwaysOnCapture!
    private var now = ISO8601DateFormatter().date(from: "2026-12-03T17:00:00Z")!
    private var t0: Date!
    private var notified: [String] = []
    private var battery: (level: Float, charging: Bool)? = (0.9, false)
    private let la = TimeZone(identifier: "America/Los_Angeles")!

    override func setUp() async throws {
        container = try ModelContainer(for: Schema(Storage.modelTypes), configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
        dir = FileManager.default.temporaryDirectory.appending(path: "always-on-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: "AlwaysOnTests-\(UUID().uuidString)")
        capture = FakeAlwaysOnCapture()
        t0 = now
        FakeAlwaysOnEngine.sessions = 0
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    final class JoinLog: @unchecked Sendable {
        let lock = NSLock()
        var entries: [(parts: [String], to: String)] = []
    }

    private func make() -> AlwaysOnController {
        let log = JoinLog()
        let env = AlwaysOnController.Env(
            makeCapture: { [unowned self] in self.capture },
            makeEngine: { FakeAlwaysOnEngine() },
            join: { parts, to in
                log.lock.withLock { log.entries.append((parts.map(\.lastPathComponent), to.lastPathComponent)) }
                try Data("joined".utf8).write(to: to)
            },
            now: { [unowned self] in self.now },
            timeZone: { [unowned self] in self.la },
            battery: { [unowned self] in self.battery },
            freeBytes: { 50_000_000_000 },
            requestMicrophone: { true },
            notify: { [unowned self] _, title, _, _ in self.notified.append(title) },
            audioDirectory: dir,
            defaults: defaults,
            tickInterval: .seconds(3600))
        let c = AlwaysOnController(context: context, env: env)
        joinedLog = { log.lock.withLock { log.entries } }
        return c
    }
    private var joinedLog: () -> [(parts: [String], to: String)] = { [] }

    private func waitForTranscriber(_ sessions: Int) async throws {
        for _ in 0..<200 where FakeAlwaysOnEngine.sessions < sessions { await Task.yield() }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertGreaterThanOrEqual(FakeAlwaysOnEngine.sessions, sessions)
    }

    /// A kept line `at` seconds into the current transcriber's audio
    private func say(_ c: AlwaysOnController, _ text: String, at offset: Double, base: Double, length: Double = 4) {
        c.hear(.final(text: text, start: t0.addingTimeInterval(base + offset), duration: length, audioOffset: offset, words: []))
    }

    private func exists(_ rel: String) -> Bool { FileManager.default.fileExists(atPath: dir.appending(path: rel).path(percentEncoded: false)) }

    func testNeedsTheNotice() async {
        let c = make()
        do {
            try await c.turnOn()
            XCTFail("needs the notice")
        } catch {
            XCTAssertEqual(error as? AlwaysOnController.AlwaysOnError, .noticeRequired)
        }
        XCTAssertEqual(c.status, .off)
    }

    func testAConversationIsItsWholePartsJoinedWithOffsetsInJoinedSeconds() async throws {
        let c = make()
        try await c.turnOn(noticeAccepted: true)
        try await waitForTranscriber(1)
        XCTAssertEqual(c.status, .listening)
        XCTAssertEqual(c.partFilesOnDisk.count, 1)

        // Nobody speaks for the first part: no recording, and the part goes
        capture.heard = 300
        now = t0.addingTimeInterval(300)
        capture.rotatePart()
        now = t0.addingTimeInterval(361)
        c.tick()
        XCTAssertEqual(c.partFilesOnDisk.map { ($0 as NSString).lastPathComponent }, ["p1.m4a"], "an unspoken part is deleted")
        XCTAssertEqual(try context.fetch(FetchDescriptor<Meeting>()).count, 0, "no row while nobody speaks")

        // First line 20 s into p1 (it starts at 300)
        say(c, "We agreed to ship the new pricing page next Tuesday.", at: 320, base: 0)
        let meeting = try XCTUnwrap(try context.fetch(FetchDescriptor<Meeting>()).first)
        XCTAssertEqual(meeting.startedBy, Meeting.StartedBy.alwaysOn)
        XCTAssertEqual(meeting.courseName, "Always on")
        XCTAssertEqual(meeting.kind, .personal)
        XCTAssertTrue(meeting.title.hasPrefix("Always on — Dec 3, "))
        XCTAssertEqual(meeting.audioParts.map(\.offset), [0])
        XCTAssertEqual(meeting.orderedSegments.first?.audioOffset ?? -1, 20, accuracy: 0.001)

        // The next part, and a line in it: the conversation's audio grows by whole parts
        capture.heard = 600
        now = t0.addingTimeInterval(600)
        capture.rotatePart()
        say(c, "Dana will send the contract to legal before Friday.", at: 630, base: 0)
        XCTAssertEqual(meeting.audioParts.map(\.offset), [0, 300])
        XCTAssertEqual(meeting.orderedSegments.last?.audioOffset ?? -1, 330, accuracy: 0.001, "joined-file seconds")
        XCTAssertNil(meeting.audioFileName, "in parts while open")

        // A part nobody spoke in after it, then 10 minutes of silence: it finishes
        capture.heard = 900
        now = t0.addingTimeInterval(900)
        capture.rotatePart()
        now = t0.addingTimeInterval(630 + 4 + 600)
        c.tick()
        await c.settle()
        XCTAssertEqual(joinedLog().count, 1)
        XCTAssertEqual(joinedLog().first?.parts, ["p1.m4a", "p2.m4a"], "its whole parts, in order")
        XCTAssertEqual(meeting.audioFileName, "\(meeting.id.uuidString).m4a")
        XCTAssertTrue(meeting.audioParts.isEmpty)
        XCTAssertEqual(meeting.endedAt, t0.addingTimeInterval(634 + 5))
        XCTAssertNil(c.conversationID)
        // Its parts are gone once joined; only the part being written is left
        now = now.addingTimeInterval(120)
        c.tick()
        XCTAssertEqual(c.partFilesOnDisk.map { ($0 as NSString).lastPathComponent }, ["p3.m4a"])

        // A new transcriber session per conversation; the next conversation's
        // offsets are in its own joined file
        try await waitForTranscriber(2)
        let base = capture.heard
        capture.heard = 1500
        capture.rotatePart()
        say(c, "Let's book the offsite for the second week of January.", at: 1530 - base, base: base)
        let second = try XCTUnwrap(try context.fetch(FetchDescriptor<Meeting>()).first { $0.id != meeting.id })
        XCTAssertEqual(second.orderedSegments.first?.audioOffset ?? -1, 30, accuracy: 0.001)
        XCTAssertEqual(second.audioParts.first?.file.hasSuffix("p4.m4a"), true)
    }

    func testAFilteredLineNeverOpensAConversation() async throws {
        let c = make()
        try await c.turnOn(noticeAccepted: true)
        try await waitForTranscriber(1)
        // What the recognizer invents on room noise: dropped by the transcript filter
        c.hear(.final(text: "Bye-bye. Bye-bye. Bye-bye. Bye-by", start: t0.addingTimeInterval(5), duration: 1, audioOffset: 5, words: []))
        c.hear(.final(text: "um um um um", start: t0.addingTimeInterval(9), duration: 1, audioOffset: 9, words: []))
        XCTAssertNil(c.conversationID)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Meeting>()).count, 0)
    }

    func testDeletingTheOpenConversationLetsTheNextLineOpenANewOne() async throws {
        let c = make()
        try await c.turnOn(noticeAccepted: true)
        try await waitForTranscriber(1)
        say(c, "The vendor call moved to Wednesday at ten.", at: 10, base: 0)
        let deleted = try XCTUnwrap(try context.fetch(FetchDescriptor<Meeting>()).first)
        let deletedID = deleted.id
        XCTAssertEqual(c.conversationID, deletedID)
        let deletedParts = deleted.audioParts.map(\.file)
        XCTAssertEqual(deletedParts.map { ($0 as NSString).lastPathComponent }, ["p0.m4a"], "the part being written")
        // Another recording's Delete changes nothing
        c.forget(UUID())
        XCTAssertEqual(c.conversationID, deletedID)
        capture.heard = 20
        now = t0.addingTimeInterval(20)
        XCTAssertTrue(RecordingDeletion.alwaysOn === c, "the listening controller is told")
        RecordingDeletion.delete(deleted, context: context, redactions: nil, screenCapture: nil)
        XCTAssertNil(c.conversationID)
        XCTAssertEqual(c.status, .listening, "still listening")
        // Its part was closed and handed to the Delete (which removes it from
        // Storage.audio); the engine writes a new part
        XCTAssertFalse(c.partFilesOnDisk.contains { deletedParts.contains($0) })
        XCTAssertEqual(c.partFilesOnDisk.map { ($0 as NSString).lastPathComponent }, ["p1.m4a"], "a new part is being written")
        // A line said before the Delete that arrives after it goes with it
        say(c, "And the budget is final.", at: 15, base: 0)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Meeting>()).count, 0)
        XCTAssertNil(c.conversationID)
        // The next kept line opens a new conversation, in the new part
        say(c, "Let's pick the venue for the offsite.", at: 30, base: 0)
        let next = try XCTUnwrap(try context.fetch(FetchDescriptor<Meeting>()).first)
        XCTAssertNotEqual(next.id, deletedID)
        XCTAssertEqual(c.conversationID, next.id)
        XCTAssertEqual(next.orderedSegments.count, 1)
        XCTAssertEqual(next.audioParts.map { ($0.file as NSString).lastPathComponent }, ["p1.m4a"])
        XCTAssertEqual(next.orderedSegments.first?.audioOffset ?? -1, 10, accuracy: 0.001, "seconds into its own audio")
        // A typed note goes into it, and only it is finished
        XCTAssertNotNil(c.addNote("Ask Sam about catering"))
        now = t0.addingTimeInterval(34 + 600)
        c.tick()
        await c.settle()
        XCTAssertEqual(joinedLog().map(\.to), ["\(next.id.uuidString).m4a"], "the deleted one is never finished")
        XCTAssertNil(c.conversationID)
    }

    func testDeletingRightAfterAPartRotatesDropsThatPartToo() async throws {
        let c = make()
        try await c.turnOn(noticeAccepted: true)
        try await waitForTranscriber(1)
        say(c, "The vendor call moved to Wednesday at ten.", at: 10, base: 0)
        let deleted = try XCTUnwrap(try context.fetch(FetchDescriptor<Meeting>()).first)
        let deletedID = deleted.id
        XCTAssertEqual(deleted.audioParts.map { ($0.file as NSString).lastPathComponent }, ["p0.m4a"])
        // The 5-minute rotation: p1 is being written, outside its range
        capture.heard = 300
        capture.rotatePart()
        let rotated = try XCTUnwrap(c.partFilesOnDisk.last)
        XCTAssertEqual((rotated as NSString).lastPathComponent, "p1.m4a")
        capture.heard = 312
        now = t0.addingTimeInterval(312)
        RecordingDeletion.delete(deleted, context: context, redactions: nil, screenCapture: nil)
        XCTAssertNil(c.conversationID)
        // p1 holds the deleted conversation's tail: it goes too
        XCTAssertFalse(exists(rotated), "the part written since the rotation is removed")
        XCTAssertEqual(c.partFilesOnDisk.map { ($0 as NSString).lastPathComponent }, ["p2.m4a"], "a new part is being written")
        // A line said before the Delete goes with it
        say(c, "And the budget is final.", at: 305, base: 0)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Meeting>()).count, 0)
        // The next kept line opens a new conversation, in the new part only
        say(c, "Let's pick the venue for the offsite.", at: 330, base: 0)
        let next = try XCTUnwrap(try context.fetch(FetchDescriptor<Meeting>()).first)
        XCTAssertNotEqual(next.id, deletedID)
        XCTAssertEqual(next.audioParts.map { ($0.file as NSString).lastPathComponent }, ["p2.m4a"])
        XCTAssertEqual(next.orderedSegments.first?.audioOffset ?? -1, 18, accuracy: 0.001, "seconds into its own audio")
    }

    func testAnInterruptionThatCantResumeStopsAndSaysSo() async throws {
        let c = make()
        try await c.turnOn(noticeAccepted: true)
        try await waitForTranscriber(1)
        say(c, "The budget review moved to Thursday afternoon.", at: 10, base: 0)
        let meeting = try XCTUnwrap(try context.fetch(FetchDescriptor<Meeting>()).first)
        // A call: resumable, and the engine comes back
        c.handleInterruption(ended: true, shouldResume: true)
        XCTAssertEqual(c.status, .listening)
        // iOS refuses the restart in the background
        capture.restartError = NSError(domain: "test", code: 1)
        c.handleInterruption(ended: true, shouldResume: true)
        XCTAssertEqual(c.status, .stopped(.interruption))
        XCTAssertTrue(notified.contains("Always on stopped for a call"))
        XCTAssertTrue(capture.stopped)
        XCTAssertFalse(c.isEnabled, "one tap turns it back on")
        await c.settle()
        XCTAssertNotNil(meeting.endedAt, "the conversation finished")
        XCTAssertEqual(meeting.audioFileName, "\(meeting.id.uuidString).m4a")
    }

    func testBatteryAndQuietHoursStop() async throws {
        let c = make()
        try await c.turnOn(noticeAccepted: true)
        battery = (0.15, false)
        c.tick()
        XCTAssertEqual(c.status, .stopped(.battery))
        XCTAssertTrue(notified.contains("Always on stopped: battery low"))

        battery = (0.9, true)
        defaults.set("09:00-10:00", forKey: AlwaysOnController.Keys.quietHours)
        do {
            try await c.turnOn()
            XCTFail("quiet hours")
        } catch {
            XCTAssertEqual(error as? AlwaysOnController.AlwaysOnError, .quietHours)
        }
        defaults.set("10:00-11:00", forKey: AlwaysOnController.Keys.quietHours)
        try await c.turnOn()
        now = t0.addingTimeInterval(3600)   // 10:00 in Los Angeles
        c.tick()
        XCTAssertEqual(c.status, .stopped(.quietHours))
        XCTAssertTrue(notified.contains("Quiet hours are over"), "the reminder at their end is planned")
    }

    func testTheDefaultPartIsFiveMinutes() {
        XCTAssertEqual(PartWriter.partSeconds, 300)
    }

    /// A-5: the morning plan made while quiet hours stopped Always on is one notification at their end.
    func testThePlanMadeInQuietHoursRidesOnTheirEndReminder() async throws {
        let c = make()
        var posted: [(id: String, title: String, body: String, at: Date?)] = []
        c.env.notify = { id, title, body, at in posted.append((id, title, body, at)) }
        XCTAssertFalse(c.mergePlanNotice(title: "Today: 4 meetings, 3 will record"), "nothing pending: the plan posts its own")
        defaults.set("10:00-11:00", forKey: AlwaysOnController.Keys.quietHours)
        try await c.turnOn(noticeAccepted: true)
        now = t0.addingTimeInterval(3600)   // 10:00 in Los Angeles
        c.tick()
        let reminder = try XCTUnwrap(posted.first { $0.id == AlwaysOnController.quietOverID })
        XCTAssertEqual(reminder.at, t0.addingTimeInterval(7200))
        now = t0.addingTimeInterval(5400)
        XCTAssertTrue(c.mergePlanNotice(title: "Today: 4 meetings, 3 will record"))
        let merged = try XCTUnwrap(posted.last)
        XCTAssertEqual(merged.id, AlwaysOnController.quietOverID, "the same request, replaced")
        XCTAssertEqual(merged.title, "Today: 4 meetings, 3 will record")
        XCTAssertEqual(merged.body, "Tap to turn Always on back on.")
        XCTAssertEqual(merged.at, reminder.at, "the same moment")
        now = t0.addingTimeInterval(7300)
        XCTAssertFalse(c.mergePlanNotice(title: "Today: 1 meeting, 1 will record"), "it fired: the plan posts its own")
    }

    /// Quiet hours changed while stopped for them: the reminder moves to the new end, or comes now.
    /// Back on before their end: the reminder goes and the plan posts its own.
    func testChangingQuietHoursMovesTheirEndReminderAndTurningBackOnDropsIt() async throws {
        let c = make()
        var cancelled: [String] = []
        var posted: [(id: String, title: String, at: Date?)] = []
        c.env.notify = { id, title, _, at in posted.append((id, title, at)) }
        c.env.cancelNotification = { cancelled.append($0) }
        defaults.set("10:00-11:00", forKey: AlwaysOnController.Keys.quietHours)
        try await c.turnOn(noticeAccepted: true)
        XCTAssertEqual(cancelled, [], "nothing pending")
        now = t0.addingTimeInterval(3600)   // 10:00 in Los Angeles
        c.tick()
        XCTAssertEqual(c.status, .stopped(.quietHours))
        // Shortened, still inside: the reminder moves to the new end
        now = t0.addingTimeInterval(4500)   // 10:15
        defaults.set("10:00-10:30", forKey: AlwaysOnController.Keys.quietHours)
        c.quietHoursChanged()
        XCTAssertEqual(cancelled, [AlwaysOnController.quietOverID])
        var reminder = try XCTUnwrap(posted.last)
        XCTAssertEqual(reminder.id, AlwaysOnController.quietOverID)
        XCTAssertEqual(reminder.title, "Quiet hours are over")
        XCTAssertEqual(reminder.at, t0.addingTimeInterval(5400), "10:30")
        // The plan rides on it, and stays on it when it moves again
        XCTAssertTrue(c.mergePlanNotice(title: "Today: 4 meetings, 3 will record"))
        defaults.set("10:00-10:45", forKey: AlwaysOnController.Keys.quietHours)
        c.quietHoursChanged()
        reminder = try XCTUnwrap(posted.last)
        XCTAssertEqual(reminder.title, "Today: 4 meetings, 3 will record")
        XCTAssertEqual(reminder.at, t0.addingTimeInterval(6300), "10:45")
        // Turned off: already over, so the reminder comes now
        now = t0.addingTimeInterval(4800)   // 10:20
        defaults.set(QuietHours.off, forKey: AlwaysOnController.Keys.quietHours)
        c.quietHoursChanged()
        XCTAssertEqual(cancelled.count, 3)
        reminder = try XCTUnwrap(posted.last)
        XCTAssertEqual(reminder.id, AlwaysOnController.quietOverID)
        XCTAssertEqual(reminder.title, "Today: 4 meetings, 3 will record")
        XCTAssertNil(reminder.at, "now")
        XCTAssertFalse(c.mergePlanNotice(title: "Today: 4 meetings, 3 will record"), "it came: the plan posts its own")
        // Back on before their end: the reminder goes, nothing replaces it
        defaults.set("10:30-11:00", forKey: AlwaysOnController.Keys.quietHours)
        try await c.turnOn()
        XCTAssertEqual(cancelled.count, 3, "nothing pending")
        now = t0.addingTimeInterval(5400)   // 10:30
        c.tick()
        XCTAssertEqual(c.status, .stopped(.quietHours))
        now = t0.addingTimeInterval(6000)   // 10:40, still inside
        defaults.set(QuietHours.off, forKey: AlwaysOnController.Keys.quietHours)
        let before = posted.count
        try await c.turnOn()
        XCTAssertEqual(cancelled.count, 4, "turned back on: the reminder goes")
        c.quietHoursChanged()
        XCTAssertEqual(cancelled.count, 4)
        XCTAssertFalse(posted[before...].contains { $0.id == AlwaysOnController.quietOverID }, "on again: no reminder")
        XCTAssertFalse(c.mergePlanNotice(title: "Today: 4 meetings, 3 will record"))
    }
    /// The Live Activity's Mark: ★ in the open conversation, opening one if none is open.
    func testMarkGoesIntoTheOpenConversationOrOpensOne() async throws {
        let c = make()
        XCTAssertNil(c.addMark(), "not listening")
        try await c.turnOn(noticeAccepted: true)
        try await waitForTranscriber(1)
        let first = try XCTUnwrap(c.addMark())
        let opened = try XCTUnwrap(c.conversationID)
        XCTAssertEqual(first.meeting?.id, opened)
        XCTAssertEqual(first.markerKind, .default)
        say(c, "The launch moved to the second week of March.", at: 10, base: 0)
        XCTAssertEqual(c.conversationID, opened, "the line goes into the same conversation")
        let second = try XCTUnwrap(c.addMark())
        XCTAssertEqual(second.meeting?.id, opened)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Meeting>()).count, 1)
        XCTAssertEqual(try context.fetch(FetchDescriptor<MomentMarker>()).filter { !$0.isTypedNote }.count, 2)
    }
}

/// E3 (amended 2b) and A-14: where Your day is offered, and the watch's line on the Always on card.
@MainActor
final class AlwaysOnCardLogicTests: XCTestCase {
    private let la = TimeZone(identifier: "America/Los_Angeles")!
    private let now = ISO8601DateFormatter().date(from: "2026-12-03T20:00:00Z")!   // 12:00 in Los Angeles

    private func meeting(_ hoursAgo: Double, alwaysOn: Bool) -> Meeting {
        let m = Meeting(title: "M", startedAt: now.addingTimeInterval(-hoursAgo * 3600))
        if alwaysOn { m.startedBy = Meeting.StartedBy.alwaysOn }
        return m
    }

    func testYourDayIsOfferedOnlyWhereItHasSomethingToDo() {
        XCTAssertFalse(YourDayOffer.today(meetings: [], now: now, timeZone: la))
        XCTAssertFalse(YourDayOffer.today(meetings: [meeting(1, alwaysOn: false)], now: now, timeZone: la), "a recording isn't a conversation")
        XCTAssertFalse(YourDayOffer.today(meetings: [meeting(13, alwaysOn: true)], now: now, timeZone: la), "yesterday's conversation")
        XCTAssertTrue(YourDayOffer.today(meetings: [meeting(2, alwaysOn: true)], now: now, timeZone: la))
        XCTAssertFalse(YourDayOffer.day([meeting(1, alwaysOn: false)]), "one recording: its own notes are enough")
        XCTAssertTrue(YourDayOffer.day([meeting(1, alwaysOn: false), meeting(2, alwaysOn: false)]))
        XCTAssertTrue(YourDayOffer.day([meeting(1, alwaysOn: true)]))
        XCTAssertFalse(YourDayOffer.day([]))
    }

    func testTheWatchLineSaysWhetherTheWatchListens() throws {
        let us = Locale(identifier: "en_US")
        let since = ISO8601DateFormatter().date(from: "2026-12-03T17:14:00Z")!   // 9:14 AM
        let lastEnd = now.addingTimeInterval(-300)
        let listening = try XCTUnwrap(WatchListeningLine.text(since: since, lastEnd: lastEnd, final: false, now: now, locale: us, timeZone: la))
        XCTAssertTrue(listening.hasPrefix("Apple Watch: listening since 9:14"), listening)
        XCTAssertNil(WatchListeningLine.text(since: since, lastEnd: now.addingTimeInterval(-11 * 60), final: false, now: now, locale: us, timeZone: la),
                     "no part for 11 minutes: not known to listen")
        let off = try XCTUnwrap(WatchListeningLine.text(since: since, lastEnd: ISO8601DateFormatter().date(from: "2026-12-03T18:02:00Z")!,
                                                        final: true, now: now, locale: us, timeZone: la))
        XCTAssertTrue(off.hasPrefix("Apple Watch: off since 10:02"), off)
        XCTAssertNil(WatchListeningLine.text(since: nil, lastEnd: nil, final: false, now: now), "nothing known: the instruction shows")

        // What the parts write: the session's first start, its latest end, final once the last arrives
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "WatchLine-\(UUID().uuidString)"))
        let session = UUID()
        WatchListeningLine.record(session: session, startedAt: since.addingTimeInterval(300), endedAt: since.addingTimeInterval(600), final: false, defaults: defaults)
        WatchListeningLine.record(session: session, startedAt: since, endedAt: since.addingTimeInterval(300), final: false, defaults: defaults)
        XCTAssertEqual(defaults.double(forKey: WatchListeningLine.sinceKey), since.timeIntervalSince1970)
        XCTAssertEqual(defaults.double(forKey: WatchListeningLine.lastEndKey), since.addingTimeInterval(600).timeIntervalSince1970)
        XCTAssertFalse(defaults.bool(forKey: WatchListeningLine.finalKey))
        WatchListeningLine.record(session: session, startedAt: since.addingTimeInterval(600), endedAt: since.addingTimeInterval(700), final: true, defaults: defaults)
        XCTAssertTrue(defaults.bool(forKey: WatchListeningLine.finalKey))
        // A new session starts over
        WatchListeningLine.record(session: UUID(), startedAt: now, endedAt: now.addingTimeInterval(300), final: false, defaults: defaults)
        XCTAssertEqual(defaults.double(forKey: WatchListeningLine.sinceKey), now.timeIntervalSince1970)
        XCTAssertFalse(defaults.bool(forKey: WatchListeningLine.finalKey))
    }
}

/// PartWriter with real audio: parts rotate after `partSeconds`, in the watch format.
final class PartWriterTests: XCTestCase {
    final class Box: @unchecked Sendable {
        let lock = NSLock()
        var opened: [PartWriter.Part] = []
        var closed: [PartWriter.Part] = []
    }

    func testRotatesIntoWatchFormatParts() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "parts-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let box = Box()
        let writer = PartWriter(directory: dir, partSeconds: 1,
                                onOpen: { p in box.lock.withLock { box.opened.append(p) } },
                                onClose: { p in box.lock.withLock { box.closed.append(p) } })
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        writer.open(at: 0)
        var heard = 0.0
        for _ in 0..<35 {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
            buffer.frameLength = 4800
            let p = buffer.floatChannelData![0]
            for i in 0..<4800 { p[i] = 0.3 * sinf(Float(i) * 0.05) }
            heard += 0.1
            writer.write(buffer, endingAt: heard)
        }
        writer.close()
        XCTAssertEqual(box.closed.count, 4)
        XCTAssertEqual(box.opened.map(\.index), [0, 1, 2, 3])
        for part in box.closed.prefix(3) {
            XCTAssertEqual(part.duration, 1, accuracy: 0.11)
            let file = try AVAudioFile(forReading: part.url)
            XCTAssertEqual(file.fileFormat.sampleRate, WatchTransfer.sampleRate)
            XCTAssertEqual(Int(file.fileFormat.channelCount), WatchTransfer.channels)
            XCTAssertEqual(part.url.lastPathComponent, PartWriter.fileName(part.index))
        }
        XCTAssertEqual(box.opened[1].start, 1.0, accuracy: 0.11)
    }
}

/// Delete and Strike on a conversation still in parts; retention; Your day's purge.
@MainActor
final class AlwaysOnPurgeTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUp() async throws {
        container = try ModelContainer(for: Schema(Storage.modelTypes), configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
    }

    func testStrikeOnAConversationInPartsSilencesTheRightParts() async throws {
        Storage.prepare()
        let folder = "always-on/test-\(UUID().uuidString)"
        let root = Storage.audio.appending(path: folder, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let p0 = root.appending(path: "p0.m4a"), p1 = root.appending(path: "p1.m4a")
        try Self.writeWatchFormatTone(p0, seconds: 2)
        try Self.writeWatchFormatTone(p1, seconds: 2)
        let meeting = Meeting(title: "Always on — Dec 3, 9:14 AM")
        context.insert(meeting)
        meeting.audioParts = [.init(file: "\(folder)/p0.m4a", offset: 0), .init(file: "\(folder)/p1.m4a", offset: 2)]
        let before = AlwaysOnPartsLedger.count(meeting.id)
        // Conversation seconds 1.5…2.5: the end of p0 and the start of p1
        try await RedactionEngine.silenceAudio([1.5...2.5], meeting: meeting)
        XCTAssertEqual(AlwaysOnPartsLedger.count(meeting.id), before + 1, "a join that read them before is made again")
        let (a, rate, _) = try AudioFixtures.decode(p0)
        let (b, _, _) = try AudioFixtures.decode(p1)
        XCTAssertLessThan(AudioFixtures.peak(a, rate, 1.6...1.9), 0.02)
        XCTAssertGreaterThan(AudioFixtures.peak(a, rate, 0.3...1.2), 0.2)
        XCTAssertLessThan(AudioFixtures.peak(b, rate, 0.1...0.4), 0.02)
        XCTAssertGreaterThan(AudioFixtures.peak(b, rate, 0.8...1.8), 0.2)
    }

    /// A part as Always on writes it: AAC, mono, 16 kHz, 32 kbit/s
    static func writeWatchFormatTone(_ url: URL, seconds: Double) throws {
        let rate = WatchTransfer.sampleRate
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate,
                                       AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: WatchTransfer.bitRate]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let n = AVAudioFrameCount(seconds * rate)
        let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: n))
        buf.frameLength = n
        let p = buf.floatChannelData![0]
        for i in 0..<Int(n) { p[i] = 0.5 * sinf(2 * .pi * 440 * Float(i) / Float(rate)) }
        try file.write(from: buf)
    }

    func testAlwaysOnAudioGoesAfterSevenDaysOnlyForAlwaysOn() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "keep-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        func make(_ title: String, alwaysOn: Bool, endedDaysAgo: Double) throws -> Meeting {
            let m = Meeting(title: title, startedAt: now.addingTimeInterval(-endedDaysAgo * 86_400 - 600))
            m.endedAt = now.addingTimeInterval(-endedDaysAgo * 86_400)
            m.startedBy = alwaysOn ? Meeting.StartedBy.alwaysOn : nil
            m.audioFileName = "\(m.id.uuidString).m4a"
            try Data("a".utf8).write(to: dir.appending(path: m.audioFileName!))
            context.insert(m)
            return m
        }
        let old = try make("old conversation", alwaysOn: true, endedDaysAgo: 8)
        let meeting = try make("old meeting", alwaysOn: false, endedDaysAgo: 8)
        let recent = try make("recent conversation", alwaysOn: true, endedDaysAgo: 6)
        try context.save()
        await SpacePrune.applyRetention(context: context, session: nil, redactions: nil, days: 0, audioDirectory: dir, now: now)
        XCTAssertNil(old.audioFileName)
        XCTAssertNotNil(old.audioRemovedAt)
        XCTAssertNotNil(meeting.audioFileName, "meetings keep the owner's setting (Forever)")
        XCTAssertNotNil(recent.audioFileName)

        XCTAssertEqual(SpacePrune.alwaysOnKeepDue(meetings: [old, meeting, recent], now: now, keep: "7").map(\.title), ["old conversation"])
        XCTAssertTrue(SpacePrune.alwaysOnKeepDue(meetings: [old, meeting, recent], now: now, keep: "forever").isEmpty)
        XCTAssertTrue(SpacePrune.alwaysOnKeepDue(meetings: [old], now: now, keep: "12").isEmpty, "an unknown value deletes nothing")
    }

    func testTheDefaultKeepsWhatWasOpenedMarkedOrUsedInYourDay() throws {
        let now = Date()
        func make(_ title: String) -> Meeting {
            let m = Meeting(title: title, startedAt: now.addingTimeInterval(-100 * 86_400 - 600))
            m.endedAt = now.addingTimeInterval(-100 * 86_400)
            m.startedBy = Meeting.StartedBy.alwaysOn
            context.insert(m)
            return m
        }
        let untouched = make("untouched"), opened = make("opened"), marked = make("marked"), inYourDay = make("in Your day")
        opened.openedAt = now.addingTimeInterval(-99 * 86_400)
        let k = MomentMarker(at: marked.startedAt.addingTimeInterval(7), kind: .note, note: "typed")
        context.insert(k)
        k.meeting = marked
        try DayNoteStore.save(day: "2026-08-26", markdown: "## Decided\n- ship it", modelUsed: "m", sources: [inYourDay.id], context: context)
        try context.save()
        let all = [untouched, opened, marked, inYourDay]
        let used = SpacePrune.usedInYourDay(context: context)
        XCTAssertEqual(AlwaysOnController.keepValues.first, AlwaysOnController.defaultKeep)
        XCTAssertEqual(SpacePrune.alwaysOnKeepDue(meetings: all, now: now, keep: "unused_90", usedInYourDay: used).map(\.title), ["untouched"])
        XCTAssertEqual(SpacePrune.alwaysOnKeepDue(meetings: all, now: now, keep: "30", usedInYourDay: used).count, 4,
                       "an explicit choice deletes every old conversation")
        XCTAssertTrue(SpacePrune.alwaysOnKeepDue(meetings: [untouched], now: now.addingTimeInterval(-11 * 86_400), keep: "unused_90").isEmpty,
                      "not yet 90 days old")
        // Used in Your day is opened, which syncs: the Mac keeps it too
        XCTAssertNotNil(inYourDay.openedAt)
        XCTAssertTrue(SpacePrune.alwaysOnKeepDue(meetings: [inYourDay], now: now, keep: "unused_90").isEmpty, "without this device's Your day")

        // Opened on the Mac: kept here; the earliest time wins, none never clears it
        XCTAssertTrue(SyncEngine.mergeOpened(SyncIDs.ms(now.addingTimeInterval(-50 * 86_400)), into: untouched))
        XCTAssertTrue(SpacePrune.alwaysOnKeepDue(meetings: [untouched], now: now, keep: "unused_90").isEmpty)
        XCTAssertFalse(SyncEngine.mergeOpened(SyncIDs.ms(now), into: untouched), "later")
        XCTAssertFalse(SyncEngine.mergeOpened(nil, into: untouched), "none")
        XCTAssertTrue(SyncEngine.mergeOpened(SyncIDs.ms(now.addingTimeInterval(-60 * 86_400)), into: untouched), "earlier")
        XCTAssertEqual(untouched.openedAt.map(SyncIDs.ms), SyncIDs.ms(now.addingTimeInterval(-60 * 86_400)))
    }

    func testDayNotePurgeRemovesItWholeAndKeepsTheMarker() throws {
        let a = Meeting(title: "A"), b = Meeting(title: "B"), c = Meeting(title: "C")
        for m in [a, b, c] { context.insert(m) }
        try DayNoteStore.save(day: "2026-12-03", markdown: "## Decided\n- ship it", modelUsed: "m", sources: [a.id, b.id], context: context)
        try DayNoteStore.save(day: "2026-12-02", markdown: "## Decided\n- other", modelUsed: "m", sources: [c.id], context: context)
        XCTAssertEqual(DayNoteStore.purge(meetingID: a.id, context: context), 1)
        let day = try XCTUnwrap(DayNoteStore.note(day: "2026-12-03", context: context))
        XCTAssertTrue(day.wasRemoved)
        XCTAssertEqual(day.markdown, "")
        XCTAssertEqual(day.removedNote, "edited")
        XCTAssertEqual(DayNoteStore.note(day: "2026-12-02", context: context)?.markdown, "## Decided\n- other")
        // Deleting a recording purges the Your day made from it
        RecordingDeletion.delete(c, context: context, redactions: nil, screenCapture: nil)
        XCTAssertEqual(DayNoteStore.note(day: "2026-12-02", context: context)?.wasRemoved, true)
    }

    func testYourDayIsNotSavedWhenASourceChangedMeanwhile() async throws {
        let la = TimeZone.current
        let day = TodayPlan.localDay(.now, timeZone: la)
        let start = TodayPlan.dayBounds(of: .now, timeZone: la).start.addingTimeInterval(3600)
        let m = Meeting(title: "Planning", startedAt: start)
        m.endedAt = start.addingTimeInterval(1200)
        m.aiNotes = "## Summary\nWe planned the launch."
        context.insert(m)
        let s = Segment(text: "We will launch the beta on Monday morning.", start: start.addingTimeInterval(10), duration: 3)
        context.insert(s)
        s.meeting = m
        try context.save()
        let endpoint = AIEndpoint(provider: .custom, baseURL: URL(string: "http://127.0.0.1:11434/v1"), apiKey: nil, model: "m",
                                  contextTokens: 32_768, consentGranted: true)
        do {
            try await DayNoteMaker.make(day: day, isPro: false, endpoint: endpoint, context: context, complete: { _, _, _ in "x" })
            XCTFail("Pro only")
        } catch {
            XCTAssertEqual(error as? DayNoteMaker.Failure, .notPro)
        }
        // The transcript is edited while the page is being made: not saved
        let edit: MeetingAI.Complete = { _, _, _ in
            await MainActor.run { s.text = "We will launch on Monday." }
            return "## Decided\n- launch"
        }
        do {
            try await DayNoteMaker.make(day: day, isPro: true, endpoint: endpoint, context: context, complete: edit)
            XCTFail("a source changed")
        } catch {
            XCTAssertEqual(error as? DayNoteMaker.Failure, .sourceChanged)
        }
        XCTAssertNil(DayNoteStore.note(day: day, context: context))
        let note = try await DayNoteMaker.make(day: day, isPro: true, endpoint: endpoint, context: context,
                                               complete: { _, _, _ in "## Decided\n- launch" })
        XCTAssertEqual(note.sourceMeetingIDs, [m.id.uuidString])
        XCTAssertEqual(note.markdown, "## Decided\n- launch")
    }
    func testYourDayByItselfIsDueTheDayBeforeAPlanAndWhenQuietHoursStart() throws {
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let at = { (s: String) in ISO8601DateFormatter().date(from: s)! }
        XCTAssertEqual(YourDayAuto.dueDays(today: "2026-12-04", lastPlanDay: "2026-12-04", quietStartedAt: nil, timeZone: utc), ["2026-12-03"])
        XCTAssertEqual(YourDayAuto.dueDays(today: "2026-12-04", lastPlanDay: "2026-12-03", quietStartedAt: nil, timeZone: utc), [],
                       "today's plan isn't made yet")
        XCTAssertEqual(YourDayAuto.dueDays(today: "2026-12-04", lastPlanDay: nil, quietStartedAt: at("2026-12-04T21:00:00Z"), timeZone: utc),
                       ["2026-12-04"], "quiet hours in the evening: that day")
        XCTAssertEqual(YourDayAuto.dueDays(today: "2026-12-05", lastPlanDay: "2026-12-05", quietStartedAt: at("2026-12-05T01:00:00Z"), timeZone: utc),
                       ["2026-12-04"], "a start before noon belongs to the evening before; once")
        XCTAssertEqual(YourDayAuto.dueDays(today: "2026-03-01", lastPlanDay: "2026-03-01", quietStartedAt: nil, timeZone: utc), ["2026-02-28"])
    }
    func testYourDayIsMadeByItselfOnceUnderTheAutomaticNotesRulesAndWaitsWhileRecording() async throws {
        let key = AutoNotes.settingKey
        let before = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(true, forKey: key)
        defer { UserDefaults.standard.set(before, forKey: key) }
        let day = TodayPlan.localDay(.now)
        let start = TodayPlan.dayBounds(of: .now, timeZone: .current).start.addingTimeInterval(3600)
        let m = Meeting(title: "Planning", startedAt: start)
        m.endedAt = start.addingTimeInterval(1200)
        m.aiNotes = "## Summary\nWe planned the launch."
        context.insert(m)
        let s = Segment(text: "We will launch the beta on Monday morning.", start: start.addingTimeInterval(10), duration: 3)
        context.insert(s)
        s.meeting = m
        try context.save()
        let endpoint = AIEndpoint(provider: .custom, baseURL: URL(string: "http://127.0.0.1:11434/v1"), apiKey: nil, model: "m",
                                  contextTokens: 32_768, consentGranted: true)
        final class Box: @unchecked Sendable {
            var recording = true
            var asked = 0
        }
        let box = Box()
        let complete: MeetingAI.Complete = { _, _, _ in
            box.asked += 1
            return "## Decided\n- launch"
        }
        let auto = YourDayAuto()
        XCTAssertNil(auto.run(days: [day], isPro: false, endpoint: endpoint, context: context, complete: complete), "Pro only")
        XCTAssertNil(auto.run(days: [day], isPro: true, endpoint: nil, context: context, complete: complete), "AI set up")
        UserDefaults.standard.set(false, forKey: key)
        XCTAssertNil(auto.run(days: [day], isPro: true, endpoint: endpoint, context: context, complete: complete), "Make notes automatically")
        UserDefaults.standard.set(true, forKey: key)
        let task = auto.run(days: [day], isPro: true, endpoint: endpoint, context: context, complete: complete,
                            poll: .milliseconds(10), isRecording: { box.recording })
        XCTAssertNotNil(task)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(box.asked, 0, "nothing is asked while something is recorded")
        box.recording = false
        await task?.value
        XCTAssertEqual(box.asked, 1)
        XCTAssertEqual(DayNoteStore.note(day: day, context: context)?.markdown, "## Decided\n- launch")
        XCTAssertNil(auto.run(days: [day], isPro: true, endpoint: endpoint, context: context, complete: complete), "once per day")
    }
}
