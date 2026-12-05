import SwiftData
import XCTest
@testable import noFriction

/// docs/SYNC.md, iOS side: wire compatibility with the Mac (golden fixtures
/// written by the Rust tests), auth vectors, the shared merge cases, and the
/// engine against an in-memory store, including removals through the purge.
private func fixture(_ name: String) throws -> Data {
    let bundle = Bundle(for: SyncWireTests.self)
    let url = try XCTUnwrap(bundle.url(forResource: name, withExtension: "json")
        ?? bundle.url(forResource: name, withExtension: "json", subdirectory: "SyncFixtures"),
        "\(name).json must be in the test bundle (NoFrictionTests/SyncFixtures, written by the Rust tests)")
    return try Data(contentsOf: url)
}

final class SyncWireTests: XCTestCase {
    static let messages = ["pair", "paired", "hello", "challenge", "auth", "welcome", "pull", "applied", "applied_retry",
                           "applied_want", "want", "blob", "blobs_end", "blobs_end_missing", "batch_screens",
                           "done", "error", "batch_removals", "batch_changes",
                           "hello_today", "welcome_today", "batch_plan", "batch_rule", "recording_started_by"]

    func testGoldenMessagesDecodeAndReencodeByteForByte() throws {
        for name in Self.messages {
            let data = try fixture(name)
            let msg = try SyncMessage.decode(data)
            XCTAssertEqual(String(decoding: msg.encode(), as: UTF8.self), String(decoding: data, as: UTF8.self), name)
        }
    }

    func testGoldenBatchFieldsAreReadRight() throws {
        guard case .batch(let phase, let items, let last, let upto) = try SyncMessage.decode(try fixture("batch_changes")) else {
            return XCTFail("not a batch")
        }
        XCTAssertEqual(phase, .changes)
        XCTAssertTrue(last)
        XCTAssertEqual(upto, 77)
        guard case .recording(let r) = items[0], case .line(let l) = items[2], case .topic(let t) = items[6] else { return XCTFail("order") }
        XCTAssertEqual(r.title, "Lecture — \"Cells\" / 1")
        XCTAssertEqual(r.cal?.location, "Room 4")
        XCTAssertEqual(r.people.first?.role, "organizer")
        XCTAssertEqual(l.text, "Café ünïcödé 日本語 \"quoted\"\ttab")
        XCTAssertEqual(l.src, "screen")
        XCTAssertEqual(t.conf, 875)
    }

    func testGoldenTodayItemsAreReadRight() throws {
        guard case .batch(_, let items, _, let upto) = try SyncMessage.decode(try fixture("batch_plan")) else { return XCTFail("not a batch") }
        XCTAssertEqual(upto, 120)
        guard case .gone(let g) = items[0], case .plan(let a) = items[1], case .plan(let b) = items[2] else { return XCTFail("\(items)") }
        XCTAssertEqual(g.entity, "plan")
        XCTAssertEqual(a.eventKey, "x:EXT-SERIES-1@2026-12-03T17:00Z")
        XCTAssertEqual(a.meetingURL, "https://zoom.us/j/123?pwd=a&b=1")
        XCTAssertEqual([a.recordOn, a.screens, a.state, a.kind], ["mac", "window", "recorded", "meeting"])
        XCTAssertTrue(a.userSet)
        XCTAssertEqual(a.recording, "7c1e1b2a-3f4d-4e5f-8a9b-0c1d2e3f4a5b")
        XCTAssertEqual(a.start, 1_796_317_200_000)
        XCTAssertEqual([b.state, b.reason], ["missed", "busy_user"])
        XCTAssertNil(b.recording)
        XCTAssertNil(b.kind)
        // As this device reads it
        let v = try XCTUnwrap(SyncEngine.planValue(a))
        XCTAssertEqual(v.recordOn, .mac)
        XCTAssertEqual(v.state, .recorded)
        XCTAssertEqual(v.meetingID, "7C1E1B2A-3F4D-4E5F-8A9B-0C1D2E3F4A5B")
        XCTAssertEqual(SyncEngine.planItem(v), .plan(a), "and back, unchanged")

        guard case .batch(_, let rules, _, _) = try SyncMessage.decode(try fixture("batch_rule")),
              case .gone(let rg) = rules[0], case .rule(let series) = rules[1], case .rule(let person) = rules[2], case .rule(let link) = rules[3] else {
            return XCTFail("rules")
        }
        XCTAssertEqual(rg.entity, "rule")
        XCTAssertEqual([series.kind, series.value, series.recordOn], ["series", "EXT-SERIES-1", "mac"])
        XCTAssertEqual([person.kind, person.action, person.recordOn], ["person", "never", "watch"])
        XCTAssertEqual([link.kind, link.value, link.screens], ["call_link", "", "ask"])
        let rv = try XCTUnwrap(SyncEngine.ruleValue(person))
        XCTAssertEqual(SyncEngine.ruleItem(rv), .rule(person))

        guard case .batch(_, let recs, _, _) = try SyncMessage.decode(try fixture("recording_started_by")),
              case .recording(let r1) = recs[0], case .recording(let r2) = recs[1] else { return XCTFail("recordings") }
        XCTAssertEqual(r1.startedBy, "today")
        XCTAssertEqual(r2.startedBy, "always_on")
        XCTAssertNil(r1.opened)
        XCTAssertEqual(r2.opened, 1_796_320_000_000, "opened travels (90 days if unused)")
        guard case .hello(_, _, let caps) = try SyncMessage.decode(try fixture("hello_today")),
              case .welcome(_, _, let macCaps) = try SyncMessage.decode(try fixture("welcome_today")),
              case .hello(_, _, let none) = try SyncMessage.decode(try fixture("hello")) else { return XCTFail("caps") }
        XCTAssertEqual(caps, [SyncWire.capToday])
        XCTAssertEqual(macCaps, [SyncWire.capToday])
        XCTAssertEqual(none, [], "an older device says nothing")
    }

    func testItemKindsFromANewerVersionAreSkipped() throws {
        let raw = #"{"t":"batch","v":1,"phase":"changes","last":true,"items":[{"k":"hologram","id":"x"},{"k":"gone","entity":"mark","id":"a"}]}"#
        guard case .batch(_, let items, _, _) = try SyncMessage.decode(Data(raw.utf8)) else { return XCTFail() }
        XCTAssertEqual(items, [.gone(GoneItem(entity: "mark", id: "a", rec: nil))])
        // A known kind that is malformed still fails the batch
        XCTAssertThrowsError(try SyncMessage.decode(Data(#"{"t":"batch","v":1,"phase":"changes","last":true,"items":[{"k":"plan","sync_id":"x"}]}"#.utf8)))
        // Checked like an edit here
        guard case .batch(_, let plans, _, _) = try SyncMessage.decode(try fixture("batch_plan")), case .plan(let ok) = plans[1] else { return XCTFail() }
        var bads: [PlanSyncItem] = []
        var x = ok; x.syncID = "nope"; bads.append(x)
        x = ok; x.day = "2026-13-40"; bads.append(x)
        x = ok; x.end = x.start; bads.append(x)
        x = ok; x.recordOn = "tv"; bads.append(x)
        x = ok; x.state = "paused"; bads.append(x)
        for bad in bads {
            XCTAssertNil(SyncEngine.planValue(bad), "\(bad)")
        }
    }

    func testVersionAndGarbageAreRefused() {
        XCTAssertThrowsError(try SyncMessage.decode(Data(#"{"t":"done","v":2}"#.utf8))) { XCTAssertEqual($0 as? SyncWireError, .version(2)) }
        XCTAssertThrowsError(try SyncMessage.decode(Data(#"{"t":"nope","v":1}"#.utf8)))
        XCTAssertThrowsError(try SyncMessage.decode(Data("not json".utf8)))
    }

    func testFramingAndBatches() throws {
        let f = SyncMessage.done.frame()
        XCTAssertEqual(Array(f.prefix(4)), [0, 0, 0, UInt8(f.count - 4)])
        XCTAssertEqual(try SyncMessage.decode(f.dropFirst(4)), .done)
        XCTAssertEqual(SyncMessage.batches([]).count, 1)
        let items = (0..<1001).map { SyncItem.gone(GoneItem(entity: "mark", id: "\($0)", rec: nil)) }
        XCTAssertEqual(SyncMessage.batches(items).map(\.count), [500, 500, 1])
    }

    func testGoldenScreenBatch() throws {
        guard case .batch(_, let items, _, let upto) = try SyncMessage.decode(try fixture("batch_screens")) else { return XCTFail() }
        XCTAssertEqual(upto, 91)
        guard case .strike(let st) = items[0], case .gone(let g) = items[1], case .screen(let a) = items[2], case .screen(let b) = items[3] else {
            return XCTFail("\(items)")
        }
        XCTAssertEqual(st.target, "screen")
        XCTAssertEqual(st.count, 2)
        XCTAssertEqual(g.entity, "screen")
        XCTAssertEqual(a.src, "screen")
        XCTAssertEqual(a.end, 1_760_000_065_500)
        XCTAssertEqual(b.src, "photo")
        XCTAssertEqual(b.ext, "png")
        XCTAssertNil(b.end)
    }

    func testBlobsChunkAndReassembleWithChecks() throws {
        var bytes = Data([0xFF, 0xD8, 0xFF])
        bytes.append(Data((0..<(SyncWire.blobChunk * 2 + 17)).map { UInt8($0 % 251) }))
        let item = ScreenItem(id: "a", rec: "r", at: 1, end: nil, src: "photo", ext: "jpg", size: Int64(bytes.count), sha: SyncCrypto.sha256Hex(bytes))
        let chunks = SyncBlob.chunks(id: "a", bytes)
        XCTAssertEqual(chunks.count, 3)
        var asm = SyncBlob.Assembler()
        var out: Data?
        for case .blob(let id, let off, let data, let last) in chunks {
            out = try asm.feed(id: id, off: off, data: data, last: last, expected: item)
        }
        XCTAssertEqual(out, bytes)
        // Out of order, wrong checksum, not an image, unexpected
        var a2 = SyncBlob.Assembler()
        guard case .blob(_, _, let mid, _) = chunks[1] else { return XCTFail() }
        XCTAssertThrowsError(try a2.feed(id: "a", off: 7, data: mid, last: false, expected: item))
        var wrong = item; wrong.sha = String(repeating: "0", count: 64)
        var a3 = SyncBlob.Assembler()
        var threw = false
        for case .blob(let id, let off, let data, let last) in chunks {
            do { _ = try a3.feed(id: id, off: off, data: data, last: last, expected: wrong) } catch { threw = true }
        }
        XCTAssertTrue(threw)
        let text = Data("not an image".utf8)
        var a4 = SyncBlob.Assembler()
        let t = ScreenItem(id: "t", rec: "r", at: 1, end: nil, src: "photo", ext: "jpg", size: Int64(text.count), sha: SyncCrypto.sha256Hex(text))
        XCTAssertThrowsError(try a4.feed(id: "t", off: 0, data: text.base64EncodedString(), last: true, expected: t))
        XCTAssertThrowsError(try a4.feed(id: "u", off: 0, data: bytes.base64EncodedString(), last: true, expected: nil))
        XCTAssertEqual(SyncBlob.imageExt(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0])), "png")
    }

    func testVectorsMatchTheMac() throws {
        let v = try JSONValue.parse(try fixture("vectors"))
        XCTAssertEqual(SyncCrypto.sha256Hex(Data("noFriction screen".utf8)), v["blob_sha"]?.string)
        let secret = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(v["secret"]?.string)))
        let key = SyncCrypto.tokenKey(secret: secret)
        XCTAssertEqual(key.map { String(format: "%02x", $0) }.joined(), v["token_key"]?.string)
        for w in try XCTUnwrap(v["words"]?.array) {
            XCTAssertEqual(SyncCrypto.wordHash(tokenKey: key, try XCTUnwrap(w["word"]?.string)), w["hash"]?.string)
        }
        let np = try XCTUnwrap(Data(base64Encoded: v["nonce_phone"]!.string!)), nm = try XCTUnwrap(Data(base64Encoded: v["nonce_mac"]!.string!))
        XCTAssertEqual(SyncCrypto.macProof(secret: secret, noncePhone: np, nonceMac: nm).base64EncodedString(), v["mac_proof"]?.string)
        XCTAssertEqual(SyncCrypto.phoneProof(secret: secret, nonceMac: nm, noncePhone: np).base64EncodedString(), v["phone_proof"]?.string)
        XCTAssertFalse(SyncCrypto.equal(SyncCrypto.macProof(secret: Data(repeating: 9, count: 32), noncePhone: np, nonceMac: nm),
                                        SyncCrypto.macProof(secret: secret, noncePhone: np, nonceMac: nm)), "a wrong secret fails")
    }

    func testSharedMergeCases() throws {
        let v = try JSONValue.parse(try fixture("vectors"))
        let key = SyncCrypto.tokenKey(secret: Data(base64Encoded: v["secret"]!.string!)!)
        let cases = try XCTUnwrap(JSONValue.parse(try fixture("merge_cases")).array)
        XCTAssertGreaterThan(cases.count, 5)
        for c in cases {
            let name = c["name"]!.string!
            let local = c["local"]!.string!
            let keep = try XCTUnwrap(SyncMerge.parseKeep(c["keep"]!.array!.map { $0.string! }), name)
            let plan = SyncMerge.plan(local: SyncText.tokens(local), keep: keep, tokenKey: key)
            XCTAssertEqual(SyncMerge.apply(plan, toWire: local), c["expected"]?.string, name)
        }
    }

    func testIDsMarkersAndTokens() {
        XCTAssertEqual(SyncIDs.wire("0123456789ABCDEF0123456789abcdef"), "01234567-89ab-cdef-0123-456789abcdef")
        XCTAssertNil(SyncIDs.wire("nope"))
        let id = UUID()
        let local = "one \(RedactionText.markerToken(id)) two"
        let wire = SyncText.toWire(local)
        XCTAssertEqual(wire, "one ⟦stricken:\(id.uuidString.lowercased())⟧ two")
        XCTAssertEqual(SyncText.fromWire(wire), local)
        XCTAssertEqual((local as NSString).length, (wire as NSString).length, "offsets are the same in both forms")
        let toks = SyncText.tokens("a\u{00A0}b  \(wire)")
        XCTAssertEqual(toks.count, 5)
        XCTAssertEqual(SyncCrypto.keepList(tokenKey: Data([1]), wireText: "Zenith Labs").allSatisfy { $0.hasPrefix("w:") && !$0.contains("Zenith") }, true)
    }

    func testPairingLink() throws {
        let fp = String(repeating: "ab", count: 32)
        let link = try XCTUnwrap(PairingLink("nfsync:1?id=7c1e1b2a-3f4d-4e5f-8a9b-0c1d2e3f4a5b&n=Casey%27s%20Mac&fp=\(fp)&h=192.168.1.5%2C10.0.0.2&p=5000&c=ABCDEFGHJK"))
        XCTAssertEqual(link.name, "Casey's Mac")
        XCTAssertEqual(link.hosts, ["192.168.1.5", "10.0.0.2"])
        XCTAssertEqual(link.port, 5000)
        XCTAssertNil(PairingLink("https://example.com"))
        XCTAssertNil(PairingLink("nfsync:1?id=x&fp=\(fp)&p=1&c=A"), "bad id")
        XCTAssertNil(PairingLink("nfsync:1?id=7c1e1b2a-3f4d-4e5f-8a9b-0c1d2e3f4a5b&fp=short&p=1&c=A"), "bad fingerprint")
    }
}

@MainActor
final class SyncEngineTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext { container.mainContext }
    private var dir: URL!
    private let key = SyncCrypto.tokenKey(secret: Data((0..<32).map { UInt8($0) }))
    private let macID = "00000000-0000-4000-8000-0000000000ee"

    override func setUp() async throws {
        container = try ModelContainer(for: Schema(Storage.modelTypes), configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        dir = FileManager.default.temporaryDirectory.appending(path: "nf-sync-\(UUID().uuidString)")
        SyncLedger.directory = dir
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
        container = nil
    }

    private var engine: SyncEngine { SyncEngine(context: context, tokenKey: key) }
    private func newState() -> SyncMacState {
        SyncMacState(macID: macID, name: "Mac", fingerprint: String(repeating: "0", count: 64), hosts: [], port: 1)
    }

    private func recording(_ title: String = "Board", lines: [String] = []) -> Meeting {
        let m = Meeting(title: title, startedAt: Date(timeIntervalSince1970: 1_760_000_000))
        context.insert(m)
        for (i, t) in lines.enumerated() {
            let s = Segment(text: t, start: m.startedAt.addingTimeInterval(Double(i) * 5), duration: 3)
            context.insert(s)
            s.meeting = m
        }
        try? context.save()
        return m
    }

    private func sent(_ state: inout SyncMacState) {
        let e = engine
        e.assignLineIDs()
        let all = e.removals(for: state) + e.changes(for: state)
        e.confirmSent(all, retry: [], state: &state)
    }

    func testNewThingsGoOnceAndATitleChangeGoesAgain() {
        var state = newState()
        let m = recording(lines: ["We acquire Zenith Labs next quarter"])
        engine.assignLineIDs()
        let first = engine.changes(for: state)
        XCTAssertEqual(first.map(\.order), [3, 4])
        engine.confirmSent(first, retry: [], state: &state)
        XCTAssertTrue(engine.changes(for: state).isEmpty)
        XCTAssertTrue(engine.removals(for: state).isEmpty)
        m.title = "Board, renamed"
        let again = engine.changes(for: state)
        XCTAssertEqual(again.count, 1)
        guard case .recording(let r) = again[0] else { return XCTFail() }
        XCTAssertEqual(r.title, "Board, renamed")
        // A retried id stays unsent
        engine.confirmSent(again, retry: [r.id], state: &state)
        XCTAssertEqual(engine.changes(for: state).count, 1)
    }

    func testALocalStrikeTravelsAsMarkerAndKeepListNeverTheWords() async throws {
        var state = newState()
        let m = recording(lines: ["We acquire Zenith Labs next quarter"])
        sent(&state)
        let seg = m.segments[0]
        try await RedactionEngine.strike(.words(seg, 2...3), reason: "privileged", meeting: m, context: context)
        let removals = engine.removals(for: state)
        XCTAssertEqual(removals.map(\.order), [0, 1])
        guard case .strike(let s) = removals[0], case .edit(let e) = removals[1] else { return XCTFail() }
        XCTAssertEqual(s.reason, "privileged")
        XCTAssertEqual(s.line, seg.syncID.map(SyncIDs.wire))
        XCTAssertEqual(e.keep.count, 5)
        XCTAssertEqual(e.keep[2], "m:\(s.id)")
        let bytes = String(decoding: SyncMessage.batch(phase: .removals, items: removals, last: true, upto: nil).encode(), as: UTF8.self)
        XCTAssertFalse(bytes.contains("Zenith"), "struck words never travel")
        engine.confirmSent(removals, retry: [], state: &state)
        XCTAssertTrue(engine.removals(for: state).isEmpty)
    }

    func testAMacStrikeIsAppliedThroughThePurge() async throws {
        var state = newState()
        let m = recording(lines: ["We acquire Zenith Labs next quarter"])
        m.aiNotes = "**Summary**\nPlan: acquire Zenith Labs."
        let ai = MeetingTopic(label: "Zenith deal", confidence: 0.8, source: .ai)
        let mine = MeetingTopic(label: "Acquisitions", confidence: 1, source: .user)
        context.insert(ai); ai.meeting = m
        context.insert(mine); mine.meeting = m
        try context.save()
        sent(&state)
        let seg = m.segments[0]
        let lineID = SyncIDs.wire(seg.syncID!)
        let marker = "00000000-0000-4000-8000-0000000000a1"
        let macText = "We acquire ⟦stricken:\(marker)⟧ next quarter"
        let items: [SyncItem] = [
            .strike(StrikeItem(id: marker, rec: SyncIDs.wire(m.id), target: "words", from: nil, to: nil, created: 1, reason: "legal", line: lineID)),
            .edit(EditItem(id: lineID, rec: SyncIDs.wire(m.id), keep: SyncCrypto.keepList(tokenKey: key, wireText: macText))),
        ]
        let report = await engine.apply(items, state: &state)
        XCTAssertEqual(report.applied, 2, "\(report)")
        XCTAssertEqual(SyncText.toWire(seg.text), macText)
        XCTAssertFalse(m.aiNotes!.contains("Zenith"))
        XCTAssertTrue(m.aiNotesStale)
        XCTAssertEqual(m.topics.map(\.label), ["Acquisitions"], "AI topics go, the user's stay")
        XCTAssertEqual(m.redaction(id: UUID(uuidString: marker)!)?.reason, "legal")
        // Not sent back (only the AI topic the purge removed here, which the
        // Mac's own purge removed too), and the notes count as in step
        let back = engine.removals(for: state)
        XCTAssertEqual(back, [.gone(GoneItem(entity: "topic", id: SyncIDs.wire(ai.id), rec: SyncIDs.wire(m.id)))])
        XCTAssertFalse(engine.changes(for: state).contains { if case .notes = $0 { return true }; return false })
        // Applying it again changes nothing
        let again = await engine.apply([items[1]], state: &state)
        XCTAssertEqual(again.applied, 0)
    }

    func testGonesRemoveForGoodAndLateCopiesAreRefused() async throws {
        var state = newState()
        let m = recording(lines: ["first line", "second line"])
        sent(&state)
        let rec = SyncIDs.wire(m.id)
        let second = SyncIDs.wire(m.orderedSegments[1].syncID!)
        var r = await engine.apply([.gone(GoneItem(entity: "line", id: second, rec: rec))], state: &state)
        XCTAssertEqual(r.applied, 1)
        XCTAssertEqual(m.segments.map(\.text), ["first line"])
        r = await engine.apply([.line(LineItem(id: second, rec: rec, text: "second line", at: 1, dur: nil, speaker: nil, src: nil))], state: &state)
        XCTAssertEqual(m.segments.count, 1, "a deleted line is never re-imported")

        r = await engine.apply([.gone(GoneItem(entity: "recording", id: rec, rec: nil))], state: &state)
        XCTAssertEqual(r.applied, 1)
        XCTAssertTrue(try context.fetch(FetchDescriptor<Meeting>()).isEmpty)
        let late = RecordingItem(id: rec, title: "Back?", started: 1, ended: nil, kind: "meeting", notebook: nil, planned: nil, cal: nil, people: [], modified: .max)
        _ = await engine.apply([.recording(late)], state: &state)
        XCTAssertTrue(try context.fetch(FetchDescriptor<Meeting>()).isEmpty, "deletions win")
    }

    func testLocalDeletionsBecomeGones() throws {
        var state = newState()
        let m = recording(lines: ["keep me", "drop me"])
        let k = MomentMarker(at: m.startedAt, kind: .question)
        context.insert(k); k.meeting = m
        try context.save()
        sent(&state)
        let dropped = SyncIDs.wire(m.orderedSegments[1].syncID!)
        context.delete(m.orderedSegments[1])
        context.delete(k)
        try context.save()
        let gones = engine.removals(for: state).compactMap { item -> String? in
            if case .gone(let g) = item { return "\(g.entity):\(g.id)" }
            return nil
        }
        XCTAssertEqual(Set(gones), ["line:\(dropped)", "mark:\(SyncIDs.wire(k.id))"])
        let all = engine.removals(for: state)
        engine.confirmSent(all, retry: [], state: &state)
        context.delete(m)
        try context.save()
        XCTAssertEqual(engine.removals(for: state), [.gone(GoneItem(entity: "recording", id: SyncIDs.wire(m.id), rec: nil))])
    }

    func testMacRecordsArriveAndLastWriterRules() async throws {
        var state = newState()
        let rec = "7c1e1b2a-3f4d-4e5f-8a9b-0c1d2e3f4a5b"
        let item = RecordingItem(id: rec, title: "Lecture 1", started: 1_760_000_000_000, ended: 1_760_000_600_000, kind: "class",
                                 notebook: "BIO 101", planned: 50, cal: SyncCalendar(event: "evt", location: "Room 4"),
                                 people: [SyncPerson(email: "ana@example.com", name: "Ana", role: "organizer")], modified: 10)
        let r = await engine.apply([
            .recording(item),
            .line(LineItem(id: "00000000-0000-4000-8000-000000000014", rec: rec, text: "Cells divide", at: 1_760_000_001_000, dur: nil, speaker: nil, src: "screen")),
            .notes(NotesItem(rec: rec, md: "**Summary**\nCells.", made: 1_760_000_700_000, stale: false, modified: 11)),
            .mark(MarkItem(id: "00000000-0000-4000-8000-000000000015", rec: rec, at: 1_760_000_100_000, kind: "test", note: "exam", created: 1, modified: 2)),
            .ref(RefItem(id: "00000000-0000-4000-8000-000000000016", rec: rec, url: "https://example.com", title: "Syllabus", note: nil, created: 1, modified: 2)),
            .ref(RefItem(id: "00000000-0000-4000-8000-000000000017", rec: rec, url: "javascript:x", title: nil, note: nil, created: 1, modified: 2)),
            .topic(TopicItem(id: "00000000-0000-4000-8000-000000000018", rec: rec, label: "Mitosis", key: "mitosis", conf: 900, source: "user", created: 1)),
        ], state: &state)
        XCTAssertEqual(r.applied, 6, "\(r)")
        let m = try XCTUnwrap(try context.fetch(FetchDescriptor<Meeting>()).first)
        XCTAssertEqual(m.kind, .class)
        XCTAssertEqual(m.courseName, "BIO 101")
        XCTAssertEqual(m.location, "Room 4")
        XCTAssertEqual(m.people.first?.person.email, "ana@example.com")
        XCTAssertEqual(m.segments.first?.source, Snapshot.Source.screen)
        XCTAssertEqual(m.aiNotes, "**Summary**\nCells.")
        XCTAssertEqual(m.markers.first?.note, "exam")
        XCTAssertEqual(m.references.count, 1)
        XCTAssertTrue(engine.changes(for: state).isEmpty, "nothing echoes back")

        // Unchanged here: the Mac's newer title applies
        var newer = item; newer.title = "Lecture 1 (Mac)"; newer.modified = 20
        _ = await engine.apply([.recording(newer)], state: &state)
        XCTAssertEqual(m.title, "Lecture 1 (Mac)")
        // Changed here too since the last sync: the iPhone's version wins
        m.title = "Mine"
        var other = item; other.title = "Theirs"; other.modified = 30
        _ = await engine.apply([.recording(other)], state: &state)
        XCTAssertEqual(m.title, "Mine")
    }

    // MARK: Today's plan and rules (docs/AUTO_RECORDING.md §9)

    private var today: String { TodayPlan.localDay(.now) }

    private func planValue(_ n: Int, key: String, modified: TimeInterval, userSet: Bool = false) -> TodayPlan.Item {
        TodayPlan.Item(id: "local-\(n)", syncID: String(format: "00000000-0000-4000-8000-0000000000%02x", n), day: today, eventKey: key,
                       eventID: "EV-\(n)", title: "Design review", startAt: Date(timeIntervalSince1970: 1_796_317_200),
                       endAt: Date(timeIntervalSince1970: 1_796_320_800), meetingURL: "https://zoom.us/j/1", record: true,
                       recordOn: .iphone, screens: .none, why: .callLink, userSet: userSet, recordingKind: "meeting", notebook: nil,
                       state: .planned, reason: nil, meetingID: nil, modifiedAt: Date(timeIntervalSince1970: modified))
    }

    private func plans() -> [PlanItem] { ((try? context.fetch(FetchDescriptor<PlanItem>())) ?? []).sorted { $0.syncID < $1.syncID } }

    private func wire(_ v: TodayPlan.Item) -> PlanSyncItem {
        guard case .plan(let x) = SyncEngine.planItem(v)! else { fatalError() }
        return x
    }

    func testTodayItemsGoOnlyToAMacThatSyncsThem() throws {
        var state = newState()
        context.insert(PlanItem(planValue(1, key: "x:A@1", modified: 1_796_300_000)))
        context.insert(TodayRule(TodayPlan.Rule(id: "r", syncID: UUID().uuidString, kind: .callLink, value: "", label: "Meetings with a call link",
                                                action: .always, recordOn: .iphone, screens: .none, createdAt: .now, modifiedAt: .now)))
        try context.save()
        XCTAssertFalse(engine.changes(for: state).contains { if case .plan = $0 { return true }; return false }, "an older Mac fails a batch with them")
        state.todaySync = true
        let out = engine.changes(for: state)
        XCTAssertEqual(out.map(\.order), [10, 11])
        engine.confirmSent(out, retry: [], state: &state)
        XCTAssertTrue(engine.changes(for: state).isEmpty)
        // Deleted here (a pruned day, a deleted rule): gones
        for p in plans() { context.delete(p) }
        try context.save()
        XCTAssertEqual(engine.removals(for: state), [.gone(GoneItem(entity: "plan", id: "00000000-0000-4000-8000-000000000001", rec: nil))])
    }

    func testMacPlanItemsMergeForwardAndKeepOnePerMeeting() async throws {
        var state = newState()
        state.todaySync = true
        // A new item from the Mac: stored with its own id, nothing echoes back
        let macItem = planValue(2, key: "x:B@1", modified: 1_796_300_000)
        var r = await engine.apply([.plan(wire(macItem))], state: &state)
        XCTAssertEqual(r.applied, 1, "\(r)")
        XCTAssertEqual(plans().first?.eventID, nil, "the calendar's event id is this device's own")
        XCTAssertTrue(engine.changes(for: state).isEmpty)
        // A newer copy that says planned never moves a recording item back
        let row = try XCTUnwrap(plans().first)
        row.state = TodayPlan.ItemState.recording.rawValue
        row.modifiedAt = Date(timeIntervalSince1970: 1_796_300_010)
        try context.save()
        var newer = macItem
        newer.screens = .ask
        newer.modifiedAt = Date(timeIntervalSince1970: 1_796_300_100)
        _ = await engine.apply([.plan(wire(newer))], state: &state)
        XCTAssertEqual(row.itemState, .recording)
        XCTAssertEqual(row.screens, "ask")
        // …and the Mac is told the state it missed
        XCTAssertEqual(engine.changes(for: state).compactMap { if case .plan(let x) = $0 { return x.state }; return nil }, ["recording"])
        // A tie goes to the iPhone's copy
        var tie = newer
        tie.record = false
        tie.modifiedAt = row.modifiedAt
        _ = await engine.apply([.plan(wire(tie))], state: &state)
        XCTAssertTrue(row.record)

        // Two items for one meeting: the one set by hand stays, the other is a gone
        let mine = planValue(3, key: "x:C@1", modified: 1_796_300_000, userSet: true)
        context.insert(PlanItem(mine))
        try context.save()
        let theirs = planValue(4, key: "x:C@1", modified: 1_796_300_500)
        r = await engine.apply([.plan(wire(theirs))], state: &state)
        XCTAssertEqual(plans().filter { $0.eventKey == "x:C@1" }.map(\.syncID), [mine.syncID])
        XCTAssertTrue(engine.removals(for: state).contains(.gone(GoneItem(entity: "plan", id: wire(theirs).syncID, rec: nil))))
        _ = await engine.apply([.plan(wire(theirs))], state: &state)
        XCTAssertEqual(plans().filter { $0.eventKey == "x:C@1" }.count, 1, "a late copy never comes back")
        // The Mac's was set by hand: ours goes, the event id stays with the meeting
        let ours = planValue(5, key: "x:D@1", modified: 1_796_300_900)
        context.insert(PlanItem(ours))
        try context.save()
        var macHand = planValue(6, key: "x:D@1", modified: 1_796_300_000, userSet: true)
        macHand.recordOn = .mac
        _ = await engine.apply([.plan(wire(macHand))], state: &state)
        let kept = plans().filter { $0.eventKey == "x:D@1" }
        XCTAssertEqual(kept.map(\.syncID), [wire(macHand).syncID])
        XCTAssertEqual(kept.first?.eventID, "EV-5")
        XCTAssertEqual(kept.first?.recordOn, "mac")

        // Gones from the Mac remove the item and the rule
        _ = await engine.apply([.gone(GoneItem(entity: "plan", id: wire(macHand).syncID, rec: nil))], state: &state)
        XCTAssertTrue(plans().filter { $0.eventKey == "x:D@1" }.isEmpty)
        // An item older than 30 days isn't taken in
        var stale = planValue(7, key: "x:E@1", modified: 1)
        stale.day = "2000-01-01"
        _ = await engine.apply([.plan(wire(stale))], state: &state)
        XCTAssertFalse(plans().contains { $0.eventKey == "x:E@1" })
    }

    func testMacRulesMergeByModAndWhoStartedTravels() async throws {
        var state = newState()
        state.todaySync = true
        let rule = RuleSyncItem(syncID: "00000000-0000-4000-8000-0000000000d1", kind: "series", value: "EXT-1", label: "Design review",
                                action: "always", recordOn: "mac", screens: "window", modified: 1_796_300_000_000)
        _ = await engine.apply([.rule(rule)], state: &state)
        let rows = try context.fetch(FetchDescriptor<TodayRule>())
        XCTAssertEqual(rows.map(\.recordOn), ["mac"])
        var older = rule; older.action = "never"; older.modified -= 1
        _ = await engine.apply([.rule(older)], state: &state)
        XCTAssertEqual(rows.first?.action, "always")
        var newer = rule; newer.action = "never"; newer.modified += 1
        _ = await engine.apply([.rule(newer)], state: &state)
        XCTAssertEqual(rows.first?.action, "never")
        XCTAssertTrue(engine.changes(for: state).isEmpty, "nothing echoes back")
        _ = await engine.apply([.gone(GoneItem(entity: "rule", id: rule.syncID, rec: nil))], state: &state)
        XCTAssertTrue(try context.fetch(FetchDescriptor<TodayRule>()).isEmpty)

        // Who started a recording travels both ways
        let m = recording()
        m.startedBy = Meeting.StartedBy.alwaysOn
        try context.save()
        guard case .recording(let out) = engine.recordingItem(m, modified: 1) else { return XCTFail() }
        XCTAssertEqual(out.startedBy, "always_on")
        XCTAssertNil(out.opened)
        m.openedAt = Date(timeIntervalSince1970: 1_796_320_000)
        guard case .recording(let opened) = engine.recordingItem(m, modified: 1) else { return XCTFail() }
        XCTAssertEqual(opened.opened, 1_796_320_000_000, "opened on this iPhone goes to the Mac")
        let rec = "7c1e1b2a-3f4d-4e5f-8a9b-0c1d2e3f4a5b"
        let item = RecordingItem(id: rec, title: "Design review", started: 1, ended: nil, kind: "meeting", notebook: nil, planned: nil,
                                 cal: nil, people: [], modified: 2, startedBy: "today")
        _ = await engine.apply([.recording(item)], state: &state)
        let got = try XCTUnwrap(try context.fetch(FetchDescriptor<Meeting>()).first { SyncIDs.wire($0.id) == rec })
        XCTAssertEqual(got.startedBy, "today")
    }
}

@MainActor
final class SyncScreenTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext { container.mainContext }
    private var dir: URL!
    private var files: [URL] = []
    private let key = SyncCrypto.tokenKey(secret: Data((0..<32).map { UInt8($0) }))

    override func setUp() async throws {
        container = try ModelContainer(for: Schema(Storage.modelTypes), configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        dir = FileManager.default.temporaryDirectory.appending(path: "nf-sync-\(UUID().uuidString)")
        SyncLedger.directory = dir
        try FileManager.default.createDirectory(at: Storage.snapshots, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for f in files { try? FileManager.default.removeItem(at: f) }
        try? FileManager.default.removeItem(at: dir)
        container = nil
    }

    private var engine: SyncEngine { SyncEngine(context: context, tokenKey: key) }
    private func newState() -> SyncMacState {
        SyncMacState(macID: "00000000-0000-4000-8000-0000000000ee", name: "Mac", fingerprint: String(repeating: "0", count: 64), hosts: [], port: 1)
    }

    static func jpeg(_ white: CGFloat) -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).jpegData(withCompressionQuality: 0.8) { ctx in
            UIColor(white: white, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
    }

    private func snapshot(in m: Meeting, at: Date, screen: Bool, data: Data) throws -> Snapshot {
        let name = "test-\(UUID().uuidString).jpg"
        let url = Storage.snapshots.appending(path: name)
        try data.write(to: url)
        files.append(url)
        let s = Snapshot(fileName: name, takenAt: at)
        s.source = screen ? Snapshot.Source.screen : nil
        context.insert(s)
        s.meeting = m
        try context.save()
        return s
    }

    func testPhotosAndScreensGoOutWithSourceTimeAndChecksum() async throws {
        var state = newState()
        let m = Meeting(title: "R", startedAt: Date(timeIntervalSince1970: 1_760_000_000))
        context.insert(m)
        let photo = Self.jpeg(0.2), screen = Self.jpeg(0.8)
        _ = try snapshot(in: m, at: m.startedAt.addingTimeInterval(30), screen: false, data: photo)
        let sc = try snapshot(in: m, at: m.startedAt.addingTimeInterval(60), screen: true, data: screen)
        engine.assignLineIDs()
        let items = engine.changes(for: state).compactMap { item -> ScreenItem? in if case .screen(let x) = item { return x }; return nil }
        XCTAssertEqual(items.map(\.src), ["photo", "screen"])
        XCTAssertEqual(items.map(\.at), [1_760_000_030_000, 1_760_000_060_000])
        XCTAssertEqual(items[1].sha, SyncCrypto.sha256Hex(screen))
        XCTAssertEqual(engine.screenFile(items[1].id), screen)
        engine.confirmSent(engine.changes(for: state), retry: [], state: &state)
        XCTAssertTrue(engine.changes(for: state).isEmpty)

        // Struck here: a screen strike record and a gone
        let before = sc.syncID.map(SyncIDs.wire)!
        try await RedactionEngine.strike(.screens([sc]), reason: nil, meeting: m, context: context)
        let removals = engine.removals(for: state)
        XCTAssertTrue(removals.contains { if case .strike(let s) = $0 { return s.target == "screen" && s.count == 1 }; return false })
        XCTAssertTrue(removals.contains(.gone(GoneItem(entity: "screen", id: before, rec: SyncIDs.wire(m.id)))))
    }

    func testMacScreensArriveAtTheirMomentAndAStrikeRemovesThem() async throws {
        var state = newState()
        let m = Meeting(title: "Mac recording", startedAt: Date(timeIntervalSince1970: 1_760_000_000))
        context.insert(m)
        try context.save()
        let bytes = Self.jpeg(0.5)
        let item = ScreenItem(id: "00000000-0000-4000-8000-000000000071", rec: SyncIDs.wire(m.id), at: 1_760_000_045_000, end: 1_760_000_050_000,
                              src: "screen", ext: "jpg", size: Int64(bytes.count), sha: SyncCrypto.sha256Hex(bytes))
        let report = await engine.apply([.screen(item)], state: &state)
        XCTAssertEqual(report.want, [item])
        XCTAssertTrue(try engine.addScreen(item, data: bytes, state: &state))
        let snap = try XCTUnwrap(m.snapshots.first)
        files.append(snap.fileURL)
        XCTAssertTrue(snap.isScreen)
        XCTAssertEqual(snap.takenAt, Date(timeIntervalSince1970: 1_760_000_045))
        XCTAssertEqual(try Data(contentsOf: snap.fileURL), bytes)
        XCTAssertFalse(engine.changes(for: state).contains { if case .screen = $0 { return true }; return false }, "not sent back")
        let again = await engine.apply([.screen(item)], state: &state)
        XCTAssertTrue(again.want.isEmpty)

        // The Mac struck it: marker record + gone through the screen purge
        let url = snap.fileURL
        let r = await engine.apply([
            .strike(StrikeItem(id: "00000000-0000-4000-8000-000000000072", rec: SyncIDs.wire(m.id), target: "screen", from: item.at, to: item.at,
                               created: 1, reason: "private", line: nil, count: 1)),
            .gone(GoneItem(entity: "screen", id: item.id, rec: SyncIDs.wire(m.id))),
        ], state: &state)
        XCTAssertEqual(r.applied, 2, "\(r)")
        XCTAssertTrue(m.snapshots.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
        XCTAssertEqual(m.screenStrikes.first?.reason, "private")
        XCTAssertEqual(m.screenStrikes.first?.coveredFrom, Date(timeIntervalSince1970: 1_760_000_045))
        let late = await engine.apply([.screen(item)], state: &state)
        XCTAssertTrue(late.want.isEmpty, "a deleted screen never comes back")
    }
}
