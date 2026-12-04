import XCTest
@testable import noFriction

/// docs/AUTO_RECORDING.md §13.0: the Swift twins (`TodayPlan`,
/// `ConversationClock`, `QuietHours`) replay every golden fixture the Mac's
/// Rust tests write to NoFrictionTests/TodayFixtures, so the two can't drift.
final class TodayFixtureTests: XCTestCase {
    private func fixture(_ name: String) throws -> Data {
        let bundle = Bundle(for: TodayFixtureTests.self)
        let url = try XCTUnwrap(bundle.url(forResource: name, withExtension: "json", subdirectory: "TodayFixtures")
            ?? bundle.url(forResource: name, withExtension: "json"),
            "\(name).json must be in the test bundle (NoFrictionTests/TodayFixtures, written by the Rust tests)")
        return try Data(contentsOf: url)
    }

    private func cases(_ name: String) throws -> [[String: Any]] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: try fixture(name)) as? [[String: Any]], name)
    }

    private func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let s = try decoder.singleValueContainer().decode(String.self)
            guard let date = Self.date(s) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "date \(s)"))
            }
            return date
        }
        return d
    }

    private func decode<T: Decodable>(_ type: T.Type, _ value: Any?) throws -> T {
        let data = try JSONSerialization.data(withJSONObject: value ?? NSNull(), options: [.fragmentsAllowed])
        return try decoder().decode(T.self, from: data)
    }

    static func date(_ s: String) -> Date? {
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return plain.date(from: s) ?? fractional.date(from: s)
    }

    /// The moment and the fixed offset an RFC 3339 local time was written in.
    static func local(_ s: String) -> (Date, TimeZone)? {
        guard let d = date(s) else { return nil }
        if s.hasSuffix("Z") { return (d, TimeZone(secondsFromGMT: 0)!) }
        let tail = s.suffix(6)
        guard let sign = tail.first, sign == "+" || sign == "-",
              let h = Int(tail.dropFirst().prefix(2)), let m = Int(tail.suffix(2)) else { return nil }
        let secs = (h * 3600 + m * 60) * (sign == "-" ? -1 : 1)
        return (d, TimeZone(secondsFromGMT: secs)!)
    }

    func testEveryFixtureIsReplayed() throws {
        let bundle = Bundle(for: TodayFixtureTests.self)
        let urls = (bundle.urls(forResourcesWithExtension: "json", subdirectory: "TodayFixtures") ?? [])
        let names = Set(urls.map { $0.deletingPathExtension().lastPathComponent })
        XCTAssertEqual(names, ["plan_due", "event_key", "make_plan", "due_action", "advance", "conversation_clock", "quiet_hours", "sync_merge"],
                       "a new fixture needs a replay here")
    }

    func testPlanDue() throws {
        let all = try cases("plan_due")
        XCTAssertFalse(all.isEmpty)
        for c in all {
            let name = c["name"] as? String ?? "?"
            let (now, tz) = try XCTUnwrap(Self.local(c["now_local"] as? String ?? ""), name)
            let trigger = try decode(TodayPlan.Trigger.self, c["trigger"])
            let got = TodayPlan.planDue(lastPlanDay: c["last_plan_day"] as? String, now: now, timeZone: tz, trigger: trigger)
            XCTAssertEqual(got, c["expected"] as? Bool, name)
        }
    }

    func testEventKey() throws {
        for c in try cases("event_key") {
            let start = try XCTUnwrap(Self.date(c["start"] as? String ?? ""))
            let got = TodayPlan.eventKey(externalID: c["external_id"] as? String, eventID: c["event_id"] as! String, start: start)
            XCTAssertEqual(got, c["expected"] as? String, c["name"] as? String ?? "?")
        }
    }

    func testMakePlan() throws {
        let all = try cases("make_plan")
        XCTAssertFalse(all.isEmpty)
        for c in all {
            let name = c["name"] as? String ?? "?"
            let ctx = try decode(TodayPlan.Context.self, c["ctx"])
            let events = try decode([TodayPlan.Event].self, c["events"])
            let past = try decode([TodayPlan.PastRecording].self, c["past"])
            let rules = try decode([TodayPlan.Rule].self, c["rules"])
            let existing = try decode([TodayPlan.Item].self, c["existing"])
            let expected = try decode(TodayPlan.Outcome.self, c["expected"])
            let prefix = c["id_prefix"] as? String ?? "n"
            var n = 0
            let got = TodayPlan.makePlan(events: events, past: past, rules: rules, existing: existing, ctx: ctx) {
                n += 1
                return "\(prefix)\(n)"
            }
            XCTAssertEqual(got.more, expected.more, name)
            XCTAssertEqual(got.items.count, expected.items.count, name)
            for (g, e) in zip(got.items, expected.items) {
                XCTAssertEqual(g, e, "\(name): \(e.title)")
            }
        }
    }

    func testDueAction() throws {
        let all = try cases("due_action")
        XCTAssertFalse(all.isEmpty)
        for c in all {
            let name = c["name"] as? String ?? "?"
            let items = try decode([TodayPlan.Item].self, c["items"])
            let now = try XCTUnwrap(Self.date(c["now"] as? String ?? ""), name)
            let lastTick = (c["last_tick"] as? String).flatMap(Self.date)
            let active = try decode(TodayPlan.ActiveRecording.self, c["active"])
            let device = try XCTUnwrap(TodayPlan.RecordOn(rawValue: c["device"] as? String ?? ""), name)
            let expected = try decode([TodayPlan.DueAction].self, c["expected"])
            XCTAssertEqual(TodayPlan.dueAction(items, now: now, active: active, device: device, lastTick: lastTick), expected, name)
        }
    }

    func testAdvance() throws {
        let all = try cases("advance")
        XCTAssertEqual(all.count, 25)
        for c in all {
            let from = try XCTUnwrap(TodayPlan.ItemState(rawValue: c["from"] as? String ?? ""))
            let to = try XCTUnwrap(TodayPlan.ItemState(rawValue: c["to"] as? String ?? ""))
            let legal = (try? TodayPlan.advance(from, to: to)) != nil
            XCTAssertEqual(legal, c["legal"] as? Bool, "\(from) → \(to)")
        }
    }

    /// Today sync (§9): the merge of two copies of an item, as on the Mac
    func testSyncMerge() throws {
        let all = try XCTUnwrap(JSONSerialization.jsonObject(with: try fixture("sync_merge")) as? [String: Any])
        let merges = try XCTUnwrap(all["merge"] as? [[String: Any]])
        XCTAssertFalse(merges.isEmpty)
        for c in merges {
            let name = c["name"] as? String ?? "?"
            let local = try decode(TodayPlan.Item.self, c["local"])
            let incoming = try decode(TodayPlan.Item.self, c["incoming"])
            let expected = try decode(TodayPlan.Item.self, c["expected"])
            XCTAssertEqual(TodayPlan.mergeSynced(local, incoming, incomingWinsTie: c["incoming_wins_tie"] as? Bool ?? false), expected, name)
        }
        let states = try XCTUnwrap(all["states"] as? [[String: Any]])
        XCTAssertEqual(states.count, 50)
        for c in states {
            let l = try XCTUnwrap(TodayPlan.ItemState(rawValue: c["local"] as? String ?? ""))
            let i = try XCTUnwrap(TodayPlan.ItemState(rawValue: c["incoming"] as? String ?? ""))
            let got = TodayPlan.mergeState(l, i, incomingNewer: c["incoming_newer"] as? Bool ?? false)
            XCTAssertEqual(got.rawValue, c["expected"] as? String, "\(l) + \(i)")
        }
        for c in try XCTUnwrap(all["duplicates"] as? [[String: Any]]) {
            let a = try decode(TodayPlan.Item.self, c["a"]), b = try decode(TodayPlan.Item.self, c["b"])
            XCTAssertEqual(TodayPlan.keepsFirst(a, b), c["keeps_first"] as? Bool, "\(a.syncID) vs \(b.syncID)")
        }
        XCTAssertEqual(TodayPlan.keepFromDay("2026-12-03"), "2026-11-03")
        XCTAssertNil(TodayPlan.keepFromDay("nope"))
    }

    func testConversationClock() throws {
        let all = try cases("conversation_clock")
        XCTAssertFalse(all.isEmpty)
        for c in all {
            let name = c["name"] as? String ?? "?"
            var clock = ConversationClock()
            let ops = try XCTUnwrap(c["ops"] as? [[String: Any]], name)
            let expected = try XCTUnwrap(c["expected"] as? [[[String: Any]]], name)
            XCTAssertEqual(ops.count, expected.count, name)
            for (i, op) in ops.enumerated() {
                let got: [ConversationClock.Event]
                switch op["op"] as? String {
                case "segment":
                    let (at, tz) = try XCTUnwrap(Self.local(op["at"] as? String ?? ""), name)
                    got = clock.segment(at: at, kept: op["kept"] as? Bool ?? false, timeZone: tz)
                case "tick":
                    let (at, tz) = try XCTUnwrap(Self.local(op["at"] as? String ?? ""), name)
                    got = clock.tick(at, timeZone: tz)
                case "set_id":
                    clock.setID(op["id"] as? String ?? "")
                    got = []
                case "yield": got = clock.yieldNow()
                case "pause": got = clock.pause()
                case "stop": got = clock.stop()
                case "resume":
                    clock.resume()
                    got = []
                case let other:
                    XCTFail("\(name): unknown op \(other ?? "nil")")
                    got = []
                }
                XCTAssertEqual(got, try expected[i].map(clockEvent), "\(name), op \(i)")
            }
            let final = try XCTUnwrap(c["expected_final"] as? [String: Any], name)
            XCTAssertEqual(clock.mode.rawValue, final["mode"] as? String, name)
            XCTAssertEqual(clock.lastTick, (final["last_tick"] as? String).flatMap(Self.date), name)
            XCTAssertEqual(clock.state, try clockState(final["state"] as? [String: Any] ?? [:]), name)
        }
    }

    private func clockEvent(_ e: [String: Any]) throws -> ConversationClock.Event {
        switch e["event"] as? String {
        case "opened": return .opened(started: try XCTUnwrap(Self.date(e["started"] as? String ?? "")))
        case "finished":
            return .finished(id: e["id"] as? String, started: try XCTUnwrap(Self.date(e["started"] as? String ?? "")),
                             endedAt: try XCTUnwrap(Self.date(e["ended_at"] as? String ?? "")))
        case "slept": return .slept
        default: throw XCTSkip("unknown clock event \(e)")
        }
    }

    private func clockState(_ s: [String: Any]) throws -> ConversationClock.State {
        if s["state"] as? String == "idle" { return .idle }
        return .open(id: s["id"] as? String, started: try XCTUnwrap(Self.date(s["started"] as? String ?? "")),
                     lastSpeech: try XCTUnwrap(Self.date(s["last_speech"] as? String ?? "")))
    }

    func testQuietHours() throws {
        let all = try cases("quiet_hours")
        XCTAssertFalse(all.isEmpty)
        for c in all {
            let value = c["value"] as? String ?? ""
            let (now, tz) = try XCTUnwrap(Self.local(c["now_local"] as? String ?? ""))
            let got: Any = (try? QuietHours.contains(value, now: now, timeZone: tz)).map { $0 as Any } ?? "invalid"
            if let b = c["expected"] as? Bool {
                XCTAssertEqual(got as? Bool, b, "\(value) at \(c["now_local"] ?? "")")
            } else {
                XCTAssertEqual(got as? String, c["expected"] as? String, "\(value) at \(c["now_local"] ?? "")")
            }
        }
    }
}
