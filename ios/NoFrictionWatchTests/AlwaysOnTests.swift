import XCTest
@testable import NoFrictionWatch

/// Always on on the watch (docs/AUTO_RECORDING.md §8, §13.0): the state
/// machine, parts sent while it listens, the capability check, the transfer
/// contract additions and the Today context.
final class AlwaysOnStateMachineTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_790_000_000)
    private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    func testRotationClosesOnePartAndOpensTheNextAtTheSameMoment() throws {
        var m = AlwaysOnStateMachine()
        let session = UUID()
        try m.start(session: session, at: at(0))
        XCTAssertEqual(m.phase, .listening(part: 0))
        XCTAssertFalse(m.rotationDue(audioInPart: 299))
        XCTAssertTrue(m.rotationDue(audioInPart: 300))
        let mark = try XCTUnwrap(m.mark(.default, at: at(120)))
        XCTAssertEqual(mark.offset ?? -1, 120, accuracy: 0.001)

        let p0 = try m.rotate(at: at(300))
        XCTAssertEqual(p0, .init(session: session, seq: 0, start: at(0), end: at(300), final: false, markers: [mark]))
        XCTAssertEqual(m.phase, .listening(part: 1))
        XCTAssertEqual(m.markers, [], "a mark goes with the part it was made in")
        let p1 = try m.rotate(at: at(600))
        XCTAssertEqual(p1.start, p0.end, "no gap between parts")
        XCTAssertEqual(p1.seq, 1)
        XCTAssertEqual(m.elapsed(at: at(700)), 700, accuracy: 0.001)
    }

    func testEveryStopReasonClosesThePartAsTheLast() throws {
        let reasons: [AlwaysOnStateMachine.StopReason] = [.user, .interruption, .battery, .disk, .quietHours, .endedBySystem]
        for reason in reasons {
            var m = AlwaysOnStateMachine()
            let session = UUID()
            try m.start(session: session, at: at(0))
            _ = try m.rotate(at: at(300))
            m.mark(.question, at: at(310))
            let last = try m.stop(reason, at: at(420))
            XCTAssertEqual(last.seq, 1, "\(reason)")
            XCTAssertTrue(last.final, "\(reason)")
            XCTAssertEqual(last.start, at(300))
            XCTAssertEqual(last.end, at(420))
            XCTAssertEqual(last.markers.map(\.kind), [.question])
            XCTAssertEqual(m.phase, .stopped(reason))
            XCTAssertFalse(reason.message.isEmpty)
            XCTAssertThrowsError(try m.rotate(at: at(500)))
            XCTAssertThrowsError(try m.stop(.user, at: at(500)))
            XCTAssertNil(m.mark(at: at(500)), "no marks once stopped")
        }
    }

    func testAStopRightAfterARotationStillHasAPartTheIPhoneAccepts() throws {
        var m = AlwaysOnStateMachine()
        try m.start(session: UUID(), at: at(0))
        _ = try m.rotate(at: at(300))
        let last = try m.stop(.user, at: at(300))
        XCTAssertLessThan(last.start, last.end, "partStart < partEnd (§12)")
    }

    func testCantStartTwice() throws {
        var m = AlwaysOnStateMachine()
        try m.start(session: UUID(), at: at(0))
        XCTAssertThrowsError(try m.start(session: UUID(), at: at(1)))
    }

    func testBatteryDiskAndQuietHoursStopIt() {
        typealias M = AlwaysOnStateMachine
        XCTAssertNil(M.stopReason(battery: 0.5, freeBytes: 2_000_000_000, waitingSeconds: 0, inQuietHours: false))
        XCTAssertNil(M.stopReason(battery: nil, freeBytes: nil, waitingSeconds: 0, inQuietHours: false), "unknown values never stop it")
        XCTAssertEqual(M.stopReason(battery: 0.14, freeBytes: nil, waitingSeconds: 0, inQuietHours: false), .battery)
        XCTAssertNil(M.stopReason(battery: 0.15, freeBytes: nil, waitingSeconds: 0, inQuietHours: false))
        XCTAssertEqual(M.stopReason(battery: 0.25, freeBytes: nil, waitingSeconds: 0, inQuietHours: false, batteryStop: 0.30), .battery,
                       "the §13.1 S4 fallback raises the stop to 30%")
        XCTAssertEqual(M.stopReason(battery: 0.9, freeBytes: 400_000_000, waitingSeconds: 0, inQuietHours: false), .disk)
        XCTAssertEqual(M.stopReason(battery: 0.9, freeBytes: nil, waitingSeconds: 24 * 3600 + 1, inQuietHours: false), .disk,
                       "more than 24 hours waiting for the iPhone")
        XCTAssertNil(M.stopReason(battery: 0.9, freeBytes: nil, waitingSeconds: 24 * 3600, inQuietHours: false))
        XCTAssertEqual(M.stopReason(battery: 0.9, freeBytes: nil, waitingSeconds: 0, inQuietHours: true), .quietHours)
        XCTAssertEqual(AlwaysOnStateMachine.StopReason.disk.message, "Always on stopped: waiting for your iPhone")
        XCTAssertEqual(AlwaysOnStateMachine.StopReason.battery.message, "Always on stopped: battery low")
    }

    func testQuietHoursAcrossMidnight() throws {
        let tz = TimeZone(identifier: "America/Los_Angeles")!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let night = cal.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 23, minute: 30))!
        let morning = cal.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 8))!
        XCTAssertTrue(try QuietHours.contains("21:00-07:00", now: night, timeZone: tz))
        XCTAssertFalse(try QuietHours.contains("21:00-07:00", now: morning, timeZone: tz))
        XCTAssertFalse(try QuietHours.contains("off", now: night, timeZone: tz))
    }
}

/// Always on parts on their way: sent while listening, deleted only after
/// the ack, only to an iPhone that imports them.
@MainActor
final class AlwaysOnTransferTests: XCTestCase {
    private var dir: URL!
    private let t0 = Date(timeIntervalSince1970: 1_790_000_000)

    override func setUp() async throws {
        dir = URL.temporaryDirectory.appending(path: "nf-watch-always-on-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    final class Transport: RecordingTransport {
        var canTransfer = true
        var acceptsAlwaysOn = true
        var outstandingTransfers: Set<String> = []
        var sent: [(URL, [String: Any])] = []
        func transferFile(_ url: URL, metadata: [String: Any]) {
            sent.append((url, metadata))
            if let meta = WatchRecordingMetadata(dictionary: metadata) {
                outstandingTransfers.insert(WatchTransfer.partKey(meta.recordingID, meta.part))
            }
        }
        func finish(_ id: UUID, _ part: Int) { outstandingTransfers.remove(WatchTransfer.partKey(id, part)) }
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }

    /// A listening run with part 0 closed (5 minutes) and part 1 being written.
    private func listening(_ store: WatchRecordingStore) throws -> (UUID, AlwaysOnStateMachine) {
        var machine = AlwaysOnStateMachine()
        let session = UUID()
        let url0 = store.beginAlwaysOn(session: session, startedAt: t0)
        try machine.start(session: session, at: t0)
        FileManager.default.createFile(atPath: url0.path(percentEncoded: false), contents: Data(repeating: 1, count: 128))
        machine.mark(at: t0.addingTimeInterval(60))
        let p0 = try machine.rotate(at: t0.addingTimeInterval(300))
        store.closeAlwaysOnPart(p0, duration: 299.9)
        let url1 = store.url(WatchRecordingStore.partName(session, 1))
        FileManager.default.createFile(atPath: url1.path(percentEncoded: false), contents: Data(repeating: 2, count: 128))
        return (session, machine)
    }

    func testAlwaysOnPartsGoWhileItListensAndOrdinaryRecordingsWaitForStop() throws {
        let store = WatchRecordingStore(directory: dir)
        let transport = Transport()
        let queue = WatchTransferQueue(store: store, transport: transport)
        // An ordinary recording still running holds its file until Stop
        let ordinary = UUID()
        let ordinaryURL = store.beginRecording(id: ordinary, startedAt: t0)
        FileManager.default.createFile(atPath: ordinaryURL.path(percentEncoded: false), contents: Data(repeating: 3, count: 128))
        var (session, machine) = try listening(store)

        XCTAssertEqual(queue.sendPending(), 1, "the closed Always on part goes now; the ordinary recording waits")
        XCTAssertEqual(store.entry(session)?.status, .recording, "still listening")
        let raw = transport.sent[0].1
        XCTAssertEqual(raw[WatchTransfer.Key.mode] as? String, "always_on")
        XCTAssertEqual(raw[WatchTransfer.Key.sessionID] as? String, session.uuidString)
        XCTAssertEqual(raw[WatchTransfer.Key.seq] as? Int, 0)
        XCTAssertNil(raw[WatchTransfer.Key.partCount], "an Always on session is never imported as one recording")
        XCTAssertEqual(raw[WatchTransfer.Key.final] as? Bool, false)
        let meta = try XCTUnwrap(WatchRecordingMetadata(dictionary: raw))
        XCTAssertTrue(meta.isAlwaysOn)
        XCTAssertEqual(meta.startedAt, t0)
        XCTAssertEqual(meta.endedAt, t0.addingTimeInterval(300))
        XCTAssertEqual(meta.markers.count, 1)
        XCTAssertEqual(meta.kind, .personal)
        XCTAssertEqual(queue.sendPending(), 0, "the open part isn't sent; part 0 is in flight")

        // Stop: the last part goes, marked final; the ordinary one is still recording
        let last = try machine.stop(.user, at: t0.addingTimeInterval(400))
        store.closeAlwaysOnPart(last, duration: 100)
        XCTAssertEqual(store.entry(session)?.status, .saved)
        XCTAssertEqual(queue.sendPending(), 1)
        let lastMeta = try XCTUnwrap(WatchRecordingMetadata(dictionary: transport.sent[1].1))
        XCTAssertEqual(lastMeta.part, 1)
        XCTAssertTrue(lastMeta.final)
        XCTAssertFalse(transport.sent.contains { ($0.1[WatchTransfer.Key.recordingID] as? String) == ordinary.uuidString })
    }

    func testAPartIsDeletedOnlyAfterTheIPhonesAck() throws {
        let store = WatchRecordingStore(directory: dir)
        let transport = Transport()
        let queue = WatchTransferQueue(store: store, transport: transport)
        var (session, machine) = try listening(store)
        let part0 = store.url(WatchRecordingStore.partName(session, 0))
        XCTAssertEqual(queue.sendPending(), 1)
        transport.finish(session, 0)
        queue.didFinish(recordingID: session, part: 0, errorMessage: nil)
        XCTAssertTrue(exists(part0), "handed off is not stored: kept")
        XCTAssertEqual(store.alwaysOnWaitingSeconds, 299.9, accuracy: 0.01)
        queue.confirmed([WatchTransfer.partKey(session, 0)])
        XCTAssertFalse(exists(part0), "deleted once the iPhone confirmed")
        XCTAssertEqual(store.entry(session)?.status, .recording, "the run still listens")
        XCTAssertEqual(store.alwaysOnWaitingSeconds, 0)

        // A failed send of the next part keeps it and leaves the run listening
        let p1 = try machine.rotate(at: t0.addingTimeInterval(600))
        store.closeAlwaysOnPart(p1, duration: 300)
        XCTAssertEqual(queue.sendPending(), 1)
        transport.finish(session, 1)
        queue.didFinish(recordingID: session, part: 1, errorMessage: "Not reachable")
        XCTAssertEqual(store.entry(session)?.status, .recording)
        XCTAssertTrue(exists(store.url(WatchRecordingStore.partName(session, 1))))
        XCTAssertEqual(queue.sendPending(), 1, "sent again")

        let last = try machine.stop(.battery, at: t0.addingTimeInterval(650))
        FileManager.default.createFile(atPath: store.url(WatchRecordingStore.partName(session, 2)).path(percentEncoded: false), contents: Data([1]))
        store.closeAlwaysOnPart(last, duration: 50)
        queue.confirmed([WatchTransfer.partKey(session, 1), WatchTransfer.partKey(session, 2)])
        XCTAssertEqual(store.entry(session)?.status, .delivered)
        XCTAssertEqual(store.entry(session)?.alwaysOnParts?.values.flatMap(\.markers) ?? [], [], "the watch keeps no more than it needs")
    }

    func testAnOlderIPhoneGetsNoAlwaysOnPartsAndIsNotOfferedAlwaysOn() throws {
        XCTAssertFalse(WatchTransfer.acceptsAlwaysOn([:]), "no caps: an older iPhone app")
        XCTAssertFalse(WatchTransfer.acceptsAlwaysOn([WatchTransfer.Key.caps: ["somethingElse"]]))
        XCTAssertFalse(WatchTransfer.acceptsAlwaysOn([WatchTransfer.Key.caps: "alwaysOn1"]), "wrong shape")
        XCTAssertTrue(WatchTransfer.acceptsAlwaysOn([WatchTransfer.Key.caps: ["alwaysOn1"]]))
        XCTAssertTrue(WatchTransfer.acceptsAlwaysOn(WatchTransfer.phoneContext(notebooks: [], today: [], quietHours: "off")))

        let store = WatchRecordingStore(directory: dir)
        let transport = Transport()
        transport.acceptsAlwaysOn = false
        let queue = WatchTransferQueue(store: store, transport: transport)
        _ = try listening(store)
        XCTAssertEqual(queue.sendPending(), 0, "kept on the watch, never deleted without an ack")
        transport.acceptsAlwaysOn = true
        XCTAssertEqual(queue.sendPending(), 1, "sent once the iPhone app takes them")
    }

    func testARunWatchOSEndedIsClosedAndSentAtLaunch() throws {
        let store = WatchRecordingStore(directory: dir)
        let (session, _) = try listening(store)
        // Relaunch: the part being written can't be read
        let relaunched = WatchRecordingStore(directory: dir)
        XCTAssertEqual(relaunched.recoverAlwaysOn(appVersion: "t", audioLength: { _ in nil }), 1)
        let entry = try XCTUnwrap(relaunched.entry(session))
        XCTAssertEqual(entry.status, .saved)
        XCTAssertEqual(entry.alwaysOnParts?[1]?.final, true, "an empty last part tells the iPhone it ended")
        XCTAssertEqual(entry.alwaysOnParts?[1]?.duration, 0)
        let transport = Transport()
        let queue = WatchTransferQueue(store: relaunched, transport: transport)
        XCTAssertEqual(queue.sendPending(), 2)
        let metas = transport.sent.compactMap { WatchRecordingMetadata(dictionary: $0.1) }
        XCTAssertEqual(metas.map(\.part).sorted(), [0, 1])
        XCTAssertEqual(metas.first { $0.part == 1 }?.final, true)
        XCTAssertEqual(relaunched.recoverInterrupted(appVersion: "t", audioLength: { _ in 10 }).kept, 0,
                       "ordinary recovery leaves Always on runs alone")

        // Nothing closed and nothing readable: the run is dropped
        let empty = UUID()
        relaunched.beginAlwaysOn(session: empty, startedAt: t0)
        XCTAssertEqual(relaunched.recoverAlwaysOn(appVersion: "t", audioLength: { _ in nil }), 1)
        XCTAssertNil(relaunched.entry(empty))
    }

    func testTheIndexKeepsAlwaysOnPartsAcrossLaunches() throws {
        let store = WatchRecordingStore(directory: dir)
        let (session, _) = try listening(store)
        let again = WatchRecordingStore(directory: dir)
        XCTAssertEqual(again.entry(session)?.alwaysOnParts?[0]?.duration ?? 0, 299.9, accuracy: 0.001)
        XCTAssertEqual(again.entry(session)?.alwaysOnParts?[0]?.markers.count, 1)
    }

    func testATodayRecordingCarriesItsItemAndStopsAtTheEndPlusTenMinutes() throws {
        let item = WatchTodayItem(id: "item-1", title: "Design review", start: t0, end: t0.addingTimeInterval(1800),
                                  recordOn: "watch", record: true, state: "planned")
        let options = WatchStartOptions.today(item, now: t0.addingTimeInterval(-60), discreet: false)
        XCTAssertEqual(options.planItemID, "item-1")
        XCTAssertEqual(options.limit, .minutes(41), "start - 1 min to end + 10 min")
        var m = RecorderStateMachine()
        try m.start(id: UUID(), at: t0, limit: options.limit, planItemID: options.planItemID)
        let meta = try m.stop(at: t0.addingTimeInterval(60), appVersion: "t")
        XCTAssertEqual(meta.planItemID, "item-1")
        XCTAssertEqual(WatchRecordingMetadata(dictionary: meta.dictionary)?.planItemID, "item-1")
    }
}

/// §8.1: Discreet works for Always on as it does for recordings.
@MainActor
final class AlwaysOnDiscreetTests: XCTestCase {
    private var dir: URL!
    private var wasDiscreet = false

    override func setUp() async throws {
        dir = URL.temporaryDirectory.appending(path: "nf-watch-always-on-discreet-\(UUID().uuidString)", directoryHint: .isDirectory)
        wasDiscreet = DiscreetSetting.isOn()
    }

    override func tearDown() async throws {
        DiscreetSetting.set(wasDiscreet)
        try? FileManager.default.removeItem(at: dir)
    }

    private func recorder() -> AlwaysOnRecorder {
        let store = WatchRecordingStore(directory: dir)
        let recorder = AlwaysOnRecorder(store: store, queue: WatchTransferQueue(store: store, transport: AlwaysOnTransferTests.Transport()))
        recorder.requestMicrophone = { true }
        recorder.startMicrophone = { _, _ in }
        recorder.battery = { 1 }
        recorder.freeBytes = { 50_000_000_000 }
        return recorder
    }

    func testTheRememberedDiscreetChoiceIsTakenAtStartAndResetOnStop() async throws {
        let r = recorder()
        DiscreetSetting.set(true)
        let started = await r.start()
        XCTAssertTrue(started)
        XCTAssertTrue(r.isListening)
        XCTAssertTrue(r.discreet, "the remembered choice")
        DiscreetSetting.set(false)
        XCTAssertTrue(r.discreet, "taken at the start: changing it later doesn't change this run")
        r.stop(.user)
        XCTAssertFalse(r.isListening)
        XCTAssertFalse(r.discreet, "reset on stop")
        // Not remembered: the normal screen
        let again = await r.start()
        XCTAssertTrue(again)
        XCTAssertFalse(r.discreet)
        r.stop(.user)
        XCTAssertFalse(r.discreet)
    }
}

/// The transfer contract additions (§8.2): `v` stays 1, every key is
/// optional, and what a first-version iPhone parser reads is unchanged.
final class WatchTransferAdditionsTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_790_000_000)

    /// A copy of the first version's parser (ios/Shared/WatchTransfer.swift at adae2a5).
    struct V1Metadata: Equatable {
        var recordingID: UUID
        var startedAt: Date
        var endedAt: Date
        var duration: Double
        var appVersion: String
        var pauses: [[Double]]
        var version: Int

        init?(dictionary d: [String: Any]) {
            guard let idString = d["recordingId"] as? String, let id = UUID(uuidString: idString),
                  let start = Self.date(d["startedAt"]), let end = Self.date(d["endedAt"]),
                  let duration = Self.number(d["duration"]) else { return nil }
            let pauses = ((d["pauses"] as? [Any]) ?? []).compactMap { item -> [Double]? in
                guard let pair = item as? [Any], pair.count == 2, let at = Self.number(pair[0]), let length = Self.number(pair[1]) else { return nil }
                return [at, length]
            }
            recordingID = id
            startedAt = start
            endedAt = end
            self.duration = duration
            appVersion = (d["appVersion"] as? String) ?? "unknown"
            self.pauses = pauses
            version = (d["v"] as? Int) ?? 1
            guard duration.isFinite, duration >= 0, endedAt >= startedAt, endedAt.timeIntervalSince(startedAt) <= 86_400,
                  pauses.allSatisfy({ $0[0] >= 0 && $0[1] >= 0 }) else { return nil }
        }

        private static func date(_ value: Any?) -> Date? {
            if let d = value as? Date { return d }
            if let n = value as? Double, n.isFinite { return Date(timeIntervalSince1970: n) }
            return nil
        }

        private static func number(_ value: Any?) -> Double? {
            if let n = value as? Double { return n.isFinite ? n : nil }
            if let n = value as? Int { return Double(n) }
            if let n = value as? NSNumber { return n.doubleValue.isFinite ? n.doubleValue : nil }
            return nil
        }
    }

    func testAnOrdinaryRecordingWithTheNewKeysReadsTheSameInTheFirstParser() throws {
        let id = UUID()
        let meta = WatchRecordingMetadata(recordingID: id, startedAt: t0, endedAt: t0.addingTimeInterval(700), duration: 600,
                                          appVersion: "2.2.0 (17)", pauses: [.init(at: 300, length: 100)], kind: .meeting,
                                          planItemID: "a1b2-c3")
        let d = meta.dictionary
        XCTAssertNil(d[WatchTransfer.Key.mode], "absent for an ordinary recording")
        XCTAssertEqual(d[WatchTransfer.Key.version] as? Int, 1, "v stays 1")
        // Through a property list, as WatchConnectivity sends it
        let data = try PropertyListSerialization.data(fromPropertyList: d, format: .binary, options: 0)
        let wire = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let v1 = try XCTUnwrap(V1Metadata(dictionary: wire))
        XCTAssertEqual(v1.recordingID, id)
        XCTAssertEqual(v1.startedAt, t0)
        XCTAssertEqual(v1.endedAt, t0.addingTimeInterval(700))
        XCTAssertEqual(v1.duration, 600)
        XCTAssertEqual(v1.pauses, [[300, 100]])
        XCTAssertEqual(v1.version, 1)
        // And this version reads it back whole
        let back = try XCTUnwrap(WatchRecordingMetadata(dictionary: wire))
        XCTAssertEqual(back, meta)
        // A first-version recording (none of the new keys) reads as an ordinary one
        let old: [String: Any] = ["recordingId": id.uuidString, "startedAt": t0, "endedAt": t0.addingTimeInterval(60), "duration": 60.0]
        let parsed = try XCTUnwrap(WatchRecordingMetadata(dictionary: old))
        XCTAssertFalse(parsed.isAlwaysOn)
        XCTAssertNil(parsed.planItemID)
        XCTAssertFalse(parsed.final)
    }

    func testAnAlwaysOnPartRoundTripsAndIsChecked() throws {
        let session = UUID()
        let mark = WatchMarker(kind: .important, at: t0.addingTimeInterval(30), offset: 30)
        let meta = WatchRecordingMetadata.alwaysOnPart(session: session, seq: 7, start: t0, end: t0.addingTimeInterval(300),
                                                       duration: 299.5, appVersion: "t", final: true, markers: [mark])
        let data = try PropertyListSerialization.data(fromPropertyList: meta.dictionary, format: .binary, options: 0)
        let wire = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let back = try XCTUnwrap(WatchRecordingMetadata(dictionary: wire))
        XCTAssertEqual(back, meta)
        XCTAssertEqual(back.part, 7)
        XCTAssertTrue(back.final)
        XCTAssertTrue(back.acceptable(now: t0.addingTimeInterval(400)))
        // Codable (the iPhone's staged JSON) keeps the new fields
        let json = try JSONDecoder().decode(WatchRecordingMetadata.self, from: JSONEncoder().encode(meta))
        XCTAssertEqual(json, meta)

        func bad(_ change: (inout [String: Any]) -> Void) -> Bool {
            var d = meta.dictionary
            change(&d)
            return WatchRecordingMetadata(dictionary: d) == nil
        }
        XCTAssertTrue(bad { $0[WatchTransfer.Key.sessionID] = "not-a-uuid" })
        XCTAssertTrue(bad { $0[WatchTransfer.Key.sessionID] = nil })
        XCTAssertTrue(bad { $0[WatchTransfer.Key.seq] = -1 })
        XCTAssertTrue(bad { $0[WatchTransfer.Key.seq] = 100_001 })
        XCTAssertFalse(bad { $0[WatchTransfer.Key.seq] = 100_000; $0[WatchTransfer.Key.part] = 100_000 })
        XCTAssertTrue(bad { $0[WatchTransfer.Key.partEnd] = self.t0 }, "partStart < partEnd")
        XCTAssertTrue(bad { $0[WatchTransfer.Key.partEnd] = self.t0.addingTimeInterval(361) }, "at most 6 minutes")
        XCTAssertTrue(bad { $0[WatchTransfer.Key.recordingID] = UUID().uuidString }, "recordingId is the session")
        XCTAssertFalse(meta.acceptable(now: t0.addingTimeInterval(-301)), "from the future by more than 5 minutes")
        XCTAssertTrue(meta.acceptable(now: t0.addingTimeInterval(1)))
    }

    func testTheTodayContextIsTodaysItemsWithTitlesCapped() {
        let long = String(repeating: "Quarterly planning ", count: 10)
        var items: [WatchTodayItem] = []
        for i in 0..<50 {
            let start: Date = t0.addingTimeInterval(Double(i) * 1800)
            let title: String = i == 0 ? long : "Meeting \(i)"
            let on: String = i % 2 == 0 ? "watch" : "iphone"
            items.append(WatchTodayItem(id: "item\(i)", title: title, start: start, end: start.addingTimeInterval(1500),
                                        recordOn: on, record: true, state: "planned"))
        }
        var context = WatchTransfer.phoneContext(notebooks: ["BIO 101"], today: items, quietHours: "21:00-07:00")
        XCTAssertEqual((context[WatchTransfer.Key.todayPlan] as? [Any])?.count, 40)
        var rows = context[WatchTransfer.Key.todayPlan] as! [Any]
        rows.append(["bad"])                                          // too short
        rows.append(["x y", "Title", t0, t0, "watch", true, "planned"]) // bad id
        rows.append(["ok1", "Title", t0, t0, "tv", true, "planned"])    // bad device
        context[WatchTransfer.Key.todayPlan] = rows
        let read = WatchTodayItem.items(fromContext: context)
        XCTAssertEqual(read.count, 40)
        XCTAssertEqual(read[0].title.count, 80)
        XCTAssertTrue(read[0].onWatch)
        XCTAssertFalse(read[1].onWatch)
        XCTAssertEqual(WatchTransfer.quietHours(fromContext: context), "21:00-07:00")
        XCTAssertEqual(WatchTransfer.quietHours(fromContext: [WatchTransfer.Key.quietHours: "25:00-07:00"]), "off")
        XCTAssertEqual(WatchTransfer.notebooks(fromContext: context), ["BIO 101"])
        XCTAssertEqual(WatchTodayItem.items(fromContext: [:]), [])

        let change = WatchTodayItem.change(id: "item2", onWatch: true)
        XCTAssertEqual(WatchTodayItem.parseChange(change)?.id, "item2")
        XCTAssertEqual(WatchTodayItem.parseChange(change)?.recordOn, "watch")
        XCTAssertNil(WatchTodayItem.parseChange([WatchTransfer.Key.todayChange: ["item2", "mac"]]))
    }

    /// A-9: a missed meeting carries why in an optional 8th field; 7-field rows (an older iPhone) still read.
    func testTheMissedReasonIsAnOptionalEighthField() {
        let missed = WatchTodayItem(id: "m1", title: "Standup", start: t0, end: t0.addingTimeInterval(900), recordOn: "iphone",
                                    record: true, state: "missed", reason: String(repeating: "r", count: 100))
        let planned = WatchTodayItem(id: "p1", title: "Review", start: t0.addingTimeInterval(1800), end: t0.addingTimeInterval(2700),
                                     recordOn: "watch", record: true, state: "planned", reason: "ignored")
        let rows = WatchTodayItem.context([missed, planned])
        XCTAssertEqual(rows[0].count, 8)
        XCTAssertEqual(rows[1].count, 7, "only a missed meeting sends a reason")
        let read = WatchTodayItem.items(fromContext: [WatchTransfer.Key.todayPlan: rows])
        XCTAssertEqual(read.map(\.id), ["m1", "p1"])
        XCTAssertEqual(read[0].reason?.count, 80, "cut to 80 characters")
        XCTAssertNil(read[1].reason)
        // An older iPhone: 7 fields, no reason
        let old: [Any] = [["m2", "Sync", t0, t0.addingTimeInterval(600), "iphone", true, "missed"]]
        let older = WatchTodayItem.items(fromContext: [WatchTransfer.Key.todayPlan: old])
        XCTAssertEqual(older.count, 1)
        XCTAssertNil(older[0].reason)
        // A newer iPhone's 8th field of the wrong type is ignored, the row still reads
        let odd: [Any] = [["m3", "Sync", t0, t0.addingTimeInterval(600), "iphone", true, "missed", 42]]
        XCTAssertEqual(WatchTodayItem.items(fromContext: [WatchTransfer.Key.todayPlan: odd]).first?.reason, nil)
        XCTAssertEqual(WatchTodayItem.items(fromContext: [WatchTransfer.Key.todayPlan: odd]).count, 1)
    }
}

/// The complication's state in the App Group (§8.6) and the Today
/// notifications' choice of meetings (§8.4).
final class ComplicationAndTodayTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_790_000_000)

    private func item(_ id: String, at s: Double, on: String = "watch", record: Bool = true, state: String = "planned") -> WatchTodayItem {
        WatchTodayItem(id: id, title: "Meeting \(id)", start: t0.addingTimeInterval(s), end: t0.addingTimeInterval(s + 1800),
                       recordOn: on, record: record, state: state)
    }

    func testTheComplicationStateIsWrittenToTheAppGroup() throws {
        XCTAssertEqual(ComplicationState.appGroup, "group.com.nofriction.meetings.watch")
        XCTAssertEqual(ComplicationState.url.absoluteString, "nofriction-watch://always-on")
        let suite = "nf-complication-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(ComplicationState.read(defaults), ComplicationState(alwaysOn: false, next: nil))
        let next = WatchTodayNotifier.next([item("a", at: 3600), item("b", at: 600), item("c", at: 300, on: "iphone"),
                                            item("d", at: 200, record: false), item("e", at: 100, state: "recorded")], now: t0)
        XCTAssertEqual(next, t0.addingTimeInterval(600), "the next meeting on the watch, ticked and planned")
        let state = ComplicationState(alwaysOn: true, next: next)
        XCTAssertTrue(state.write(defaults))
        XCTAssertFalse(state.write(defaults), "unchanged: the timelines aren't reloaded")
        XCTAssertEqual(ComplicationState.read(defaults), state)
        XCTAssertTrue(ComplicationState(alwaysOn: false, next: nil).write(defaults))
        XCTAssertEqual(ComplicationState.read(defaults), ComplicationState(alwaysOn: false, next: nil))
        XCTAssertEqual(ComplicationState(alwaysOn: true, next: t0).nextText(timeZone: TimeZone(identifier: "UTC")!)?.hasPrefix("Next "), true)
    }

    /// A-9: the Today page says where each meeting records and why one was missed.
    func testTheTodayPageLines() {
        XCTAssertNil(TodayPageView.line(item("a", at: 0)), "on the watch: the switch says it")
        XCTAssertTrue(TodayPageView.offersSwitch(item("a", at: 0)))
        XCTAssertEqual(TodayPageView.line(item("b", at: 0, on: "iphone")), "Records on iPhone")
        XCTAssertTrue(TodayPageView.offersSwitch(item("b", at: 0, on: "iphone")))
        XCTAssertEqual(TodayPageView.line(item("c", at: 0, on: "mac")), "Records on your Mac")
        XCTAssertFalse(TodayPageView.offersSwitch(item("c", at: 0, on: "mac")))
        XCTAssertEqual(TodayPageView.line(item("d", at: 0, on: "iphone", record: false)), "Not recording")
        var missed = item("e", at: 0, on: "iphone", state: "missed")
        XCTAssertEqual(TodayPageView.line(missed), "Missed")
        missed.reason = "You were recording"
        XCTAssertEqual(TodayPageView.line(missed), "Missed: You were recording")
        XCTAssertFalse(TodayPageView.offersSwitch(missed))
        XCTAssertEqual(TodayPageView.line(item("f", at: 0, state: "recorded")), "Recorded on Apple Watch")
    }

    func testTodayNotificationsAreForMeetingsOnTheWatchNotYetStarted() {
        let items = [item("a", at: 600), item("b", at: 30), item("c", at: 600, on: "iphone"), item("d", at: 600, record: false),
                     item("e", at: 600, state: "recorded")]
        XCTAssertEqual(WatchTodayNotifier.due(items, now: t0).map(\.id), ["a"], "b's start - 1 min has passed")
        XCTAssertEqual(WatchTodayNotifier.started(items, after: t0, upTo: t0.addingTimeInterval(60)).map(\.id), ["b"])
        XCTAssertEqual(WatchTodayNotifier.started(items, after: t0.addingTimeInterval(60), upTo: t0.addingTimeInterval(120)).map(\.id), [])
    }
}
