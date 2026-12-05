//! Today's tests (docs/AUTO_RECORDING.md §13.0): the pure logic, the golden
//! fixtures the iPhone's twin replays, the storage guards and the monitor
//! against a fake app.

use super::live::{Host, Monitor};
use super::*;
use crate::always_on::{ClockEvent, ConversationClock};
use crate::recording_state::{Active, StartError};
use crate::timed_recording::StartPlan;
use async_trait::async_trait;
use parking_lot::Mutex;
use serde_json::json;
use sqlx::{Pool, Sqlite};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};

// ═══════════════════════════════════════════════════════════════════════════
// Helpers
// ═══════════════════════════════════════════════════════════════════════════

fn t(s: &str) -> DateTime<Utc> {
    DateTime::parse_from_rfc3339(s).unwrap().with_timezone(&Utc)
}

fn lt(s: &str) -> DateTime<FixedOffset> {
    DateTime::parse_from_rfc3339(s).unwrap()
}

/// 2026-12-03 in California (PST, -08:00)
fn ctx(now: &str) -> PlanContext {
    PlanContext {
        day: "2026-12-03".into(),
        day_start: lt("2026-12-03T00:00:00-08:00"),
        day_end: lt("2026-12-04T00:00:00-08:00"),
        now: t(now),
        device: RecordOn::Mac,
        paired: false,
        screens_link: Screens::Window,
        screens_other: Screens::None,
    }
}

fn ev(id: &str, title: &str, start: &str, end: &str) -> PlanEvent {
    PlanEvent {
        event_id: format!("EV-{}", id),
        external_id: Some(format!("EXT-{}", id)),
        title: title.into(),
        start: t(start),
        end: t(end),
        all_day: false,
        meeting_url: None,
        self_status: None,
        attendees: Vec::new(),
    }
}

fn with_link(mut e: PlanEvent) -> PlanEvent {
    e.meeting_url = Some("https://acme.zoom.us/j/123".into());
    e
}

fn with_attendee(mut e: PlanEvent, email: &str, name: &str) -> PlanEvent {
    e.attendees.push(Attendee {
        email: email.into(),
        name: Some(name.into()),
    });
    e
}

fn past(
    event_id: Option<&str>,
    title: &str,
    at: &str,
    kind: &str,
    notebook: Option<&str>,
) -> PastRecording {
    PastRecording {
        calendar_event_id: event_id.map(str::to_string),
        title: title.into(),
        started_at: t(at),
        recording_kind: Some(kind.into()),
        notebook: notebook.map(str::to_string),
    }
}

fn rule(id: &str, kind: RuleKind, value: &str, action: RuleAction, screens: Screens) -> Rule {
    Rule {
        id: id.into(),
        sync_id: format!("rs-{}", id),
        kind,
        value: value.into(),
        label: "label".into(),
        action,
        record_on: RecordOn::Mac,
        screens,
        created_at: t("2026-11-01T10:00:00Z"),
        modified_at: t("2026-11-01T10:00:00Z"),
    }
}

fn ids() -> impl FnMut() -> String {
    let mut n = 0;
    move || {
        n += 1;
        format!("n{}", n)
    }
}

fn plan(c: &MakePlanCase) -> PlanOutcome {
    make_plan(
        &c.events,
        &c.past,
        &c.rules,
        &c.existing,
        &c.ctx,
        &mut ids(),
    )
}

fn by_title<'a>(o: &'a PlanOutcome, title: &str) -> &'a PlanItem {
    o.items
        .iter()
        .find(|i| i.title == title)
        .unwrap_or_else(|| panic!("no item {}", title))
}

// ═══════════════════════════════════════════════════════════════════════════
// plan_due
// ═══════════════════════════════════════════════════════════════════════════

#[derive(Serialize)]
struct PlanDueCase {
    name: &'static str,
    last_plan_day: Option<&'static str>,
    now_local: DateTime<FixedOffset>,
    trigger: Trigger,
    expected: bool,
}

fn tick(woke: bool, active: bool) -> Trigger {
    Trigger::Tick { woke, active }
}

fn plan_due_cases() -> Vec<PlanDueCase> {
    let c = |name, last, now: &str, trigger, expected| PlanDueCase {
        name,
        last_plan_day: last,
        now_local: lt(now),
        trigger,
        expected,
    };
    vec![
        c(
            "launch on a new day",
            Some("2026-12-02"),
            "2026-12-03T09:00:00-08:00",
            Trigger::Launch,
            true,
        ),
        c(
            "first launch ever",
            None,
            "2026-12-03T09:00:00-08:00",
            Trigger::Launch,
            true,
        ),
        c(
            "launch the same day again",
            Some("2026-12-03"),
            "2026-12-03T15:00:00-08:00",
            Trigger::Launch,
            false,
        ),
        c(
            "window to the front on a new day",
            Some("2026-12-02"),
            "2026-12-03T08:00:00-08:00",
            Trigger::Front,
            true,
        ),
        c(
            "front the same day",
            Some("2026-12-03"),
            "2026-12-03T08:00:00-08:00",
            Trigger::Front,
            false,
        ),
        c(
            "launch at 1 AM",
            Some("2026-12-02"),
            "2026-12-03T01:00:00-08:00",
            Trigger::Launch,
            true,
        ),
        c(
            "then the 4 AM tick the same day",
            Some("2026-12-03"),
            "2026-12-03T04:00:00-08:00",
            tick(false, true),
            false,
        ),
        c(
            "running across midnight: 12:30 AM tick",
            Some("2026-12-03"),
            "2026-12-04T00:30:00-08:00",
            tick(false, true),
            false,
        ),
        c(
            "running: 3:59 AM activity",
            Some("2026-12-03"),
            "2026-12-04T03:59:00-08:00",
            tick(false, true),
            false,
        ),
        c(
            "running: 4 AM activity",
            Some("2026-12-03"),
            "2026-12-04T04:00:00-08:00",
            tick(false, true),
            true,
        ),
        c(
            "running: 4 AM wake",
            Some("2026-12-03"),
            "2026-12-04T04:00:05-08:00",
            tick(true, false),
            true,
        ),
        c(
            "running: 4 AM, asleep and idle",
            Some("2026-12-03"),
            "2026-12-04T04:00:05-08:00",
            tick(false, false),
            false,
        ),
        c(
            "running for several days",
            Some("2026-12-01"),
            "2026-12-04T09:00:00-08:00",
            tick(false, true),
            true,
        ),
        c(
            "DST starts: first activity after 4 AM",
            Some("2026-03-07"),
            "2026-03-08T04:00:00-07:00",
            tick(false, true),
            true,
        ),
        c(
            "DST starts: late that night",
            Some("2026-03-08"),
            "2026-03-08T23:30:00-07:00",
            tick(false, true),
            false,
        ),
        c(
            "DST ends: the second 1:30 AM",
            Some("2026-11-01"),
            "2026-11-01T01:30:00-08:00",
            Trigger::Front,
            false,
        ),
        c(
            "flew to Tokyo: a new local day",
            Some("2026-12-03"),
            "2026-12-04T01:00:00+09:00",
            Trigger::Launch,
            true,
        ),
        c(
            "flew to Hawaii: still the same day",
            Some("2026-12-03"),
            "2026-12-03T22:00:00-10:00",
            Trigger::Front,
            false,
        ),
        c(
            "clock moved back: last day in the future",
            Some("2026-12-05"),
            "2026-12-04T09:00:00-08:00",
            Trigger::Launch,
            true,
        ),
        c(
            "iOS refresh at 4 AM",
            Some("2026-12-03"),
            "2026-12-04T04:00:00-08:00",
            Trigger::Refresh,
            true,
        ),
        c(
            "iOS refresh early",
            Some("2026-12-03"),
            "2026-12-04T03:00:00-08:00",
            Trigger::Refresh,
            false,
        ),
    ]
}

#[test]
fn plan_due_once_a_day() {
    for c in plan_due_cases() {
        assert_eq!(
            plan_due(c.last_plan_day, c.now_local, c.trigger),
            c.expected,
            "{}",
            c.name
        );
    }
}

// ═══════════════════════════════════════════════════════════════════════════
// event_key
// ═══════════════════════════════════════════════════════════════════════════

#[derive(Serialize)]
struct EventKeyCase {
    name: &'static str,
    external_id: Option<&'static str>,
    event_id: &'static str,
    start: DateTime<Utc>,
    expected: String,
}

fn event_key_cases() -> Vec<EventKeyCase> {
    vec![
        EventKeyCase {
            name: "external id",
            external_id: Some("040000008200E0"),
            event_id: "A1:B2",
            start: t("2026-12-03T17:00:42Z"),
            expected: "x:040000008200E0@2026-12-03T17:00Z".into(),
        },
        EventKeyCase {
            name: "no external id",
            external_id: None,
            event_id: "A1:B2",
            start: t("2026-12-03T09:30:00-08:00"),
            expected: "l:A1:B2@2026-12-03T17:30Z".into(),
        },
        EventKeyCase {
            name: "blank external id",
            external_id: Some("  "),
            event_id: "A1",
            start: t("2026-12-03T17:00:00Z"),
            expected: "l:A1@2026-12-03T17:00Z".into(),
        },
    ]
}

#[test]
fn event_keys() {
    for c in event_key_cases() {
        assert_eq!(
            event_key(c.external_id, c.event_id, c.start),
            c.expected,
            "{}",
            c.name
        );
    }
}

// ═══════════════════════════════════════════════════════════════════════════
// make_plan
// ═══════════════════════════════════════════════════════════════════════════

#[derive(Serialize)]
struct MakePlanCase {
    name: &'static str,
    ctx: PlanContext,
    events: Vec<PlanEvent>,
    past: Vec<PastRecording>,
    rules: Vec<Rule>,
    existing: Vec<PlanItem>,
}

fn case_every_why() -> MakePlanCase {
    let mut declined = with_link(ev(
        "d",
        "Declined sync",
        "2026-12-03T17:00:00Z",
        "2026-12-03T17:30:00Z",
    ));
    declined.self_status = Some(STATUS_DECLINED);
    let mut all_day = ev(
        "ad",
        "Out of office",
        "2026-12-03T08:00:00Z",
        "2026-12-04T08:00:00Z",
    );
    all_day.all_day = true;
    MakePlanCase {
        name: "every why, all-day and other days left out",
        ctx: ctx("2026-12-03T12:00:00Z"),
        events: vec![
            with_link(ev(
                "n",
                "Never this",
                "2026-12-03T16:00:00Z",
                "2026-12-03T16:30:00Z",
            )),
            declined,
            with_attendee(
                ev(
                    "p",
                    "Coffee",
                    "2026-12-03T18:00:00Z",
                    "2026-12-03T18:30:00Z",
                ),
                "dana@acme.com",
                "Dana",
            ),
            ev(
                "r",
                "Old series",
                "2026-12-03T19:00:00Z",
                "2026-12-03T20:00:00Z",
            ),
            ev(
                "t",
                "  bio 101  ",
                "2026-12-03T20:00:00Z",
                "2026-12-03T21:00:00Z",
            ),
            with_link(ev(
                "l",
                "Vendor call",
                "2026-12-03T21:00:00Z",
                "2026-12-03T21:30:00Z",
            )),
            ev(
                "f",
                "Focus block",
                "2026-12-03T22:00:00Z",
                "2026-12-03T23:00:00Z",
            ),
            all_day,
            ev(
                "y",
                "Yesterday",
                "2026-12-02T18:00:00Z",
                "2026-12-02T19:00:00Z",
            ),
            ev(
                "m",
                "Late night, from yesterday",
                "2026-12-03T07:30:00Z",
                "2026-12-03T08:30:00Z",
            ),
        ],
        past: vec![
            past(
                Some("EV-r"),
                "Renamed since",
                "2026-11-26T19:00:00Z",
                "personal",
                Some("1:1s"),
            ),
            past(
                None,
                "BIO 101",
                "2026-11-30T20:00:00Z",
                "class",
                Some("BIO 101"),
            ),
            past(None, "Vendor call", "2026-08-01T21:00:00Z", "meeting", None),
        ],
        rules: vec![
            rule(
                "r1",
                RuleKind::Series,
                "EXT-n",
                RuleAction::Never,
                Screens::None,
            ),
            rule(
                "r2",
                RuleKind::Person,
                "dana@acme.com",
                RuleAction::Always,
                Screens::Whole,
            ),
        ],
        existing: vec![],
    }
}

#[test]
fn make_plan_every_why() {
    let o = plan(&case_every_why());
    assert_eq!(o.more, 0);
    let titles: Vec<&str> = o.items.iter().map(|i| i.title.as_str()).collect();
    assert!(
        !titles.contains(&"Out of office") && !titles.contains(&"Yesterday"),
        "{:?}",
        titles
    );
    assert!(
        titles.contains(&"Late night, from yesterday"),
        "still on after midnight"
    );
    let i = by_title(&o, "Never this");
    assert_eq!((i.record, i.why), (false, Why::Rule));
    let i = by_title(&o, "Declined sync");
    assert_eq!((i.record, i.why), (false, Why::Declined));
    let i = by_title(&o, "Coffee");
    assert_eq!(
        (i.record, i.why, i.screens),
        (true, Why::Rule, Screens::Whole),
        "the rule's screens"
    );
    let i = by_title(&o, "Old series");
    assert_eq!(
        (i.record, i.why),
        (true, Why::RecordedBefore),
        "same series, renamed"
    );
    assert_eq!(
        (i.recording_kind.as_deref(), i.notebook.as_deref()),
        (Some("personal"), Some("1:1s"))
    );
    let i = by_title(&o, "bio 101");
    assert_eq!(
        (i.record, i.why, i.recording_kind.as_deref()),
        (true, Why::RecordedBefore, Some("class")),
        "title, any case"
    );
    let i = by_title(&o, "Vendor call");
    assert_eq!(
        (i.record, i.why, i.screens),
        (true, Why::CallLink, Screens::Window),
        "recorded over 90 days ago"
    );
    assert_eq!(i.recording_kind.as_deref(), Some("meeting"));
    let i = by_title(&o, "Focus block");
    assert_eq!(
        (i.record, i.why, i.screens),
        (false, Why::None, Screens::None)
    );
    assert!(o
        .items
        .iter()
        .all(|i| i.state == ItemState::Planned && i.record_on == RecordOn::Mac && !i.user_set));
    assert_eq!(
        by_title(&o, "Never this").event_key,
        "x:EXT-n@2026-12-03T16:00Z"
    );
}

fn case_precedence() -> MakePlanCase {
    let mut declined_always = ev(
        "da",
        "Declined but ruled",
        "2026-12-03T16:00:00Z",
        "2026-12-03T17:00:00Z",
    );
    declined_always.self_status = Some(STATUS_DECLINED);
    MakePlanCase {
        name: "never beats always; series beats person beats call link",
        ctx: ctx("2026-12-03T12:00:00Z"),
        events: vec![
            with_attendee(
                ev("a", "Board", "2026-12-03T17:00:00Z", "2026-12-03T18:00:00Z"),
                "ceo@acme.com",
                "CEO",
            ),
            with_link(with_attendee(
                ev(
                    "b",
                    "Partner sync",
                    "2026-12-03T18:00:00Z",
                    "2026-12-03T19:00:00Z",
                ),
                "ceo@acme.com",
                "CEO",
            )),
            with_link(ev(
                "c",
                "Webinar",
                "2026-12-03T19:00:00Z",
                "2026-12-03T20:00:00Z",
            )),
            with_link(ev(
                "e",
                "Recorded before, never links",
                "2026-12-03T20:00:00Z",
                "2026-12-03T21:00:00Z",
            )),
            declined_always,
        ],
        past: vec![past(
            None,
            "Recorded before, never links",
            "2026-11-20T20:00:00Z",
            "meeting",
            None,
        )],
        rules: vec![
            rule(
                "r1",
                RuleKind::Series,
                "EXT-a",
                RuleAction::Always,
                Screens::None,
            ),
            rule(
                "r2",
                RuleKind::Person,
                "ceo@acme.com",
                RuleAction::Never,
                Screens::None,
            ),
            rule(
                "r3",
                RuleKind::Series,
                "EXT-b",
                RuleAction::Always,
                Screens::Whole,
            ),
            rule(
                "r4",
                RuleKind::CallLink,
                "",
                RuleAction::Always,
                Screens::Window,
            ),
            rule(
                "r5",
                RuleKind::Series,
                "EXT-e",
                RuleAction::Never,
                Screens::None,
            ),
            rule(
                "r6",
                RuleKind::Series,
                "EXT-da",
                RuleAction::Always,
                Screens::Whole,
            ),
        ],
        existing: vec![],
    }
}

#[test]
fn make_plan_precedence() {
    let o = plan(&case_precedence());
    assert_eq!(
        (by_title(&o, "Board").record, by_title(&o, "Board").why),
        (false, Why::Rule),
        "a Never rule beats Always"
    );
    assert_eq!(by_title(&o, "Partner sync").record, false);
    let w = by_title(&o, "Webinar");
    assert_eq!(
        (w.record, w.why, w.screens),
        (true, Why::Rule, Screens::Window)
    );
    assert_eq!(
        by_title(&o, "Recorded before, never links").record,
        false,
        "Never beats recorded before"
    );
    let d = by_title(&o, "Declined but ruled");
    assert_eq!(
        (d.record, d.why),
        (false, Why::Declined),
        "declined beats an Always rule"
    );

    // Two Always rules: the series rule's Screens win over the call-link rule's
    let mut c = case_precedence();
    c.rules.retain(|r| r.id != "r2");
    let o = plan(&c);
    let p = by_title(&o, "Partner sync");
    assert_eq!((p.record, p.screens), (true, Screens::Whole));
}

fn case_cap() -> MakePlanCase {
    let events = (0..45)
        .map(|i| {
            let start = t("2026-12-03T14:00:00Z") + Duration::minutes(10 * i);
            let mut e = ev(
                &format!("c{}", i),
                &format!("Slot {:02}", i),
                "2026-12-03T14:00:00Z",
                "2026-12-03T14:10:00Z",
            );
            e.start = start;
            e.end = start + Duration::minutes(10);
            e
        })
        .collect();
    MakePlanCase {
        name: "at most 40 a day",
        ctx: ctx("2026-12-03T12:00:00Z"),
        events,
        past: vec![],
        rules: vec![],
        existing: vec![],
    }
}

#[test]
fn make_plan_caps_at_forty() {
    let o = plan(&case_cap());
    assert_eq!((o.items.len(), o.more), (40, 5));
    assert_eq!(o.items.last().unwrap().title, "Slot 39", "the earliest 40");
}

fn existing(id: &str, e: &PlanEvent, state: ItemState) -> PlanItem {
    PlanItem {
        id: id.into(),
        sync_id: format!("s-{}", id),
        day: "2026-12-03".into(),
        event_key: event_key(e.external_id.as_deref(), &e.event_id, e.start),
        event_id: Some(e.event_id.clone()),
        title: e.title.clone(),
        start_at: e.start,
        end_at: e.end,
        meeting_url: e.meeting_url.clone(),
        record: false,
        record_on: RecordOn::Mac,
        screens: Screens::None,
        why: Why::None,
        user_set: false,
        recording_kind: Some("meeting".into()),
        notebook: None,
        state,
        reason: None,
        meeting_id: None,
        modified_at: t("2026-12-03T08:00:00Z"),
    }
}

fn case_merge() -> MakePlanCase {
    // As planned this morning
    let moved_was = with_link(ev(
        "mv",
        "Moved",
        "2026-12-03T17:00:00Z",
        "2026-12-03T17:30:00Z",
    ));
    let deleted = ev(
        "del",
        "Deleted",
        "2026-12-03T18:00:00Z",
        "2026-12-03T18:30:00Z",
    );
    let recorded_gone = ev(
        "rg",
        "Recorded then gone",
        "2026-12-03T16:00:00Z",
        "2026-12-03T16:30:00Z",
    );
    let gains_link_was = ev(
        "gl",
        "Gains a link",
        "2026-12-03T19:00:00Z",
        "2026-12-03T19:30:00Z",
    );
    let back = ev(
        "bk",
        "Comes back",
        "2026-12-03T20:00:00Z",
        "2026-12-03T20:30:00Z",
    );
    let declines = with_link(ev(
        "dl",
        "Declined later",
        "2026-12-03T21:00:00Z",
        "2026-12-03T21:30:00Z",
    ));
    let mut user_moved = existing("i-mv", &moved_was, ItemState::Planned);
    user_moved.user_set = true;
    user_moved.record = false;
    user_moved.screens = Screens::Whole;
    user_moved.notebook = Some("Kept".into());
    let mut rec = existing("i-rg", &recorded_gone, ItemState::Recorded);
    rec.record = true;
    let mut canceled = existing("i-bk", &back, ItemState::Canceled);
    canceled.record = false;
    let mut declines_item = existing("i-dl", &declines, ItemState::Planned);
    declines_item.record = true;
    declines_item.why = Why::CallLink;
    // Now: one moved 30 min later, one deleted, one gained a link, one back,
    // one declined, one new
    let mut moved_now = moved_was.clone();
    moved_now.start = t("2026-12-03T17:30:00Z");
    moved_now.end = t("2026-12-03T18:00:00Z");
    moved_now.title = "Moved (new time)".into();
    let mut declined_now = declines.clone();
    declined_now.self_status = Some(STATUS_DECLINED);
    MakePlanCase {
        name: "merge: moved, deleted, recorded, user set, back, declined later, new",
        ctx: ctx("2026-12-03T15:00:00Z"),
        events: vec![
            moved_now,
            with_link(gains_link_was.clone()),
            back.clone(),
            declined_now,
            with_link(ev(
                "new",
                "Added at noon",
                "2026-12-03T22:00:00Z",
                "2026-12-03T22:30:00Z",
            )),
        ],
        past: vec![],
        rules: vec![],
        existing: vec![
            user_moved,
            existing("i-del", &deleted, ItemState::Planned),
            rec,
            existing("i-gl", &gains_link_was, ItemState::Planned),
            canceled,
            declines_item,
        ],
    }
}

#[test]
fn make_plan_merges() {
    let c = case_merge();
    let o = plan(&c);
    let get = |id: &str| {
        o.items
            .iter()
            .find(|i| i.id == id)
            .unwrap_or_else(|| panic!("{}", id))
            .clone()
    };
    let m = get("i-mv");
    assert_eq!(
        (m.title.as_str(), m.start_at),
        ("Moved (new time)", t("2026-12-03T17:30:00Z")),
        "a moved event keeps its item"
    );
    assert_eq!(
        (m.record, m.screens, m.notebook.as_deref(), m.user_set),
        (false, Screens::Whole, Some("Kept"), true),
        "owner's values kept"
    );
    assert_eq!(m.event_key, "x:EXT-mv@2026-12-03T17:30Z");
    assert_eq!(m.modified_at, c.ctx.now);
    assert_eq!(get("i-del").state, ItemState::Canceled);
    let r = get("i-rg");
    assert_eq!(r, c.existing[2], "a recorded item stays as it was");
    let g = get("i-gl");
    assert_eq!(
        (g.record, g.why, g.screens),
        (true, Why::CallLink, Screens::Window),
        "untouched items follow the rules"
    );
    let b = get("i-bk");
    assert_eq!(b.state, ItemState::Planned, "canceled, then back");
    assert_eq!(get("i-dl").state, ItemState::Canceled, "declined later");
    let n = by_title(&o, "Added at noon");
    assert_eq!(
        (n.id.as_str(), n.sync_id.as_str(), n.record),
        ("n1", "n2", true)
    );
    assert_eq!(o.items.len(), 7);

    // Merging the result again changes nothing
    let mut again = case_merge();
    again.existing = o.items.clone();
    again.ctx.now = t("2026-12-03T16:00:00Z");
    assert_eq!(plan(&again).items, o.items);
}

fn case_dst() -> MakePlanCase {
    let mut c = ctx("2026-03-08T20:00:00Z");
    c.day = "2026-03-08".into();
    c.day_start = lt("2026-03-08T00:00:00-08:00");
    c.day_end = lt("2026-03-09T00:00:00-07:00");
    MakePlanCase {
        name: "a 23-hour day (DST starts)",
        ctx: c,
        events: vec![
            ev(
                "e1",
                "Early",
                "2026-03-08T08:30:00Z",
                "2026-03-08T09:00:00Z",
            ),
            ev(
                "e2",
                "Last of the day",
                "2026-03-09T06:30:00Z",
                "2026-03-09T06:45:00Z",
            ),
            ev(
                "e3",
                "Tomorrow",
                "2026-03-09T07:30:00Z",
                "2026-03-09T08:00:00Z",
            ),
        ],
        past: vec![],
        rules: vec![],
        existing: vec![],
    }
}

#[test]
fn make_plan_dst_day() {
    let o = plan(&case_dst());
    let titles: Vec<&str> = o.items.iter().map(|i| i.title.as_str()).collect();
    assert_eq!(titles, vec!["Early", "Last of the day"]);
}

#[test]
fn titles_are_trimmed_and_cut() {
    assert_eq!(clean_title("  Standup \n"), "Standup");
    assert_eq!(clean_title(&"x".repeat(300)).chars().count(), MAX_TITLE);
}

#[test]
fn plan_notification() {
    let o = plan(&case_every_why());
    let (title, body) = plan_notice(&o.items, RecordOn::Mac).unwrap();
    assert_eq!(title, "Today: 8 meetings, 4 will record");
    assert_eq!(body, "Click to change.");
    assert_eq!(plan_notice(&[], RecordOn::Mac), None);
    let one = vec![o.items[0].clone()];
    assert!(plan_notice(&one, RecordOn::Mac)
        .unwrap()
        .0
        .starts_with("Today: 1 meeting, "));
}

// ═══════════════════════════════════════════════════════════════════════════
// due_action
// ═══════════════════════════════════════════════════════════════════════════

#[derive(Serialize)]
struct DueCase {
    name: &'static str,
    now: DateTime<Utc>,
    device: RecordOn,
    last_tick: Option<DateTime<Utc>>,
    active: ActiveRecording,
    items: Vec<PlanItem>,
    expected: Vec<DueAction>,
}

fn due_item(id: &str, start: &str, end: &str) -> PlanItem {
    let mut e = ev(id, &format!("Meeting {}", id), start, end);
    e.meeting_url = None;
    let mut it = existing(id, &e, ItemState::Planned);
    it.record = true;
    it
}

fn today_active(item: &PlanItem, meeting: &str) -> ActiveRecording {
    ActiveRecording::Today {
        item_id: item.id.clone(),
        event_key: item.event_key.clone(),
        meeting_id: Some(meeting.into()),
        end_at: item.end_at,
    }
}

fn due_cases() -> Vec<DueCase> {
    let a = due_item("a", "2026-12-03T17:00:00Z", "2026-12-03T18:00:00Z");
    let b = due_item("b", "2026-12-03T18:00:00Z", "2026-12-03T19:00:00Z");
    let overlap = due_item("o", "2026-12-03T17:30:00Z", "2026-12-03T18:30:00Z");
    let same_time = due_item("s", "2026-12-03T17:00:00Z", "2026-12-03T17:45:00Z");
    let mut off = due_item("off", "2026-12-03T17:00:00Z", "2026-12-03T18:00:00Z");
    off.record = false;
    let mut iphone = due_item("ip", "2026-12-03T17:00:00Z", "2026-12-03T18:00:00Z");
    iphone.record_on = RecordOn::Iphone;
    let mut started = due_item("st", "2026-12-03T17:00:00Z", "2026-12-03T18:00:00Z");
    started.state = ItemState::Recording;
    let mut a_running = a.clone();
    a_running.state = ItemState::Recording;
    let mut tomorrow_copy = due_item("y", "2026-12-03T07:30:00Z", "2026-12-03T08:30:00Z");
    tomorrow_copy.event_key = "x:EXT-late@2026-12-03T07:30Z".into();
    let mut yesterday_item = tomorrow_copy.clone();
    yesterday_item.id = "yesterday".into();
    let recent = Some(t("2026-12-03T16:58:55Z"));
    let start = |id: &str| DueAction::Start { item_id: id.into() };
    let miss = |id: &str, reason, with: Option<&str>| DueAction::Miss {
        item_id: id.into(),
        reason,
        with_item_id: with.map(str::to_string),
    };
    let c = |name, now: &str, last_tick, active, items: Vec<PlanItem>, expected| DueCase {
        name,
        now: t(now),
        device: RecordOn::Mac,
        last_tick,
        active,
        items,
        expected,
    };
    vec![
        c(
            "61 s before: not yet",
            "2026-12-03T16:58:59Z",
            recent,
            ActiveRecording::None,
            vec![a.clone()],
            vec![],
        ),
        c(
            "1 minute early",
            "2026-12-03T16:59:00Z",
            recent,
            ActiveRecording::None,
            vec![a.clone()],
            vec![start("a")],
        ),
        c(
            "learned late, 6 min left",
            "2026-12-03T17:54:00Z",
            Some(t("2026-12-03T17:53:55Z")),
            ActiveRecording::None,
            vec![a.clone()],
            vec![start("a")],
        ),
        c(
            "learned late, 5 min left",
            "2026-12-03T17:55:00Z",
            Some(t("2026-12-03T17:54:55Z")),
            ActiveRecording::None,
            vec![a.clone()],
            vec![miss("a", MissReason::StartFailed, None)],
        ),
        c(
            "missed asleep",
            "2026-12-03T19:00:00Z",
            Some(t("2026-12-03T16:00:00Z")),
            ActiveRecording::None,
            vec![a.clone()],
            vec![miss("a", MissReason::Asleep, None)],
        ),
        c(
            "launched after it",
            "2026-12-03T19:00:00Z",
            None,
            ActiveRecording::None,
            vec![a.clone()],
            vec![miss("a", MissReason::Asleep, None)],
        ),
        c(
            "back to back",
            "2026-12-03T17:59:00Z",
            Some(t("2026-12-03T17:58:55Z")),
            today_active(&a_running, "m-a"),
            vec![a_running.clone(), b.clone()],
            vec![DueAction::Switch {
                from_meeting_id: "m-a".into(),
                to_item_id: "b".into(),
            }],
        ),
        c(
            "double-booked",
            "2026-12-03T17:29:00Z",
            Some(t("2026-12-03T17:28:55Z")),
            today_active(&a_running, "m-a"),
            vec![a_running.clone(), overlap.clone()],
            vec![miss("o", MissReason::Overlap, Some("a"))],
        ),
        c(
            "two at once",
            "2026-12-03T16:59:00Z",
            recent,
            ActiveRecording::None,
            vec![a.clone(), same_time.clone()],
            vec![start("a"), miss("s", MissReason::Overlap, Some("a"))],
        ),
        c(
            "the owner is recording",
            "2026-12-03T16:59:00Z",
            recent,
            ActiveRecording::Owner,
            vec![a.clone()],
            vec![miss("a", MissReason::BusyUser, None)],
        ),
        c(
            "Always on yields",
            "2026-12-03T16:59:00Z",
            recent,
            ActiveRecording::AlwaysOn,
            vec![a.clone()],
            vec![start("a")],
        ),
        c(
            "hard stop at end + 30",
            "2026-12-03T18:30:00Z",
            Some(t("2026-12-03T18:29:55Z")),
            today_active(&a_running, "m-a"),
            vec![a_running.clone()],
            vec![DueAction::HardStop {
                meeting_id: "m-a".into(),
            }],
        ),
        c(
            "not yet end + 30",
            "2026-12-03T18:29:59Z",
            Some(t("2026-12-03T18:29:55Z")),
            today_active(&a_running, "m-a"),
            vec![a_running.clone()],
            vec![],
        ),
        c(
            "unticked, another device, started: nothing",
            "2026-12-03T17:10:00Z",
            Some(t("2026-12-03T17:09:55Z")),
            ActiveRecording::None,
            vec![off, iphone, started],
            vec![],
        ),
        c(
            "the same event on yesterday's plan is recording it",
            "2026-12-03T08:00:00Z",
            Some(t("2026-12-03T07:59:55Z")),
            today_active(&yesterday_item, "m-y"),
            vec![tomorrow_copy],
            vec![],
        ),
    ]
}

#[test]
fn due_actions() {
    for c in due_cases() {
        assert_eq!(
            due_action(&c.items, c.now, &c.active, c.device, c.last_tick),
            c.expected,
            "{}",
            c.name
        );
    }
}

// ═══════════════════════════════════════════════════════════════════════════
// advance
// ═══════════════════════════════════════════════════════════════════════════

const STATES: [ItemState; 5] = [
    ItemState::Planned,
    ItemState::Recording,
    ItemState::Recorded,
    ItemState::Missed,
    ItemState::Canceled,
];

fn legal(from: ItemState, to: ItemState) -> bool {
    use ItemState::*;
    matches!(
        (from, to),
        (Planned, Recording)
            | (Planned, Missed)
            | (Planned, Canceled)
            | (Recording, Recorded)
            | (Recording, Missed)
            | (Canceled, Planned)
    )
}

#[test]
fn state_only_moves_forward() {
    let mut legal_moves = 0;
    for from in STATES {
        for to in STATES {
            let r = advance(from, to);
            assert_eq!(r.is_ok(), legal(from, to), "{:?} → {:?}", from, to);
            if r.is_ok() {
                legal_moves += 1;
            }
        }
    }
    assert_eq!(legal_moves, 6);
    assert!(advance(ItemState::Recorded, ItemState::Planned).is_err());
    assert!(advance(ItemState::Recording, ItemState::Planned).is_err());
    assert!(advance(ItemState::Missed, ItemState::Recording).is_err());
}

// ═══════════════════════════════════════════════════════════════════════════
// Today across devices (§9): the sync merge
// ═══════════════════════════════════════════════════════════════════════════

fn synced(id: &str, mod_at: &str, state: ItemState) -> PlanItem {
    let mut it = due_item(id, "2026-12-03T17:00:00Z", "2026-12-03T18:00:00Z");
    it.sync_id = format!("00000000-0000-4000-8000-0000000000{}", id);
    it.state = state;
    it.modified_at = t(mod_at);
    it
}

#[derive(Serialize)]
struct SyncMergeCase {
    name: &'static str,
    local: PlanItem,
    incoming: PlanItem,
    incoming_wins_tie: bool,
    expected: PlanItem,
}

fn sync_merge_cases() -> Vec<SyncMergeCase> {
    let mut cases = Vec::new();
    let mut push = |name, local: PlanItem, incoming: PlanItem, tie| {
        let expected = merge_synced(&local, &incoming, tie);
        cases.push(SyncMergeCase {
            name,
            local,
            incoming,
            incoming_wins_tie: tie,
            expected,
        });
    };
    // A newer edit from the other device wins; the id and event id stay ours
    let local = synced("a1", "2026-12-03T08:00:00Z", ItemState::Planned);
    let mut incoming = local.clone();
    incoming.id = "theirs".into();
    incoming.event_id = Some("THEIR-EVENT".into());
    incoming.record = false;
    incoming.user_set = true;
    incoming.record_on = RecordOn::Iphone;
    incoming.modified_at = t("2026-12-03T09:00:00Z");
    push("newer_edit_wins", local.clone(), incoming.clone(), true);
    // An older copy loses
    let mut older = incoming.clone();
    older.modified_at = t("2026-12-03T07:00:00Z");
    push("older_edit_loses", local.clone(), older, true);
    // A tie: the iPhone's copy wins (the Mac passes true, the iPhone false)
    let mut tie = incoming.clone();
    tie.modified_at = local.modified_at;
    push(
        "tie_mac_takes_the_iphones",
        local.clone(),
        tie.clone(),
        true,
    );
    push("tie_iphone_keeps_its_own", local.clone(), tie, false);
    // A newer copy that says planned never moves a recording item back
    let mut recording = synced("a1", "2026-12-03T17:01:00Z", ItemState::Recording);
    recording.meeting_id = Some("7c1e1b2a-3f4d-4e5f-8a9b-0c1d2e3f4a5b".into());
    let mut planned_newer = synced("a1", "2026-12-03T17:05:00Z", ItemState::Planned);
    planned_newer.screens = Screens::Whole;
    push(
        "state_never_moves_back",
        recording.clone(),
        planned_newer,
        true,
    );
    // An older copy that recorded it moves it forward, with its recording
    let mut recorded_older = synced("a1", "2026-12-03T07:30:00Z", ItemState::Recorded);
    recorded_older.meeting_id = Some("7c1e1b2a-3f4d-4e5f-8a9b-0c1d2e3f4a5b".into());
    push(
        "state_moves_forward_whatever_mod_says",
        local.clone(),
        recorded_older,
        true,
    );
    // Missed with its reason
    let mut missed = synced("a1", "2026-12-03T07:00:00Z", ItemState::Missed);
    missed.reason = Some(MissReason::BusyUser);
    push("missed_keeps_its_reason", local.clone(), missed, false);
    // Canceled and planned reach each other: the newer one decides
    let canceled = synced("a1", "2026-12-03T10:00:00Z", ItemState::Canceled);
    push("canceled_newer", local.clone(), canceled.clone(), false);
    push(
        "planned_newer_than_canceled",
        canceled,
        local.clone(),
        false,
    );
    cases
}

#[test]
fn sync_merge_rules() {
    let cases = sync_merge_cases();
    let get = |n: &str| cases.iter().find(|c| c.name == n).unwrap();
    let c = get("newer_edit_wins");
    assert_eq!(
        (c.expected.record, c.expected.user_set, c.expected.record_on),
        (false, true, RecordOn::Iphone)
    );
    assert_eq!(
        (c.expected.id.as_str(), c.expected.event_id.as_deref()),
        ("a1", Some("EV-a1"))
    );
    assert!(get("older_edit_loses").expected.record);
    assert!(!get("tie_mac_takes_the_iphones").expected.record);
    assert!(get("tie_iphone_keeps_its_own").expected.record);
    let c = get("state_never_moves_back");
    assert_eq!(c.expected.state, ItemState::Recording);
    assert_eq!(
        c.expected.screens,
        Screens::Whole,
        "the newer copy's other fields still win"
    );
    assert!(
        c.expected.meeting_id.is_some(),
        "a recording link is never lost"
    );
    let c = get("state_moves_forward_whatever_mod_says");
    assert_eq!(c.expected.state, ItemState::Recorded);
    assert_eq!(
        c.expected.modified_at, c.local.modified_at,
        "mod is the later of the two"
    );
    assert!(c.expected.meeting_id.is_some());
    assert_eq!(
        get("missed_keeps_its_reason").expected.reason,
        Some(MissReason::BusyUser)
    );
    assert_eq!(get("canceled_newer").expected.state, ItemState::Canceled);
    assert_eq!(
        get("planned_newer_than_canceled").expected.state,
        ItemState::Canceled,
        "the canceled copy is newer"
    );

    // merge_state over every pair: never to a state the other can't reach
    for local in STATES {
        for incoming in STATES {
            for newer in [false, true] {
                let got = merge_state(local, incoming, newer);
                assert!(got == local || got == incoming);
                if got != local {
                    assert!(
                        reachable(local, got) || !reachable(got, local),
                        "{:?} + {:?} → {:?}",
                        local,
                        incoming,
                        got
                    );
                }
            }
        }
    }
    assert!(reachable(ItemState::Planned, ItemState::Recorded));
    assert!(!reachable(ItemState::Recorded, ItemState::Planned));
    assert!(!reachable(ItemState::Missed, ItemState::Recorded));
    assert_eq!(
        merge_state(ItemState::Recorded, ItemState::Planned, true),
        ItemState::Recorded
    );
    assert_eq!(
        merge_state(ItemState::Planned, ItemState::Recording, false),
        ItemState::Recording
    );
    assert_eq!(
        merge_state(ItemState::Recorded, ItemState::Missed, true),
        ItemState::Recorded
    );
    assert_eq!(
        merge_state(ItemState::Missed, ItemState::Recorded, false),
        ItemState::Recorded
    );

    // Duplicates: the hand-set one, else the later, else the smaller sync id
    let a = synced("b1", "2026-12-03T08:00:00Z", ItemState::Planned);
    let mut b = synced("b2", "2026-12-03T09:00:00Z", ItemState::Planned);
    assert!(!keeps_first(&a, &b) && keeps_first(&b, &a));
    let mut a2 = a.clone();
    a2.user_set = true;
    assert!(keeps_first(&a2, &b) && !keeps_first(&b, &a2));
    b.modified_at = a.modified_at;
    assert!(
        keeps_first(&a, &b) && !keeps_first(&b, &a),
        "same mod: the smaller sync id"
    );
    assert_eq!(keep_from_day("2026-12-03").as_deref(), Some("2026-11-03"));
    assert_eq!(keep_from_day("nope"), None);
}

#[derive(Serialize)]
struct DuplicateCase {
    a: PlanItem,
    b: PlanItem,
    keeps_first: bool,
}

fn duplicate_cases() -> Vec<DuplicateCase> {
    let a = synced("b1", "2026-12-03T08:00:00Z", ItemState::Planned);
    let b = synced("b2", "2026-12-03T09:00:00Z", ItemState::Planned);
    let mut hand = a.clone();
    hand.user_set = true;
    let mut same = b.clone();
    same.modified_at = a.modified_at;
    [
        (a.clone(), b.clone()),
        (b.clone(), a.clone()),
        (hand.clone(), b.clone()),
        (b, hand),
        (a.clone(), same.clone()),
        (same, a),
    ]
    .into_iter()
    .map(|(a, b)| DuplicateCase {
        keeps_first: keeps_first(&a, &b),
        a,
        b,
    })
    .collect()
}

// ═══════════════════════════════════════════════════════════════════════════
// ConversationClock and quiet hours (always_on.rs) fixtures
// ═══════════════════════════════════════════════════════════════════════════

#[derive(Clone, Serialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum ClockOp {
    Segment {
        at: DateTime<FixedOffset>,
        kept: bool,
    },
    Tick {
        at: DateTime<FixedOffset>,
    },
    SetId {
        id: String,
    },
    Yield,
    Pause,
    Stop,
    Resume,
}

#[derive(Serialize)]
struct ClockCase {
    name: &'static str,
    ops: Vec<ClockOp>,
    /// The events of each op, in order
    expected: Vec<Vec<ClockEvent>>,
    expected_final: ConversationClock,
}

fn run_clock(ops: &[ClockOp]) -> (Vec<Vec<ClockEvent>>, ConversationClock) {
    let mut c = ConversationClock::new();
    let out = ops
        .iter()
        .map(|op| match op {
            ClockOp::Segment { at, kept } => c.segment(*at, *kept),
            ClockOp::Tick { at } => c.tick(*at),
            ClockOp::SetId { id } => {
                c.set_id(id);
                vec![]
            }
            ClockOp::Yield => c.yield_now(),
            ClockOp::Pause => c.pause(),
            ClockOp::Stop => c.stop(),
            ClockOp::Resume => {
                c.resume();
                vec![]
            }
        })
        .collect();
    (out, c)
}

fn clock_cases() -> Vec<ClockCase> {
    let seg = |s: &str, kept| ClockOp::Segment { at: lt(s), kept };
    let tk = |s: &str| ClockOp::Tick { at: lt(s) };
    let opened = |s: &str| ClockEvent::Opened { started: lt(s) };
    let finished = |id: Option<&str>, s: &str, e: &str| ClockEvent::Finished {
        id: id.map(str::to_string),
        started: lt(s),
        ended_at: lt(e),
    };
    let cases: Vec<(&'static str, Vec<ClockOp>, Vec<Vec<ClockEvent>>)> = vec![
        (
            "first speech, then 10 minutes of silence",
            vec![
                seg("2026-12-03T09:00:03-08:00", true),
                ClockOp::SetId { id: "m1".into() },
                seg("2026-12-03T09:02:00-08:00", true),
                tk("2026-12-03T09:11:55-08:00"),
                tk("2026-12-03T09:12:00-08:00"),
            ],
            vec![
                vec![opened("2026-12-03T09:00:03-08:00")],
                vec![],
                vec![],
                vec![],
                vec![finished(
                    Some("m1"),
                    "2026-12-03T09:00:03-08:00",
                    "2026-12-03T09:02:05-08:00",
                )],
            ],
        ),
        (
            "filtered segments never open one",
            vec![
                seg("2026-12-03T09:00:00-08:00", false),
                seg("2026-12-03T09:00:10-08:00", false),
                tk("2026-12-03T09:00:15-08:00"),
            ],
            vec![vec![], vec![], vec![]],
        ),
        (
            "speech after 10 quiet minutes starts a new one",
            vec![
                seg("2026-12-03T09:00:00-08:00", true),
                seg("2026-12-03T09:10:00-08:00", true),
            ],
            vec![
                vec![opened("2026-12-03T09:00:00-08:00")],
                vec![
                    finished(
                        None,
                        "2026-12-03T09:00:00-08:00",
                        "2026-12-03T09:00:05-08:00",
                    ),
                    opened("2026-12-03T09:10:00-08:00"),
                ],
            ],
        ),
        (
            "midnight",
            vec![
                seg("2026-12-03T23:58:00-08:00", true),
                tk("2026-12-04T00:00:00-08:00"),
            ],
            vec![
                vec![opened("2026-12-03T23:58:00-08:00")],
                vec![finished(
                    None,
                    "2026-12-03T23:58:00-08:00",
                    "2026-12-03T23:58:05-08:00",
                )],
            ],
        ),
        (
            "the 3-hour cap",
            {
                // Someone talks every 9 minutes from 9:00 to 11:51
                let mut ops: Vec<ClockOp> = (0..20)
                    .map(|k| ClockOp::Segment {
                        at: lt("2026-12-03T09:00:00-08:00") + Duration::minutes(9 * k),
                        kept: true,
                    })
                    .collect();
                ops.push(tk("2026-12-03T11:59:55-08:00"));
                ops.push(tk("2026-12-03T12:00:00-08:00"));
                ops
            },
            {
                let mut out = vec![vec![opened("2026-12-03T09:00:00-08:00")]];
                out.extend((0..20).map(|_| vec![]));
                out.push(vec![finished(
                    None,
                    "2026-12-03T09:00:00-08:00",
                    "2026-12-03T11:51:05-08:00",
                )]);
                out
            },
        ),
        (
            "yield, then resume",
            vec![
                seg("2026-12-03T09:00:00-08:00", true),
                ClockOp::SetId { id: "m1".into() },
                ClockOp::Yield,
                seg("2026-12-03T09:05:00-08:00", true),
                ClockOp::Resume,
                seg("2026-12-03T10:00:00-08:00", true),
            ],
            vec![
                vec![opened("2026-12-03T09:00:00-08:00")],
                vec![],
                vec![finished(
                    Some("m1"),
                    "2026-12-03T09:00:00-08:00",
                    "2026-12-03T09:00:05-08:00",
                )],
                vec![],
                vec![],
                vec![opened("2026-12-03T10:00:00-08:00")],
            ],
        ),
        (
            "pause and stop",
            vec![
                seg("2026-12-03T09:00:00-08:00", true),
                ClockOp::Pause,
                seg("2026-12-03T09:01:00-08:00", true),
                ClockOp::Stop,
            ],
            vec![
                vec![opened("2026-12-03T09:00:00-08:00")],
                vec![finished(
                    None,
                    "2026-12-03T09:00:00-08:00",
                    "2026-12-03T09:00:05-08:00",
                )],
                vec![],
                vec![],
            ],
        ),
        (
            "a clock jump (sleep)",
            vec![
                tk("2026-12-03T09:00:00-08:00"),
                seg("2026-12-03T09:00:02-08:00", true),
                tk("2026-12-03T09:00:05-08:00"),
                tk("2026-12-03T11:00:00-08:00"),
            ],
            vec![
                vec![],
                vec![opened("2026-12-03T09:00:02-08:00")],
                vec![],
                vec![
                    finished(
                        None,
                        "2026-12-03T09:00:02-08:00",
                        "2026-12-03T09:00:07-08:00",
                    ),
                    ClockEvent::Slept,
                ],
            ],
        ),
    ];
    cases
        .into_iter()
        .map(|(name, ops, expected)| {
            let (_, fin) = run_clock(&ops);
            ClockCase {
                name,
                ops,
                expected,
                expected_final: fin,
            }
        })
        .collect()
}

#[test]
fn conversation_clock_cases() {
    for c in clock_cases() {
        let (got, _) = run_clock(&c.ops);
        assert_eq!(got, c.expected, "{}", c.name);
    }
}

#[derive(Serialize)]
struct QuietCase {
    value: &'static str,
    now_local: DateTime<FixedOffset>,
    /// true / false, or "invalid"
    expected: serde_json::Value,
}

fn quiet_cases() -> Vec<QuietCase> {
    let c = |value, now: &str, expected| QuietCase {
        value,
        now_local: lt(now),
        expected,
    };
    vec![
        c("off", "2026-12-03T23:00:00-08:00", json!(false)),
        c("21:00-07:00", "2026-12-03T23:00:00-08:00", json!(true)),
        c("21:00-07:00", "2026-12-04T06:59:00-08:00", json!(true)),
        c("21:00-07:00", "2026-12-04T07:00:00-08:00", json!(false)),
        c("21:00-07:00", "2026-12-03T21:00:00-08:00", json!(true)),
        c("21:00-07:00", "2026-12-03T20:59:00-08:00", json!(false)),
        c("12:00-13:00", "2026-12-03T12:30:00-08:00", json!(true)),
        c("12:00-13:00", "2026-12-03T13:00:00-08:00", json!(false)),
        c("07:00-07:00", "2026-12-03T07:00:00-08:00", json!("invalid")),
        c("24:00-07:00", "2026-12-03T07:00:00-08:00", json!("invalid")),
        c("7:00-9:00", "2026-12-03T07:00:00-08:00", json!("invalid")),
        c("", "2026-12-03T07:00:00-08:00", json!("invalid")),
    ]
}

#[test]
fn quiet_hours_cases() {
    for c in quiet_cases() {
        let got = match crate::always_on::in_quiet_hours(c.value, c.now_local) {
            Ok(b) => json!(b),
            Err(_) => json!("invalid"),
        };
        assert_eq!(got, c.expected, "{} at {}", c.value, c.now_local);
    }
}

// ═══════════════════════════════════════════════════════════════════════════
// Golden fixtures (ios/NoFrictionTests/TodayFixtures, replayed by
// TodayFixtureTests.swift). Written when missing or with
// NF_WRITE_TODAY_FIXTURES=1; otherwise they must match exactly.
// ═══════════════════════════════════════════════════════════════════════════

fn fixtures_dir() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../ios/NoFrictionTests/TodayFixtures")
}

fn pretty<T: Serialize>(v: &T) -> Vec<u8> {
    format!("{}\n", serde_json::to_string_pretty(v).unwrap()).into_bytes()
}

#[test]
fn golden_today_fixtures() {
    let make_plan_cases: Vec<serde_json::Value> = [
        case_every_why(),
        case_precedence(),
        case_cap(),
        case_merge(),
        case_dst(),
    ]
    .iter()
    .map(|c| {
        let mut v = serde_json::to_value(c).unwrap();
        v["id_prefix"] = json!("n");
        v["expected"] = serde_json::to_value(plan(c)).unwrap();
        v
    })
    .collect();
    let due: Vec<serde_json::Value> = due_cases()
        .iter()
        .map(|c| {
            let mut v = serde_json::to_value(c).unwrap();
            v["expected"] = serde_json::to_value(due_action(
                &c.items,
                c.now,
                &c.active,
                c.device,
                c.last_tick,
            ))
            .unwrap();
            v
        })
        .collect();
    let clock: Vec<serde_json::Value> = clock_cases()
        .iter()
        .map(|c| {
            let (got, fin) = run_clock(&c.ops);
            let mut v = serde_json::to_value(c).unwrap();
            v["expected"] = serde_json::to_value(got).unwrap();
            v["expected_final"] = serde_json::to_value(fin).unwrap();
            v
        })
        .collect();
    let advance_cases: Vec<serde_json::Value> = STATES
        .iter()
        .flat_map(|from| {
            STATES.iter().map(
                move |to| json!({"from": from, "to": to, "legal": advance(*from, *to).is_ok()}),
            )
        })
        .collect();
    let files: Vec<(&str, Vec<u8>)> = vec![
        ("plan_due.json", pretty(&plan_due_cases())),
        ("event_key.json", pretty(&event_key_cases())),
        ("make_plan.json", pretty(&make_plan_cases)),
        ("due_action.json", pretty(&due)),
        ("advance.json", pretty(&advance_cases)),
        ("conversation_clock.json", pretty(&clock)),
        ("quiet_hours.json", pretty(&quiet_cases())),
        (
            "sync_merge.json",
            pretty(&json!({
                "merge": sync_merge_cases(),
                "states": STATES.iter().flat_map(|l| STATES.iter().flat_map(move |i| [false, true].map(|n| json!({
                    "local": l, "incoming": i, "incoming_newer": n, "expected": merge_state(*l, *i, n)
                })))).collect::<Vec<_>>(),
                "duplicates": duplicate_cases(),
            })),
        ),
    ];
    let dir = fixtures_dir();
    let force = std::env::var("NF_WRITE_TODAY_FIXTURES").is_ok();
    std::fs::create_dir_all(&dir).unwrap();
    for (name, bytes) in files {
        let path = dir.join(name);
        match std::fs::read(&path) {
            Ok(on_disk) if !force => {
                assert_eq!(
                    String::from_utf8_lossy(&on_disk),
                    String::from_utf8_lossy(&bytes),
                    "fixture {} is out of date; run with NF_WRITE_TODAY_FIXTURES=1",
                    name
                );
            }
            _ => std::fs::write(&path, &bytes).unwrap(),
        }
    }
}

// ═══════════════════════════════════════════════════════════════════════════
// Storage
// ═══════════════════════════════════════════════════════════════════════════

async fn db() -> (PathBuf, crate::database::DatabaseManager) {
    let dir = std::env::temp_dir().join(format!("nf-today-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&dir).unwrap();
    let db = crate::database::DatabaseManager::new(&dir.join("nofriction_meetings.db"))
        .await
        .unwrap();
    db.run_migrations().await.unwrap();
    (dir, db)
}

#[tokio::test]
async fn schema_and_round_trip() {
    let (dir, db) = db().await;
    let o = plan(&case_merge());
    // The stored items as planned this morning, then the merge
    store::write_plan(db.pool(), &[], &case_merge().existing)
        .await
        .unwrap();
    store::write_plan(db.pool(), &case_merge().existing, &o.items)
        .await
        .unwrap();
    let back = store::load_day(db.pool(), "2026-12-03").await.unwrap();
    let mut want = o.items.clone();
    want.sort_by(|a, b| {
        a.start_at
            .cmp(&b.start_at)
            .then(a.title.cmp(&b.title))
            .then(a.id.cmp(&b.id))
    });
    assert_eq!(back, want);
    let cols: Vec<String> = sqlx::query_scalar("SELECT name FROM pragma_table_info('meetings')")
        .fetch_all(db.pool())
        .await
        .unwrap();
    assert!(cols.contains(&"started_by".to_string()) && cols.contains(&"plan_item_id".to_string()));
    assert!(cols.contains(&"opened_at".to_string()));
    for table in [
        "autorecord_plan_items",
        "autorecord_rules",
        "day_notes",
        "day_note_sources",
    ] {
        let n: i64 = sqlx::query_scalar(
            "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?",
        )
        .bind(table)
        .fetch_one(db.pool())
        .await
        .unwrap();
        assert_eq!(n, 1, "{}", table);
    }
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn the_plan_is_written_all_or_nothing() {
    let (dir, db) = db().await;
    let mut o = plan(&case_every_why());
    // Two items with one sync id: the second insert fails, the first is rolled back
    let dup = o.items[0].sync_id.clone();
    o.items[1].sync_id = dup;
    assert!(store::write_plan(db.pool(), &[], &o.items).await.is_err());
    assert!(store::load_day(db.pool(), "2026-12-03")
        .await
        .unwrap()
        .is_empty());
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn a_merge_never_undoes_an_edit_made_after_it_read() {
    let (dir, db) = db().await;
    let c = case_merge();
    store::write_plan(db.pool(), &[], &c.existing)
        .await
        .unwrap();
    let read = store::load_day(db.pool(), "2026-12-03").await.unwrap();
    // The owner unticks "Gains a link" while the plan is being made
    let mut edit = read.iter().find(|i| i.id == "i-gl").unwrap().clone();
    edit.record = false;
    edit.user_set = true;
    edit.modified_at = t("2026-12-03T15:00:01Z");
    assert!(store::save_edit(db.pool(), &edit, ItemState::Planned)
        .await
        .unwrap());
    let merged = make_plan(&c.events, &c.past, &c.rules, &read, &c.ctx, &mut ids());
    store::write_plan(db.pool(), &read, &merged.items)
        .await
        .unwrap();
    let after = store::load_item(db.pool(), "i-gl").await.unwrap().unwrap();
    assert_eq!(
        (after.record, after.user_set),
        (false, true),
        "the owner's edit stays"
    );
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn thirty_two_concurrent_starts_start_one() {
    let (dir, db) = db().await;
    let it = due_item("a", "2026-12-03T17:00:00Z", "2026-12-03T18:00:00Z");
    store::write_plan(db.pool(), &[], &[it]).await.unwrap();
    let pool = db.pool().clone();
    let tasks: Vec<_> = (0..32)
        .map(|_| {
            let pool = pool.clone();
            tokio::spawn(async move {
                store::cas_start(&pool, "a", t("2026-12-03T16:59:00Z"))
                    .await
                    .unwrap()
            })
        })
        .collect();
    let mut won = 0;
    for task in tasks {
        if task.await.unwrap() {
            won += 1;
        }
    }
    assert_eq!(won, 1);
    let st = store::load_item(db.pool(), "a")
        .await
        .unwrap()
        .unwrap()
        .state;
    assert_eq!(st, ItemState::Recording);
    // Legal moves only
    assert!(
        !store::move_state(db.pool(), "a", ItemState::Planned, None, Utc::now())
            .await
            .unwrap()
    );
    assert!(
        store::move_state(db.pool(), "a", ItemState::Recorded, None, Utc::now())
            .await
            .unwrap()
    );
    assert!(!store::move_state(
        db.pool(),
        "a",
        ItemState::Missed,
        Some(MissReason::Mic),
        Utc::now()
    )
    .await
    .unwrap());
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn up_next_leaves_ticked_events_to_today() {
    let (dir, db) = db().await;
    let a = due_item("a", "2026-12-03T17:00:00Z", "2026-12-03T18:00:00Z");
    let mut b = due_item("b", "2026-12-03T18:00:00Z", "2026-12-03T19:00:00Z");
    b.record = false;
    store::write_plan(db.pool(), &[], &[a, b]).await.unwrap();
    assert!(store::ticked_for_device(db.pool(), "2026-12-03", "EV-a", RecordOn::Mac).await);
    assert!(
        !store::ticked_for_device(db.pool(), "2026-12-03", "EV-b", RecordOn::Mac).await,
        "unticked"
    );
    assert!(!store::ticked_for_device(db.pool(), "2026-12-03", "EV-a", RecordOn::Iphone).await);
    assert!(!store::ticked_for_device(db.pool(), "2026-12-04", "EV-a", RecordOn::Mac).await);
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn a_deleted_recording_leaves_its_item_recorded() {
    let (dir, db) = db().await;
    db.create_meeting("m1", "Meeting a").await.unwrap();
    let mut a = due_item("a", "2026-12-03T17:00:00Z", "2026-12-03T18:00:00Z");
    a.state = ItemState::Recorded;
    a.meeting_id = Some("m1".into());
    store::write_plan(db.pool(), &[], &[a]).await.unwrap();
    db.delete_meeting("m1").await.unwrap();
    let it = store::load_item(db.pool(), "a").await.unwrap().unwrap();
    assert_eq!(
        (it.state, it.meeting_id),
        (ItemState::Recorded, None),
        "kept, nothing to open, never again today"
    );
    let _ = std::fs::remove_dir_all(dir);
}

// ═══════════════════════════════════════════════════════════════════════════
// The monitor against a fake app
// ═══════════════════════════════════════════════════════════════════════════

struct Fake {
    db: crate::database::DatabaseManager,
    dir: PathBuf,
    settings: Mutex<HashMap<String, String>>,
    events: Mutex<Result<Vec<PlanEvent>, TodayError>>,
    reads: AtomicUsize,
    starts: Mutex<Vec<StartPlan>>,
    start_result: Mutex<Result<String, StartError>>,
    active: Mutex<Active>,
    notes: Mutex<Vec<(String, String)>>,
    stops: AtomicUsize,
    ends: Mutex<Vec<String>>,
    front: bool,
}

impl Fake {
    async fn new(enabled: bool) -> Fake {
        let (dir, db) = db().await;
        let mut settings = HashMap::new();
        settings.insert(ENABLED_SETTING.to_string(), enabled.to_string());
        Fake {
            db,
            dir,
            settings: Mutex::new(settings),
            events: Mutex::new(Ok(Vec::new())),
            reads: AtomicUsize::new(0),
            starts: Mutex::new(Vec::new()),
            start_result: Mutex::new(Ok("m-new".into())),
            active: Mutex::new(Active::None),
            notes: Mutex::new(Vec::new()),
            stops: AtomicUsize::new(0),
            ends: Mutex::new(Vec::new()),
            front: false,
        }
    }
    fn starts(&self) -> usize {
        self.starts.lock().len()
    }
}

impl Drop for Fake {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

#[async_trait]
impl Host for Fake {
    fn pool(&self) -> &Pool<Sqlite> {
        self.db.pool()
    }
    async fn setting(&self, key: &str) -> Option<String> {
        self.settings.lock().get(key).cloned()
    }
    async fn set_setting(&self, key: &str, value: &str) -> Result<(), String> {
        self.settings.lock().insert(key.into(), value.into());
        Ok(())
    }
    async fn read_events(
        &self,
        _start: DateTime<Utc>,
        _end: DateTime<Utc>,
    ) -> Result<Vec<PlanEvent>, TodayError> {
        self.reads.fetch_add(1, Ordering::SeqCst);
        tokio::task::yield_now().await;
        self.events.lock().clone()
    }
    fn active(&self) -> Active {
        self.active.lock().clone()
    }
    async fn start(&self, plan: StartPlan) -> Result<String, StartError> {
        self.starts.lock().push(plan);
        tokio::task::yield_now().await;
        let result = self.start_result.lock().clone();
        // A real start makes the recording's row
        if let Ok(id) = &result {
            let _ = self.db.create_meeting(id, "Untitled").await;
        }
        result
    }
    async fn stop(&self) -> Result<(), String> {
        self.stops.fetch_add(1, Ordering::SeqCst);
        *self.active.lock() = Active::None;
        Ok(())
    }
    fn request_end(&self, meeting_id: &str) {
        self.ends.lock().push(meeting_id.into());
    }
    fn notify(&self, title: &str, body: &str) {
        self.notes.lock().push((title.into(), body.into()));
    }
    fn changed(&self) {}
    fn idle_seconds(&self) -> f64 {
        5.0
    }
    fn window_in_front(&self) -> bool {
        self.front
    }
    fn day_bounds(
        &self,
        now_local: DateTime<FixedOffset>,
    ) -> (DateTime<FixedOffset>, DateTime<FixedOffset>) {
        let midnight = now_local.date_naive().and_hms_opt(0, 0, 0).unwrap();
        let off = *now_local.offset();
        let start = midnight.and_local_timezone(off).unwrap();
        (start, start + Duration::days(1))
    }
}

fn day_events() -> Vec<PlanEvent> {
    vec![
        with_link(ev(
            "a",
            "Design review",
            "2026-12-03T17:00:00Z",
            "2026-12-03T18:00:00Z",
        )),
        ev(
            "f",
            "Focus block",
            "2026-12-03T19:00:00Z",
            "2026-12-03T20:00:00Z",
        ),
    ]
}

#[tokio::test]
async fn with_today_off_the_tick_reads_no_calendar_and_starts_nothing() {
    let fake = Fake::new(false).await;
    *fake.events.lock() = Ok(day_events());
    // Even with a due, ticked item already stored
    store::write_plan(
        fake.pool(),
        &[],
        &[due_item(
            "a",
            "2026-12-03T17:00:00Z",
            "2026-12-03T18:00:00Z",
        )],
    )
    .await
    .unwrap();
    let mon = Monitor::default();
    for now in [
        "2026-12-03T08:59:00-08:00",
        "2026-12-03T09:00:00-08:00",
        "2026-12-03T09:00:05-08:00",
    ] {
        live::tick(&fake, &mon, lt(now)).await;
    }
    mon.note_front();
    live::tick(&fake, &mon, lt("2026-12-03T09:00:10-08:00")).await;
    assert_eq!(fake.reads.load(Ordering::SeqCst), 0, "no calendar read");
    assert_eq!(fake.starts(), 0);
    assert!(fake.notes.lock().is_empty());
    assert_eq!(fake.setting(LAST_PLAN_DAY_SETTING).await, None);
}

#[tokio::test]
async fn plans_once_a_day_and_starts_a_ticked_meeting_by_itself() {
    let fake = Fake::new(true).await;
    *fake.events.lock() = Ok(day_events());
    let mon = Monitor::default();
    live::tick(&fake, &mon, lt("2026-12-03T08:00:00-08:00")).await;
    assert_eq!(fake.reads.load(Ordering::SeqCst), 1, "planned at launch");
    assert_eq!(
        fake.setting(LAST_PLAN_DAY_SETTING).await.as_deref(),
        Some("2026-12-03")
    );
    assert_eq!(
        fake.notes.lock().clone(),
        vec![(
            "Today: 2 meetings, 1 will record".to_string(),
            "Click to change.".to_string()
        )]
    );
    // A second trigger the same day makes no new plan and posts nothing
    mon.note_front();
    live::tick(&fake, &mon, lt("2026-12-03T08:00:05-08:00")).await;
    live::tick(&fake, &mon, lt("2026-12-03T08:00:10-08:00")).await;
    assert_eq!(fake.reads.load(Ordering::SeqCst), 1);
    assert_eq!(fake.notes.lock().len(), 1);
    // One minute before, with nobody at the Mac
    live::tick(&fake, &mon, lt("2026-12-03T08:59:00-08:00")).await;
    assert_eq!(fake.starts(), 1);
    let p = fake.starts.lock()[0].clone();
    assert_eq!(p.started_by.as_deref(), Some("today"));
    assert_eq!(p.duration.as_deref(), Some("none"), "no time limit");
    assert_eq!(p.screens.as_deref(), Some("window"));
    assert_eq!(p.event_id.as_deref(), Some("EV-a"));
    let items = store::load_day(fake.pool(), "2026-12-03").await.unwrap();
    let a = items.iter().find(|i| i.title == "Design review").unwrap();
    assert_eq!(
        (a.state, a.meeting_id.as_deref()),
        (ItemState::Recording, Some("m-new"))
    );
    assert_eq!(
        fake.notes.lock().last().unwrap().clone(),
        (
            "Recording Design review".to_string(),
            "Tell people you're recording. Click to open noFriction.".to_string()
        )
    );
    // It's recording now: the next ticks start nothing
    *fake.active.lock() = Active::Recording {
        meeting_id: "m-new".into(),
        started_by: Some("today".into()),
        plan_item_id: Some(a.id.clone()),
    };
    live::tick(&fake, &mon, lt("2026-12-03T08:59:05-08:00")).await;
    assert_eq!(fake.starts(), 1);
    // End + 30 min: the countdown
    live::tick(&fake, &mon, lt("2026-12-03T10:30:00-08:00")).await;
    assert_eq!(fake.ends.lock().clone(), vec!["m-new".to_string()]);
}

#[tokio::test]
async fn thirty_two_ticks_at_once_start_one_recording() {
    let fake = Fake::new(true).await;
    *fake.events.lock() = Ok(day_events());
    let mon = Monitor::default();
    live::plan_now(&fake, &mon, lt("2026-12-03T08:00:00-08:00"), false)
        .await
        .unwrap();
    let now = lt("2026-12-03T08:59:30-08:00");
    let ticks: Vec<_> = (0..32).map(|_| live::tick(&fake, &mon, now)).collect();
    futures_util::future::join_all(ticks).await;
    assert_eq!(fake.starts(), 1);
}

#[tokio::test]
async fn concurrent_plans_make_one_plan() {
    let fake = Fake::new(true).await;
    *fake.events.lock() = Ok(day_events());
    let mon = Monitor::default();
    let now = lt("2026-12-03T08:00:00-08:00");
    let runs: Vec<_> = (0..8)
        .map(|_| live::plan_now(&fake, &mon, now, false))
        .collect();
    for r in futures_util::future::join_all(runs).await {
        assert_eq!(r.unwrap().len(), 2);
    }
    assert_eq!(
        store::load_day(fake.pool(), "2026-12-03")
            .await
            .unwrap()
            .len(),
        2
    );
}

#[tokio::test]
async fn a_failed_start_is_missed_and_said() {
    let fake = Fake::new(true).await;
    *fake.events.lock() = Ok(day_events());
    *fake.start_result.lock() = Err(StartError::Mic);
    let mon = Monitor::default();
    live::tick(&fake, &mon, lt("2026-12-03T08:00:00-08:00")).await;
    live::tick(&fake, &mon, lt("2026-12-03T08:59:00-08:00")).await;
    let a = store::load_day(fake.pool(), "2026-12-03")
        .await
        .unwrap()
        .into_iter()
        .find(|i| i.title == "Design review")
        .unwrap();
    assert_eq!(
        (a.state, a.reason),
        (ItemState::Missed, Some(MissReason::Mic))
    );
    assert_eq!(
        fake.notes.lock().last().unwrap().clone(),
        (
            "Couldn't record Design review".to_string(),
            "Microphone access is off".to_string()
        )
    );
    // Missed is final: no retry
    live::tick(&fake, &mon, lt("2026-12-03T09:00:00-08:00")).await;
    assert_eq!(fake.starts(), 1);
}

#[tokio::test]
async fn the_owners_recording_wins() {
    let fake = Fake::new(true).await;
    *fake.events.lock() = Ok(day_events());
    *fake.active.lock() = Active::Recording {
        meeting_id: "mine".into(),
        started_by: None,
        plan_item_id: None,
    };
    let mon = Monitor::default();
    live::tick(&fake, &mon, lt("2026-12-03T08:00:00-08:00")).await;
    live::tick(&fake, &mon, lt("2026-12-03T08:59:00-08:00")).await;
    assert_eq!(fake.starts(), 0);
    assert_eq!(
        fake.stops.load(Ordering::SeqCst),
        0,
        "never stopped by Today"
    );
    let a = store::load_day(fake.pool(), "2026-12-03")
        .await
        .unwrap()
        .into_iter()
        .find(|i| i.title == "Design review")
        .unwrap();
    assert_eq!(
        (a.state, a.reason),
        (ItemState::Missed, Some(MissReason::BusyUser))
    );
    assert_eq!(fake.notes.lock().last().unwrap().1, "You were recording");
}

#[tokio::test]
async fn back_to_back_switches() {
    let fake = Fake::new(true).await;
    let mut events = day_events();
    events.push(with_link(ev(
        "b",
        "Next one",
        "2026-12-03T18:00:00Z",
        "2026-12-03T18:30:00Z",
    )));
    *fake.events.lock() = Ok(events);
    let mon = Monitor::default();
    live::tick(&fake, &mon, lt("2026-12-03T08:00:00-08:00")).await;
    let a = store::load_day(fake.pool(), "2026-12-03")
        .await
        .unwrap()
        .into_iter()
        .find(|i| i.title == "Design review")
        .unwrap();
    assert!(store::cas_start(fake.pool(), &a.id, Utc::now())
        .await
        .unwrap());
    *fake.active.lock() = Active::Recording {
        meeting_id: "m-a".into(),
        started_by: Some("today".into()),
        plan_item_id: Some(a.id),
    };
    live::tick(&fake, &mon, lt("2026-12-03T09:59:00-08:00")).await;
    assert_eq!(fake.stops.load(Ordering::SeqCst), 1);
    assert_eq!(fake.starts(), 1);
    assert_eq!(fake.starts.lock()[0].event_id.as_deref(), Some("EV-b"));
}

#[tokio::test]
async fn a_calendar_failure_retries_later_not_every_tick() {
    let fake = Fake::new(true).await;
    *fake.events.lock() = Err(TodayError::CalendarDenied);
    let mon = Monitor::default();
    live::tick(&fake, &mon, lt("2026-12-03T08:00:00-08:00")).await;
    assert_eq!(fake.reads.load(Ordering::SeqCst), 1);
    assert_eq!(
        fake.setting(LAST_PLAN_DAY_SETTING).await,
        None,
        "the next trigger retries"
    );
    live::tick(&fake, &mon, lt("2026-12-03T08:00:05-08:00")).await;
    assert_eq!(fake.reads.load(Ordering::SeqCst), 1, "ticks back off");
    mon.note_front();
    live::tick(&fake, &mon, lt("2026-12-03T08:00:10-08:00")).await;
    assert_eq!(
        fake.reads.load(Ordering::SeqCst),
        2,
        "the window coming to the front retries"
    );
    *fake.events.lock() = Ok(day_events());
    live::tick(&fake, &mon, lt("2026-12-03T08:06:00-08:00")).await;
    assert_eq!(
        fake.setting(LAST_PLAN_DAY_SETTING).await.as_deref(),
        Some("2026-12-03")
    );
}

#[tokio::test]
async fn no_title_attendee_or_notebook_in_the_logs() {
    assert!(
        crate::test_log::install(),
        "the capture logger is the only one in tests"
    );
    let fake = Fake::new(true).await;
    let secret = with_attendee(
        with_link(ev(
            "q",
            "Secret Merger QX7",
            "2026-12-03T17:00:00Z",
            "2026-12-03T18:00:00Z",
        )),
        "zelda.qx7@acme.com",
        "Zelda QX7",
    );
    *fake.events.lock() = Ok(vec![secret]);
    sqlx::query("INSERT INTO meetings (id, title, started_at, class_name) VALUES ('old', 'Secret Merger QX7', ?, 'Notebook QX7')")
        .bind(t("2026-11-26T17:00:00Z").to_rfc3339())
        .execute(fake.pool())
        .await
        .unwrap();
    let mon = Monitor::default();
    live::tick(&fake, &mon, lt("2026-12-03T08:00:00-08:00")).await;
    live::tick(&fake, &mon, lt("2026-12-03T08:59:00-08:00")).await;
    assert_eq!(fake.starts(), 1);
    let item = store::load_day(fake.pool(), "2026-12-03").await.unwrap()[0].clone();
    assert_eq!(item.notebook.as_deref(), Some("Notebook QX7"));
    assert!(
        !fake.notes.lock().is_empty(),
        "notifications carry titles; logs don't"
    );
    let lines = crate::test_log::lines();
    assert!(
        lines
            .iter()
            .any(|l| l.contains("Today: plan for 2026-12-03")),
        "{:?}",
        lines
    );
    for l in &lines {
        assert!(
            !l.contains("QX7") && !l.to_lowercase().contains("zelda"),
            "a title, attendee or notebook was logged: {}",
            l
        );
    }
}
