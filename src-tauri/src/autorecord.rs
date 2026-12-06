//! Today (docs/AUTO_RECORDING.md §5.1-5.4, §6.2-6.5): once a day the
//! calendar becomes a list of the day's meetings, each with **Record**,
//! **Record on** and **Screens**; ticked meetings record by themselves.
//!
//! - The pure part (this file's top half) decides: is a plan due
//!   (`plan_due`), what the plan is (`make_plan`, the §5.2 rules and the
//!   merge), what the monitor does now (`due_action`) and which state moves
//!   are legal (`advance`). Every function takes `now`. A Swift twin
//!   (`ios/NoFriction/Today/TodayPlan.swift`) replays the golden fixtures the
//!   tests write to `ios/NoFrictionTests/TodayFixtures/`.
//! - `store`: the tables (one migration, on `run_migrations`' connection)
//!   and the compare-and-set writes.
//! - `live`: the plan and the start/stop decisions inside the Up next loop.
//!
//! Logs carry ids and counts only: never a title, an attendee or a
//! notebook name (§10.3).

use chrono::{DateTime, Duration, FixedOffset, Timelike, Utc};
use serde::{Deserialize, Serialize};

/// The plan lists at most this many meetings a day (§16.11).
pub const MAX_ITEMS: usize = 40;
/// At most this many standing rules (§12).
pub const MAX_RULES: usize = 200;
/// Titles are stored cut to this many characters (§12).
pub const MAX_TITLE: usize = 200;
/// "Recorded before" looks back this far (§5.2).
pub const PAST_DAYS: i64 = 90;
/// A Today recording starts this long before its event (§16.1).
pub const START_EARLY_SECS: i64 = 60;
/// An item learned of late still starts with more than this left (§5.3).
pub const MIN_LEFT_SECS: i64 = 5 * 60;
/// Back to back: the running recording stops when its event ends within this.
pub const SWITCH_WITHIN_SECS: i64 = 2 * 60;
/// The countdown is shown this long after the event's end (§5.3).
pub const HARD_STOP_AFTER_SECS: i64 = 30 * 60;
/// The plan is made by a running app at or after this hour (§5.1 rule 3).
pub const PLAN_HOUR: u32 = 4;
/// A tick this long after the previous one means the Mac slept (§6.7).
pub const SLEEP_GAP_SECS: i64 = 30;
/// A Missed item whose last tick was this long ago missed it asleep (§6.4).
pub const ASLEEP_GAP_SECS: i64 = 60;

// Settings keys (§6.2)
pub const ENABLED_SETTING: &str = "autorecord_enabled";
pub const NOTICE_SETTING: &str = "autorecord_notice_accepted";
pub const LAST_PLAN_DAY_SETTING: &str = "autorecord_last_plan_day";
pub const SCREENS_LINK_SETTING: &str = "today_screens_default_link";
pub const SCREENS_OTHER_SETTING: &str = "today_screens_default_other";

/// Emitted when the day's list changed (no payload: the UI calls `today_get`).
pub const CHANGED_EVENT: &str = "today_changed";

// ═══════════════════════════════════════════════════════════════════════════
// Types (wire and stored format: snake_case strings)
// ═══════════════════════════════════════════════════════════════════════════

macro_rules! str_enum {
    ($(#[$m:meta])* $name:ident { $($variant:ident = $s:literal),+ $(,)? }) => {
        $(#[$m])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
        #[serde(rename_all = "snake_case")]
        pub enum $name { $($variant),+ }
        impl $name {
            pub fn as_str(self) -> &'static str {
                match self { $($name::$variant => $s),+ }
            }
            pub fn parse(s: &str) -> Option<Self> {
                match s { $($s => Some($name::$variant),)+ _ => None }
            }
        }
    };
}

str_enum!(
    /// Where an item is in its life (§18.1 state machine).
    ItemState { Planned = "planned", Recording = "recording", Recorded = "recorded", Missed = "missed", Canceled = "canceled" }
);
str_enum!(
    /// What screens a Today recording captures (§6.6, §7.4).
    Screens { None = "none", Whole = "whole", Window = "window", Ask = "ask" }
);
str_enum!(
    /// Which device records an item (§5.4).
    RecordOn { Mac = "mac", Iphone = "iphone", Watch = "watch" }
);
str_enum!(
    /// Why an item's Record switch is what it is (§5.2).
    Why { Rule = "rule", Declined = "declined", RecordedBefore = "recorded_before", CallLink = "call_link", Picked = "picked", None = "none" }
);
str_enum!(
    /// Why a planned item didn't record (§11).
    MissReason { BusyUser = "busy_user", Overlap = "overlap", Asleep = "asleep", Mic = "mic", Model = "model", StartFailed = "start_failed" }
);
str_enum!(
    /// What a standing rule matches (E1).
    RuleKind { Series = "series", Person = "person", CallLink = "call_link" }
);
str_enum!(
    RuleAction { Always = "always", Never = "never" }
);

impl MissReason {
    /// The reason line the owner sees (§11).
    pub fn label(self) -> &'static str {
        match self {
            MissReason::BusyUser => "You were recording",
            MissReason::Overlap => "Another meeting was recording",
            MissReason::Asleep => "noFriction wasn't running or the Mac was asleep",
            MissReason::Mic => "Microphone access is off",
            MissReason::Model => "Download the speech model",
            MissReason::StartFailed => "Couldn't start recording",
        }
    }
}

/// `EKParticipantStatus.declined`
pub const STATUS_DECLINED: i64 = 3;

/// A person on an event other than you.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Attendee {
    /// Lowercased
    pub email: String,
    #[serde(default)]
    pub name: Option<String>,
}

/// A calendar event as the plan sees it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PlanEvent {
    /// EventKit `eventIdentifier` (this device only)
    pub event_id: String,
    /// `calendarItemExternalIdentifier` (the same on every device)
    #[serde(default)]
    pub external_id: Option<String>,
    pub title: String,
    pub start: DateTime<Utc>,
    pub end: DateTime<Utc>,
    #[serde(default)]
    pub all_day: bool,
    #[serde(default)]
    pub meeting_url: Option<String>,
    /// Your own `participantStatus`, when you're on the invite
    #[serde(default)]
    pub self_status: Option<i64>,
    /// The other attendees
    #[serde(default)]
    pub attendees: Vec<Attendee>,
}

impl From<&crate::calendar_client::CalendarEventNative> for PlanEvent {
    fn from(e: &crate::calendar_client::CalendarEventNative) -> Self {
        PlanEvent {
            event_id: e.event_id.clone(),
            external_id: e.external_id.clone().filter(|x| !x.trim().is_empty()),
            title: e.title.clone(),
            start: e.start_time,
            end: e.end_time,
            all_day: e.is_all_day,
            meeting_url: e.meeting_url.clone(),
            self_status: e.self_status,
            attendees: e
                .participants
                .iter()
                .filter(|p| !p.is_self)
                .map(|p| Attendee {
                    email: p.email.to_lowercase(),
                    name: p.name.clone(),
                })
                .collect(),
        }
    }
}

/// A recording of the last 90 days (§6.3 `past`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PastRecording {
    #[serde(default)]
    pub calendar_event_id: Option<String>,
    pub title: String,
    pub started_at: DateTime<Utc>,
    #[serde(default)]
    pub recording_kind: Option<String>,
    #[serde(default)]
    pub notebook: Option<String>,
}

/// A standing rule (E1).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Rule {
    pub id: String,
    pub sync_id: String,
    pub kind: RuleKind,
    /// Series: the external id or event id; person: the lowercased email; call link: ""
    pub value: String,
    pub label: String,
    pub action: RuleAction,
    pub record_on: RecordOn,
    pub screens: Screens,
    pub created_at: DateTime<Utc>,
    pub modified_at: DateTime<Utc>,
}

/// One meeting of the day's plan (`autorecord_plan_items`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PlanItem {
    pub id: String,
    pub sync_id: String,
    pub day: String,
    pub event_key: String,
    pub event_id: Option<String>,
    pub title: String,
    pub start_at: DateTime<Utc>,
    pub end_at: DateTime<Utc>,
    pub meeting_url: Option<String>,
    pub record: bool,
    pub record_on: RecordOn,
    pub screens: Screens,
    pub why: Why,
    pub user_set: bool,
    pub recording_kind: Option<String>,
    pub notebook: Option<String>,
    pub state: ItemState,
    pub reason: Option<MissReason>,
    pub meeting_id: Option<String>,
    pub modified_at: DateTime<Utc>,
}

// ═══════════════════════════════════════════════════════════════════════════
// plan_due (§5.1)
// ═══════════════════════════════════════════════════════════════════════════

/// What happened that could make the day's plan.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Trigger {
    /// The app launched
    Launch,
    /// The window was shown or focused (iOS: `scenePhase == .active`)
    Front,
    /// A monitor tick of the running app: did the Mac just wake, is the user active
    Tick { woke: bool, active: bool },
    /// The iOS background refresh task ran
    Refresh,
}

/// `YYYY-MM-DD` of a local moment.
pub fn local_day(now_local: DateTime<FixedOffset>) -> String {
    now_local.format("%Y-%m-%d").to_string()
}

/// Should this trigger make the plan for `now_local`'s day? Once per local
/// day: a stored day other than today (older, or in the future after the
/// clock moved back) means today's plan wasn't made. A running app plans at
/// the first wake or activity at or after 04:00.
pub fn plan_due(
    last_plan_day: Option<&str>,
    now_local: DateTime<FixedOffset>,
    trigger: Trigger,
) -> bool {
    if last_plan_day == Some(local_day(now_local).as_str()) {
        return false;
    }
    match trigger {
        Trigger::Launch | Trigger::Front => true,
        Trigger::Tick { woke, active } => now_local.hour() >= PLAN_HOUR && (woke || active),
        Trigger::Refresh => now_local.hour() >= PLAN_HOUR,
    }
}

// ═══════════════════════════════════════════════════════════════════════════
// event_key and make_plan (§5.2, §6.2, §6.3)
// ═══════════════════════════════════════════════════════════════════════════

/// The cross-device key: `x:<external id>@<start minute UTC>` when EventKit
/// has an external identifier, else `l:<event id>@<start minute UTC>`.
pub fn event_key(external_id: Option<&str>, event_id: &str, start: DateTime<Utc>) -> String {
    let minute = start.format("%Y-%m-%dT%H:%MZ");
    match external_id.map(str::trim).filter(|x| !x.is_empty()) {
        Some(x) => format!("x:{}@{}", x, minute),
        None => format!("l:{}@{}", event_id, minute),
    }
}

/// The key without its start minute: the same event after it moved.
fn key_identity(key: &str) -> &str {
    key.rsplit_once('@').map(|(id, _)| id).unwrap_or(key)
}

fn key_of(e: &PlanEvent) -> String {
    event_key(e.external_id.as_deref(), &e.event_id, e.start)
}

/// Trimmed, at most `MAX_TITLE` characters.
pub fn clean_title(title: &str) -> String {
    title
        .trim()
        .chars()
        .take(MAX_TITLE)
        .collect::<String>()
        .trim_end()
        .to_string()
}

/// What the plan is made in.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PlanContext {
    /// The plan's local day, `YYYY-MM-DD`
    pub day: String,
    /// Its local 00:00 and the next day's 00:00 (DST-aware, from the caller)
    pub day_start: DateTime<FixedOffset>,
    pub day_end: DateTime<FixedOffset>,
    pub now: DateTime<Utc>,
    /// The device making the plan
    pub device: RecordOn,
    /// Synced with the other device (E2)
    pub paired: bool,
    /// Screens for an event with a call link, and for one without
    pub screens_link: Screens,
    pub screens_other: Screens,
}

/// The plan and how many of the day's events didn't fit ("+N more").
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PlanOutcome {
    pub items: Vec<PlanItem>,
    pub more: usize,
}

/// What the rules say for an event the owner hasn't set by hand.
#[derive(Debug, Clone, PartialEq)]
struct Pick {
    record: bool,
    why: Why,
    record_on: RecordOn,
    screens: Screens,
    recording_kind: Option<String>,
    notebook: Option<String>,
}

fn rule_matches(rule: &Rule, e: &PlanEvent) -> bool {
    match rule.kind {
        RuleKind::Series => {
            !rule.value.is_empty()
                && (e.external_id.as_deref() == Some(rule.value.as_str())
                    || e.event_id == rule.value)
        }
        RuleKind::Person => e
            .attendees
            .iter()
            .any(|a| a.email.eq_ignore_ascii_case(&rule.value)),
        RuleKind::CallLink => e.meeting_url.is_some(),
    }
}

/// A series rule beats a person rule beats the call-link rule.
fn rule_rank(kind: RuleKind) -> u8 {
    match kind {
        RuleKind::Series => 0,
        RuleKind::Person => 1,
        RuleKind::CallLink => 2,
    }
}

/// Without sync the device records its own items (an iPhone may name its watch).
fn device_for(wanted: RecordOn, ctx: &PlanContext) -> RecordOn {
    if ctx.paired || (ctx.device == RecordOn::Iphone && wanted == RecordOn::Watch) {
        wanted
    } else {
        ctx.device
    }
}

fn same_title(a: &str, b: &str) -> bool {
    let (a, b) = (a.trim(), b.trim());
    !a.is_empty() && a.to_lowercase() == b.to_lowercase()
}

fn pick(e: &PlanEvent, past: &[PastRecording], rules: &[Rule], ctx: &PlanContext) -> Pick {
    let has_link = e.meeting_url.is_some();
    let default_on = if ctx.paired {
        if has_link {
            RecordOn::Mac
        } else {
            RecordOn::Iphone
        }
    } else {
        ctx.device
    };
    let since = ctx.now - Duration::days(PAST_DAYS);
    // Most recent recording of this series or title, in the last 90 days
    let last = past
        .iter()
        .filter(|p| p.started_at >= since && p.started_at <= ctx.now)
        .filter(|p| {
            p.calendar_event_id.as_deref() == Some(e.event_id.as_str())
                || same_title(&p.title, &e.title)
        })
        .max_by_key(|p| p.started_at);
    let mut out = Pick {
        record: false,
        why: Why::None,
        record_on: default_on,
        screens: if has_link {
            ctx.screens_link
        } else {
            ctx.screens_other
        },
        recording_kind: Some(
            last.and_then(|p| p.recording_kind.as_deref())
                .and_then(crate::recording_kind::RecordingKind::parse)
                .unwrap_or_default()
                .as_str()
                .to_string(),
        ),
        notebook: last
            .and_then(|p| p.notebook.clone())
            .filter(|n| !n.trim().is_empty()),
    };
    let mut matching: Vec<&Rule> = rules.iter().filter(|r| rule_matches(r, e)).collect();
    matching.sort_by(|a, b| {
        rule_rank(a.kind)
            .cmp(&rule_rank(b.kind))
            .then(a.created_at.cmp(&b.created_at))
            .then(a.id.cmp(&b.id))
    });
    if matching.iter().any(|r| r.action == RuleAction::Never) {
        out.why = Why::Rule;
    } else if e.self_status == Some(STATUS_DECLINED) {
        out.why = Why::Declined;
    } else if let Some(r) = matching.iter().find(|r| r.action == RuleAction::Always) {
        out.record = true;
        out.why = Why::Rule;
        out.record_on = device_for(r.record_on, ctx);
        out.screens = r.screens;
    } else if last.is_some() {
        out.record = true;
        out.why = Why::RecordedBefore;
    } else if has_link {
        out.record = true;
        out.why = Why::CallLink;
    }
    out
}

fn apply_pick(item: &mut PlanItem, p: Pick) {
    item.record = p.record;
    item.why = p.why;
    item.record_on = p.record_on;
    item.screens = p.screens;
    item.recording_kind = p.recording_kind;
    item.notebook = p.notebook;
}

/// Refresh an existing item from its event: a planned (or canceled, now
/// back) item takes the event's new title, times and link, and the rules'
/// values unless the owner set it by hand. Started items are history.
fn merge_existing(item: &PlanItem, e: &PlanEvent, p: Pick, ctx: &PlanContext) -> PlanItem {
    let mut it = item.clone();
    let declined = e.self_status == Some(STATUS_DECLINED);
    if it.state == ItemState::Planned && declined && it.why != Why::Declined {
        // Declined after the plan was made: it left the day
        it.state = ItemState::Canceled;
    } else if matches!(it.state, ItemState::Planned)
        || (it.state == ItemState::Canceled && !declined)
    {
        if it.state == ItemState::Canceled {
            it.state =
                advance(ItemState::Canceled, ItemState::Planned).unwrap_or(ItemState::Planned);
            it.reason = None;
        }
        it.event_key = key_of(e);
        it.event_id = Some(e.event_id.clone());
        it.title = clean_title(&e.title);
        it.start_at = e.start;
        it.end_at = e.end;
        it.meeting_url = e.meeting_url.clone();
        if !it.user_set {
            apply_pick(&mut it, p);
        }
    }
    if it != *item {
        it.modified_at = ctx.now;
    }
    it
}

/// The day's plan: the §5.2 rules for new events, merged with `existing`
/// (the day's items as stored). Items are matched by `event_key`, then by
/// the event's identity (a moved event keeps its item); an item whose event
/// left the day is Canceled unless it already started. `new_id` makes the
/// ids of new items (an id, then a sync id).
pub fn make_plan(
    events: &[PlanEvent],
    past: &[PastRecording],
    rules: &[Rule],
    existing: &[PlanItem],
    ctx: &PlanContext,
    new_id: &mut dyn FnMut() -> String,
) -> PlanOutcome {
    let (day_start, day_end) = (
        ctx.day_start.with_timezone(&Utc),
        ctx.day_end.with_timezone(&Utc),
    );
    let mut in_day: Vec<&PlanEvent> = events
        .iter()
        .filter(|e| !e.all_day && e.start < day_end && e.end > day_start && e.end > e.start)
        .collect();
    in_day.sort_by(|a, b| a.start.cmp(&b.start).then(a.event_id.cmp(&b.event_id)));
    // The same event in two calendars has one key: keep the first
    let mut seen = std::collections::HashSet::new();
    in_day.retain(|e| seen.insert(key_of(e)));
    let more = in_day.len().saturating_sub(MAX_ITEMS);

    let olds: Vec<&PlanItem> = existing.iter().filter(|i| i.day == ctx.day).collect();
    let mut taken = vec![false; olds.len()];
    let mut matched: Vec<Option<usize>> = vec![None; in_day.len()];
    // Exact key first, then the same event at another time
    for (i, e) in in_day.iter().enumerate() {
        let k = key_of(e);
        if let Some(j) = (0..olds.len()).find(|&j| !taken[j] && olds[j].event_key == k) {
            taken[j] = true;
            matched[i] = Some(j);
        }
    }
    for (i, e) in in_day.iter().enumerate() {
        if matched[i].is_some() {
            continue;
        }
        let k = key_of(e);
        if let Some(j) = (0..olds.len())
            .find(|&j| !taken[j] && key_identity(&olds[j].event_key) == key_identity(&k))
        {
            taken[j] = true;
            matched[i] = Some(j);
        }
    }

    let mut items = Vec::new();
    for (i, e) in in_day.iter().enumerate() {
        let p = pick(e, past, rules, ctx);
        match matched[i] {
            Some(j) => items.push(merge_existing(olds[j], e, p, ctx)),
            None if i < MAX_ITEMS => {
                let id = new_id();
                let sync_id = new_id();
                let mut it = PlanItem {
                    id,
                    sync_id,
                    day: ctx.day.clone(),
                    event_key: key_of(e),
                    event_id: Some(e.event_id.clone()),
                    title: clean_title(&e.title),
                    start_at: e.start,
                    end_at: e.end,
                    meeting_url: e.meeting_url.clone(),
                    record: false,
                    record_on: ctx.device,
                    screens: Screens::None,
                    why: Why::None,
                    user_set: false,
                    recording_kind: None,
                    notebook: None,
                    state: ItemState::Planned,
                    reason: None,
                    meeting_id: None,
                    modified_at: ctx.now,
                };
                apply_pick(&mut it, p);
                items.push(it);
            }
            None => {}
        }
    }
    for (j, old) in olds.iter().enumerate() {
        if taken[j] {
            continue;
        }
        let mut it = (*old).clone();
        if it.state == ItemState::Planned {
            it.state = ItemState::Canceled;
            it.modified_at = ctx.now;
        }
        items.push(it);
    }
    items.sort_by(|a, b| {
        a.start_at
            .cmp(&b.start_at)
            .then(a.title.cmp(&b.title))
            .then(a.id.cmp(&b.id))
    });
    PlanOutcome { items, more }
}

/// The §5.1 notification for a new plan: ("Today: 4 meetings, 3 will
/// record", "Click to change."). None with no meetings.
pub fn plan_notice(items: &[PlanItem], device: RecordOn) -> Option<(String, String)> {
    let live: Vec<&PlanItem> = items
        .iter()
        .filter(|i| i.state != ItemState::Canceled)
        .collect();
    if live.is_empty() {
        return None;
    }
    let will = live
        .iter()
        .filter(|i| {
            i.record
                && i.record_on == device
                && matches!(i.state, ItemState::Planned | ItemState::Recording)
        })
        .count();
    let n = live.len();
    Some((
        format!(
            "Today: {} meeting{}, {} will record",
            n,
            if n == 1 { "" } else { "s" },
            will
        ),
        "Click to change.".to_string(),
    ))
}

// ═══════════════════════════════════════════════════════════════════════════
// due_action (§5.3, §6.4)
// ═══════════════════════════════════════════════════════════════════════════

/// What is recording now, as Today sees it (§6.4: Always on is nothing).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ActiveRecording {
    None,
    AlwaysOn,
    /// A recording the owner (or Up next) started: never stopped by Today
    Owner,
    /// A Today recording. `meeting_id` is None for one started this tick.
    Today {
        item_id: String,
        event_key: String,
        meeting_id: Option<String>,
        end_at: DateTime<Utc>,
    },
}

/// What the monitor does this tick.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
pub enum DueAction {
    Start {
        item_id: String,
    },
    /// Back to back: stop `from_meeting_id`, then start `to_item_id`
    Switch {
        from_meeting_id: String,
        to_item_id: String,
    },
    /// `with_item_id`: the item that was recording (double-booked)
    Miss {
        item_id: String,
        reason: MissReason,
        with_item_id: Option<String>,
    },
    /// Past the event's end + 30 min: show the countdown
    HardStop {
        meeting_id: String,
    },
}

/// The actions for `items` (the day's plan) at `now`. At most one Start or
/// Switch; a meeting starting with another already due is double-booked.
pub fn due_action(
    items: &[PlanItem],
    now: DateTime<Utc>,
    active: &ActiveRecording,
    device: RecordOn,
    last_tick: Option<DateTime<Utc>>,
) -> Vec<DueAction> {
    let mut out = Vec::new();
    let mut active = active.clone();
    if let ActiveRecording::Today {
        meeting_id: Some(m),
        end_at,
        ..
    } = &active
    {
        if now >= *end_at + Duration::seconds(HARD_STOP_AFTER_SECS) {
            out.push(DueAction::HardStop {
                meeting_id: m.clone(),
            });
        }
    }
    let asleep = last_tick.map_or(true, |t| now - t > Duration::seconds(ASLEEP_GAP_SECS));
    let mut due: Vec<&PlanItem> = items
        .iter()
        .filter(|i| i.state == ItemState::Planned && i.record && i.record_on == device)
        .filter(|i| now >= i.start_at - Duration::seconds(START_EARLY_SECS))
        .collect();
    due.sort_by(|a, b| a.start_at.cmp(&b.start_at).then(a.id.cmp(&b.id)));
    for it in due {
        if now >= it.end_at - Duration::seconds(MIN_LEFT_SECS) {
            let reason = if asleep {
                MissReason::Asleep
            } else {
                MissReason::StartFailed
            };
            out.push(DueAction::Miss {
                item_id: it.id.clone(),
                reason,
                with_item_id: None,
            });
            continue;
        }
        let start_here = ActiveRecording::Today {
            item_id: it.id.clone(),
            event_key: it.event_key.clone(),
            meeting_id: None,
            end_at: it.end_at,
        };
        match &active {
            ActiveRecording::None | ActiveRecording::AlwaysOn => {
                out.push(DueAction::Start {
                    item_id: it.id.clone(),
                });
                active = start_here;
            }
            ActiveRecording::Owner => {
                out.push(DueAction::Miss {
                    item_id: it.id.clone(),
                    reason: MissReason::BusyUser,
                    with_item_id: None,
                });
            }
            ActiveRecording::Today {
                item_id,
                event_key,
                meeting_id,
                end_at,
            } => {
                if key_identity(event_key) == key_identity(&it.event_key) {
                    // The same event on yesterday's plan is recording it
                    continue;
                }
                match meeting_id {
                    Some(m) if *end_at - now <= Duration::seconds(SWITCH_WITHIN_SECS) => {
                        out.push(DueAction::Switch {
                            from_meeting_id: m.clone(),
                            to_item_id: it.id.clone(),
                        });
                        active = start_here;
                    }
                    _ => out.push(DueAction::Miss {
                        item_id: it.id.clone(),
                        reason: MissReason::Overlap,
                        with_item_id: Some(item_id.clone()),
                    }),
                }
            }
        }
    }
    out
}

// ═══════════════════════════════════════════════════════════════════════════
// advance (§12.1: state only moves forward)
// ═══════════════════════════════════════════════════════════════════════════

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IllegalMove {
    pub from: ItemState,
    pub to: ItemState,
}

impl std::fmt::Display for IllegalMove {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "can't go from {} to {}",
            self.from.as_str(),
            self.to.as_str()
        )
    }
}

/// `to` if moving there is legal: planned → recording | missed | canceled,
/// recording → recorded | missed (the start failed), canceled → planned (the
/// event came back). Everything else, staying put included, is refused.
pub fn advance(from: ItemState, to: ItemState) -> Result<ItemState, IllegalMove> {
    use ItemState::*;
    match (from, to) {
        (Planned, Recording)
        | (Planned, Missed)
        | (Planned, Canceled)
        | (Recording, Recorded)
        | (Recording, Missed)
        | (Canceled, Planned) => Ok(to),
        _ => Err(IllegalMove { from, to }),
    }
}

// ═══════════════════════════════════════════════════════════════════════════
// Today across devices (§9): the sync merge, pure (SyncMerge.swift twins it)
// ═══════════════════════════════════════════════════════════════════════════

/// Plan items older than this many days are deleted on both devices.
pub const SYNC_KEEP_DAYS: i64 = 30;

/// Can `to` be reached from `from` by legal moves ([`advance`])?
pub fn reachable(from: ItemState, to: ItemState) -> bool {
    let mut seen = vec![from];
    let mut next = vec![from];
    while let Some(s) = next.pop() {
        for t in [
            ItemState::Planned,
            ItemState::Recording,
            ItemState::Recorded,
            ItemState::Missed,
            ItemState::Canceled,
        ] {
            if advance(s, t).is_ok() && !seen.contains(&t) {
                if t == to {
                    return true;
                }
                seen.push(t);
                next.push(t);
            }
        }
    }
    false
}

/// The state two copies of an item end with: only forward. A state the
/// other can't reach from is kept whatever `mod` says; Recorded beats
/// Missed; when each can reach the other (planned and canceled), the newer
/// copy (`incoming_newer`) decides.
pub fn merge_state(local: ItemState, incoming: ItemState, incoming_newer: bool) -> ItemState {
    use ItemState::*;
    if local == incoming {
        return local;
    }
    // A recording exists: Recorded beats Missed whichever is newer
    if matches!((local, incoming), (Recorded, Missed) | (Missed, Recorded)) {
        return Recorded;
    }
    match (reachable(local, incoming), reachable(incoming, local)) {
        (true, false) => incoming,
        (false, true) => local,
        _ if incoming_newer => incoming,
        _ => local,
    }
}

/// Merge a peer's copy of an item into this device's: last writer wins by
/// `modified_at` (`incoming_wins_tie`: the iPhone's copy wins a tie, so the
/// Mac passes true and the iPhone false); `state` only moves forward. The
/// id and the calendar event id stay this device's; a recording link is
/// never lost.
pub fn merge_synced(local: &PlanItem, incoming: &PlanItem, incoming_wins_tie: bool) -> PlanItem {
    let newer = incoming.modified_at > local.modified_at
        || (incoming.modified_at == local.modified_at && incoming_wins_tie);
    let mut out = if newer {
        incoming.clone()
    } else {
        local.clone()
    };
    out.id = local.id.clone();
    out.sync_id = local.sync_id.clone();
    out.event_id = local.event_id.clone();
    out.state = merge_state(local.state, incoming.state, newer);
    out.reason = if out.state == incoming.state && out.state != local.state {
        incoming.reason
    } else if out.state == local.state && out.state != incoming.state {
        local.reason
    } else if newer {
        incoming.reason
    } else {
        local.reason
    };
    out.meeting_id = incoming
        .meeting_id
        .clone()
        .or_else(|| local.meeting_id.clone());
    out.modified_at = local.modified_at.max(incoming.modified_at);
    out
}

/// Two items for one meeting (`day` + `event_key`, different sync ids; both
/// devices planned before they synced): true if `a` is kept and `b` becomes
/// a gone. The one the owner set by hand, else the later `modified_at`, else
/// the smaller sync id (so both devices pick the same one).
pub fn keeps_first(a: &PlanItem, b: &PlanItem) -> bool {
    if a.user_set != b.user_set {
        return a.user_set;
    }
    if a.modified_at != b.modified_at {
        return a.modified_at > b.modified_at;
    }
    a.sync_id <= b.sync_id
}

/// The first day kept (`YYYY-MM-DD`): days before it are pruned.
pub fn keep_from_day(today: &str) -> Option<String> {
    let d = chrono::NaiveDate::parse_from_str(today, "%Y-%m-%d").ok()?;
    Some(
        (d - Duration::days(SYNC_KEEP_DAYS))
            .format("%Y-%m-%d")
            .to_string(),
    )
}

// ═══════════════════════════════════════════════════════════════════════════
// Errors (§11: typed, Display = the wire code)
// ═══════════════════════════════════════════════════════════════════════════

#[derive(Debug, Clone, PartialEq)]
pub enum TodayError {
    NotFound,
    /// The field that failed (`record`, `record_on`, `screens`, `kind`, `rule`)
    Invalid(&'static str),
    AlreadyStarted,
    NoticeRequired,
    /// What is at its limit (`rules`)
    Limit(&'static str),
    CalendarDenied,
    Calendar(String),
    Db(String),
    NotReady,
}

impl std::fmt::Display for TodayError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            TodayError::NotFound => write!(f, "NOT_FOUND: that meeting isn't on today's list"),
            TodayError::Invalid(field) => write!(f, "INVALID: {}", field),
            TodayError::AlreadyStarted => {
                write!(f, "ALREADY_STARTED: that meeting already started")
            }
            TodayError::NoticeRequired => {
                write!(f, "NOTICE_REQUIRED: the notice must be accepted first")
            }
            TodayError::Limit(what) => write!(f, "LIMIT: {}", what),
            TodayError::CalendarDenied => {
                write!(f, "CALENDAR_DENIED: noFriction can't read your calendar")
            }
            TodayError::Calendar(why) => {
                write!(f, "CALENDAR_ERROR: Couldn't read your calendar ({})", why)
            }
            TodayError::Db(why) => write!(f, "DB_ERROR: {}", why),
            TodayError::NotReady => write!(f, "NOT_READY: noFriction is still starting"),
        }
    }
}

impl From<sqlx::Error> for TodayError {
    fn from(e: sqlx::Error) -> Self {
        TodayError::Db(e.to_string())
    }
}

// ═══════════════════════════════════════════════════════════════════════════
// Schema and storage
// ═══════════════════════════════════════════════════════════════════════════

/// The Today tables and the two `meetings` columns (§6.2). Additive; runs on
/// `run_migrations`' one connection.
pub async fn ensure_schema(conn: &mut sqlx::SqliteConnection) -> Result<(), sqlx::Error> {
    for sql in [
        "CREATE TABLE IF NOT EXISTS autorecord_plan_items (
            id TEXT PRIMARY KEY,
            sync_id TEXT NOT NULL UNIQUE,
            day TEXT NOT NULL,
            event_key TEXT NOT NULL,
            event_id TEXT,
            title TEXT NOT NULL,
            start_at TEXT NOT NULL, end_at TEXT NOT NULL,
            meeting_url TEXT,
            record INTEGER NOT NULL,
            record_on TEXT NOT NULL,
            screens TEXT NOT NULL,
            why TEXT NOT NULL,
            user_set INTEGER NOT NULL DEFAULT 0,
            recording_kind TEXT, notebook TEXT,
            state TEXT NOT NULL,
            reason TEXT,
            meeting_id TEXT REFERENCES meetings(id) ON DELETE SET NULL,
            modified_at TEXT NOT NULL,
            UNIQUE(day, event_key)
        )",
        "CREATE INDEX IF NOT EXISTS idx_plan_items_day ON autorecord_plan_items(day, start_at)",
        "CREATE TABLE IF NOT EXISTS autorecord_rules (
            id TEXT PRIMARY KEY, sync_id TEXT NOT NULL UNIQUE,
            kind TEXT NOT NULL,
            value TEXT NOT NULL,
            label TEXT NOT NULL,
            action TEXT NOT NULL,
            record_on TEXT NOT NULL, screens TEXT NOT NULL,
            created_at TEXT NOT NULL, modified_at TEXT NOT NULL,
            UNIQUE(kind, value)
        )",
        "CREATE TABLE IF NOT EXISTS day_notes (
            id TEXT PRIMARY KEY, day TEXT NOT NULL UNIQUE, markdown TEXT NOT NULL,
            model_used TEXT, created_at TEXT NOT NULL, removed_note TEXT
        )",
        "CREATE TABLE IF NOT EXISTS day_note_sources (
            day_note_id TEXT NOT NULL REFERENCES day_notes(id) ON DELETE CASCADE,
            meeting_id TEXT NOT NULL,
            PRIMARY KEY(day_note_id, meeting_id)
        )",
        "CREATE INDEX IF NOT EXISTS idx_day_note_sources_meeting ON day_note_sources(meeting_id)",
    ] {
        sqlx::query(sql).execute(&mut *conn).await?;
    }
    crate::database::ensure_columns(
        conn,
        "meetings",
        &[
            ("started_by", "TEXT"),
            ("plan_item_id", "TEXT"),
            ("opened_at", "TEXT"),
        ],
    )
    .await?;
    Ok(())
}

pub mod store {
    use super::*;
    use sqlx::{Pool, Row, Sqlite};

    /// Stored timestamps: RFC 3339, milliseconds, `Z` (so they compare as text).
    pub fn ts(t: DateTime<Utc>) -> String {
        t.to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
    }

    pub(crate) fn parse_ts(s: &str) -> DateTime<Utc> {
        DateTime::parse_from_rfc3339(s)
            .map(|d| d.with_timezone(&Utc))
            .unwrap_or_else(|_| Utc::now())
    }

    pub(crate) const ITEM_COLUMNS: &str = "id, sync_id, day, event_key, event_id, title, start_at, end_at, meeting_url, record, \
        record_on, screens, why, user_set, recording_kind, notebook, state, reason, meeting_id, modified_at";

    pub(crate) fn item_from_row(r: &sqlx::sqlite::SqliteRow) -> PlanItem {
        PlanItem {
            id: r.get("id"),
            sync_id: r.get("sync_id"),
            day: r.get("day"),
            event_key: r.get("event_key"),
            event_id: r.get("event_id"),
            title: r.get("title"),
            start_at: parse_ts(&r.get::<String, _>("start_at")),
            end_at: parse_ts(&r.get::<String, _>("end_at")),
            meeting_url: r.get("meeting_url"),
            record: r.get::<i64, _>("record") != 0,
            record_on: RecordOn::parse(&r.get::<String, _>("record_on")).unwrap_or(RecordOn::Mac),
            screens: Screens::parse(&r.get::<String, _>("screens")).unwrap_or(Screens::None),
            why: Why::parse(&r.get::<String, _>("why")).unwrap_or(Why::None),
            user_set: r.get::<i64, _>("user_set") != 0,
            recording_kind: r.get("recording_kind"),
            notebook: r.get("notebook"),
            state: ItemState::parse(&r.get::<String, _>("state")).unwrap_or(ItemState::Planned),
            reason: r
                .get::<Option<String>, _>("reason")
                .as_deref()
                .and_then(MissReason::parse),
            meeting_id: r.get("meeting_id"),
            modified_at: parse_ts(&r.get::<String, _>("modified_at")),
        }
    }

    /// The day's items, by start.
    pub async fn load_day(pool: &Pool<Sqlite>, day: &str) -> Result<Vec<PlanItem>, sqlx::Error> {
        let sql = format!(
            "SELECT {} FROM autorecord_plan_items WHERE day = ? ORDER BY start_at, title, id",
            ITEM_COLUMNS
        );
        let rows = sqlx::query(&sql).bind(day).fetch_all(pool).await?;
        Ok(rows.iter().map(item_from_row).collect())
    }

    pub async fn load_item(pool: &Pool<Sqlite>, id: &str) -> Result<Option<PlanItem>, sqlx::Error> {
        let sql = format!(
            "SELECT {} FROM autorecord_plan_items WHERE id = ?",
            ITEM_COLUMNS
        );
        Ok(sqlx::query(&sql)
            .bind(id)
            .fetch_optional(pool)
            .await?
            .as_ref()
            .map(item_from_row))
    }

    pub async fn load_rules(pool: &Pool<Sqlite>) -> Result<Vec<Rule>, sqlx::Error> {
        let rows = sqlx::query(
            "SELECT id, sync_id, kind, value, label, action, record_on, screens, created_at, modified_at \
             FROM autorecord_rules ORDER BY created_at, id",
        )
        .fetch_all(pool)
        .await?;
        Ok(rows
            .iter()
            .filter_map(|r| {
                Some(Rule {
                    id: r.get("id"),
                    sync_id: r.get("sync_id"),
                    kind: RuleKind::parse(&r.get::<String, _>("kind"))?,
                    value: r.get("value"),
                    label: r.get("label"),
                    action: RuleAction::parse(&r.get::<String, _>("action"))?,
                    record_on: RecordOn::parse(&r.get::<String, _>("record_on"))
                        .unwrap_or(RecordOn::Mac),
                    screens: Screens::parse(&r.get::<String, _>("screens"))
                        .unwrap_or(Screens::None),
                    created_at: parse_ts(&r.get::<String, _>("created_at")),
                    modified_at: parse_ts(&r.get::<String, _>("modified_at")),
                })
            })
            .collect())
    }

    /// Add a rule, or change the one with the same kind and value.
    pub async fn upsert_rule(pool: &Pool<Sqlite>, rule: &Rule) -> Result<Rule, sqlx::Error> {
        sqlx::query(
            "INSERT INTO autorecord_rules (id, sync_id, kind, value, label, action, record_on, screens, created_at, modified_at) \
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?) \
             ON CONFLICT(kind, value) DO UPDATE SET label = excluded.label, action = excluded.action, \
             record_on = excluded.record_on, screens = excluded.screens, modified_at = excluded.modified_at",
        )
        .bind(&rule.id)
        .bind(&rule.sync_id)
        .bind(rule.kind.as_str())
        .bind(&rule.value)
        .bind(&rule.label)
        .bind(rule.action.as_str())
        .bind(rule.record_on.as_str())
        .bind(rule.screens.as_str())
        .bind(ts(rule.created_at))
        .bind(ts(rule.modified_at))
        .execute(pool)
        .await?;
        let rules = load_rules(pool).await?;
        rules
            .into_iter()
            .find(|r| r.kind == rule.kind && r.value == rule.value)
            .ok_or(sqlx::Error::RowNotFound)
    }

    pub async fn count_rules(pool: &Pool<Sqlite>) -> Result<i64, sqlx::Error> {
        sqlx::query_scalar("SELECT COUNT(*) FROM autorecord_rules")
            .fetch_one(pool)
            .await
    }

    /// True if a rule was deleted.
    pub async fn delete_rule(pool: &Pool<Sqlite>, id: &str) -> Result<bool, sqlx::Error> {
        Ok(sqlx::query("DELETE FROM autorecord_rules WHERE id = ?")
            .bind(id)
            .execute(pool)
            .await?
            .rows_affected()
            == 1)
    }

    /// Recordings of the last 90 days (titles are compared in Rust).
    pub async fn load_past(
        pool: &Pool<Sqlite>,
        since: DateTime<Utc>,
    ) -> Result<Vec<PastRecording>, sqlx::Error> {
        let rows = sqlx::query(
            "SELECT calendar_event_id, title, started_at, recording_kind, class_name FROM meetings \
             WHERE started_at >= ? ORDER BY started_at DESC",
        )
        .bind(since.to_rfc3339())
        .fetch_all(pool)
        .await?;
        Ok(rows
            .iter()
            .filter_map(|r| {
                let started =
                    DateTime::parse_from_rfc3339(&r.get::<String, _>("started_at")).ok()?;
                Some(PastRecording {
                    calendar_event_id: r.get("calendar_event_id"),
                    title: r.get("title"),
                    started_at: started.with_timezone(&Utc),
                    recording_kind: r.get("recording_kind"),
                    notebook: r.get("class_name"),
                })
            })
            .collect())
    }

    pub(crate) fn bind_item<'q>(
        q: sqlx::query::Query<'q, Sqlite, sqlx::sqlite::SqliteArguments<'q>>,
        it: &'q PlanItem,
    ) -> sqlx::query::Query<'q, Sqlite, sqlx::sqlite::SqliteArguments<'q>> {
        q.bind(&it.id)
            .bind(&it.sync_id)
            .bind(&it.day)
            .bind(&it.event_key)
            .bind(&it.event_id)
            .bind(&it.title)
            .bind(ts(it.start_at))
            .bind(ts(it.end_at))
            .bind(&it.meeting_url)
            .bind(it.record as i64)
            .bind(it.record_on.as_str())
            .bind(it.screens.as_str())
            .bind(it.why.as_str())
            .bind(it.user_set as i64)
            .bind(&it.recording_kind)
            .bind(&it.notebook)
            .bind(it.state.as_str())
            .bind(it.reason.map(|r| r.as_str()))
            .bind(&it.meeting_id)
            .bind(ts(it.modified_at))
    }

    /// Write a merged plan in one transaction (all or nothing). New items
    /// are inserted (an item another writer added under the same key is
    /// updated only while untouched and planned, §6.3); a changed item is
    /// written only if nobody changed it since it was read (its
    /// `modified_at`), so a tick or a sync never undoes the owner's edit.
    pub async fn write_plan(
        pool: &Pool<Sqlite>,
        read: &[PlanItem],
        items: &[PlanItem],
    ) -> Result<(), sqlx::Error> {
        let mut tx = pool.begin().await?;
        for it in items {
            match read.iter().find(|r| r.id == it.id) {
                Some(old) if old == it => {}
                Some(old) => {
                    let sql = "UPDATE autorecord_plan_items SET id = ?, sync_id = ?, day = ?, event_key = ?, event_id = ?, \
                        title = ?, start_at = ?, end_at = ?, meeting_url = ?, record = ?, record_on = ?, screens = ?, why = ?, \
                        user_set = ?, recording_kind = ?, notebook = ?, state = ?, reason = ?, meeting_id = ?, modified_at = ? \
                        WHERE id = ? AND modified_at = ?";
                    bind_item(sqlx::query(sql), it)
                        .bind(&it.id)
                        .bind(ts(old.modified_at))
                        .execute(&mut *tx)
                        .await?;
                }
                None => {
                    let sql = format!(
                        "INSERT INTO autorecord_plan_items ({}) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) \
                         ON CONFLICT(day, event_key) DO UPDATE SET event_id = excluded.event_id, title = excluded.title, \
                         start_at = excluded.start_at, end_at = excluded.end_at, meeting_url = excluded.meeting_url, \
                         record = excluded.record, record_on = excluded.record_on, screens = excluded.screens, why = excluded.why, \
                         recording_kind = excluded.recording_kind, notebook = excluded.notebook, modified_at = excluded.modified_at \
                         WHERE autorecord_plan_items.user_set = 0 AND autorecord_plan_items.state = 'planned'",
                        ITEM_COLUMNS
                    );
                    bind_item(sqlx::query(&sql), it).execute(&mut *tx).await?;
                }
            }
        }
        tx.commit().await
    }

    /// The start guard (§6.4): exactly one caller moves a ticked planned
    /// item to recording.
    pub async fn cas_start(
        pool: &Pool<Sqlite>,
        id: &str,
        now: DateTime<Utc>,
    ) -> Result<bool, sqlx::Error> {
        let n = sqlx::query(
            "UPDATE autorecord_plan_items SET state = 'recording', modified_at = ? \
             WHERE id = ? AND state = 'planned' AND record = 1",
        )
        .bind(ts(now))
        .bind(id)
        .execute(pool)
        .await?
        .rows_affected();
        Ok(n == 1)
    }

    /// Move an item to `to` if that is legal from its stored state (and the
    /// state didn't change underneath). Returns whether it moved.
    pub async fn move_state(
        pool: &Pool<Sqlite>,
        id: &str,
        to: ItemState,
        reason: Option<MissReason>,
        now: DateTime<Utc>,
    ) -> Result<bool, sqlx::Error> {
        let Some(from) =
            sqlx::query_scalar::<_, String>("SELECT state FROM autorecord_plan_items WHERE id = ?")
                .bind(id)
                .fetch_optional(pool)
                .await?
                .as_deref()
                .and_then(ItemState::parse)
        else {
            return Ok(false);
        };
        if advance(from, to).is_err() {
            return Ok(false);
        }
        let n = sqlx::query(
            "UPDATE autorecord_plan_items SET state = ?, reason = ?, modified_at = ? WHERE id = ? AND state = ?",
        )
        .bind(to.as_str())
        .bind(reason.map(|r| r.as_str()))
        .bind(ts(now))
        .bind(id)
        .bind(from.as_str())
        .execute(pool)
        .await?
        .rows_affected();
        Ok(n == 1)
    }

    /// The recording a started item made.
    pub async fn set_meeting(
        pool: &Pool<Sqlite>,
        id: &str,
        meeting_id: &str,
        now: DateTime<Utc>,
    ) -> Result<(), sqlx::Error> {
        sqlx::query(
            "UPDATE autorecord_plan_items SET meeting_id = ?, modified_at = ? WHERE id = ?",
        )
        .bind(meeting_id)
        .bind(ts(now))
        .bind(id)
        .execute(pool)
        .await?;
        Ok(())
    }

    /// Replace an item's editable values (`today_set_item`), if its state is
    /// still `expect_state`.
    pub async fn save_edit(
        pool: &Pool<Sqlite>,
        it: &PlanItem,
        expect_state: ItemState,
    ) -> Result<bool, sqlx::Error> {
        let n = sqlx::query(
            "UPDATE autorecord_plan_items SET record = ?, record_on = ?, screens = ?, why = ?, user_set = ?, \
             recording_kind = ?, notebook = ?, modified_at = ? WHERE id = ? AND state = ?",
        )
        .bind(it.record as i64)
        .bind(it.record_on.as_str())
        .bind(it.screens.as_str())
        .bind(it.why.as_str())
        .bind(it.user_set as i64)
        .bind(&it.recording_kind)
        .bind(&it.notebook)
        .bind(ts(it.modified_at))
        .bind(&it.id)
        .bind(expect_state.as_str())
        .execute(pool)
        .await?
        .rows_affected();
        Ok(n == 1)
    }

    /// Who started a recording (`'today'`, `'up_next'`, `'always_on'`; NULL
    /// = the owner) and the plan item it records.
    pub async fn set_meeting_origin(
        pool: &Pool<Sqlite>,
        meeting_id: &str,
        started_by: Option<&str>,
        plan_item_id: Option<&str>,
    ) -> Result<(), sqlx::Error> {
        sqlx::query("UPDATE meetings SET started_by = ?, plan_item_id = ? WHERE id = ?")
            .bind(started_by)
            .bind(plan_item_id)
            .bind(meeting_id)
            .execute(pool)
            .await?;
        Ok(())
    }

    /// Delete the plan items of days before `keep_from` (`YYYY-MM-DD`), on
    /// both devices (§9: each delete travels as a `gone`). Rules stay.
    pub async fn prune_before(pool: &Pool<Sqlite>, keep_from: &str) -> Result<u64, sqlx::Error> {
        Ok(
            sqlx::query("DELETE FROM autorecord_plan_items WHERE day < ?")
                .bind(keep_from)
                .execute(pool)
                .await?
                .rows_affected(),
        )
    }

    /// Today owns this event on this device: it is ticked and not done yet
    /// (Up next doesn't suggest it, §6.4).
    pub async fn ticked_for_device(
        pool: &Pool<Sqlite>,
        day: &str,
        event_id: &str,
        device: RecordOn,
    ) -> bool {
        sqlx::query_scalar::<_, i64>(
            "SELECT 1 FROM autorecord_plan_items WHERE day = ? AND event_id = ? AND record = 1 AND record_on = ? \
             AND state IN ('planned', 'recording') LIMIT 1",
        )
        .bind(day)
        .bind(event_id)
        .bind(device.as_str())
        .fetch_optional(pool)
        .await
        .ok()
        .flatten()
        .is_some()
    }
}

// ═══════════════════════════════════════════════════════════════════════════
// The monitor (§6.4): runs first in the Up next loop
// ═══════════════════════════════════════════════════════════════════════════

pub mod live {
    use super::*;
    use crate::recording_state::{Active, StartError};
    use crate::timed_recording::StartPlan;
    use async_trait::async_trait;
    use once_cell::sync::Lazy;
    use parking_lot::Mutex;
    use sqlx::{Pool, Sqlite};
    use std::sync::atomic::{AtomicBool, Ordering};

    /// Everything the monitor touches, so it runs against a fake in tests.
    #[async_trait]
    pub trait Host: Send + Sync {
        fn pool(&self) -> &Pool<Sqlite>;
        async fn setting(&self, key: &str) -> Option<String>;
        async fn set_setting(&self, key: &str, value: &str) -> Result<(), String>;
        /// The calendar between two moments (EventKit; may time out)
        async fn read_events(
            &self,
            start: DateTime<Utc>,
            end: DateTime<Utc>,
        ) -> Result<Vec<PlanEvent>, TodayError>;
        fn active(&self) -> Active;
        async fn start(&self, plan: StartPlan) -> Result<String, StartError>;
        async fn stop(&self) -> Result<(), String>;
        fn request_end(&self, meeting_id: &str);
        fn notify(&self, title: &str, body: &str);
        /// A recording Today started by itself (with Copy recording notice)
        fn notify_started(&self, title: &str, body: &str) {
            self.notify(title, body)
        }
        fn changed(&self);
        fn idle_seconds(&self) -> f64;
        fn window_in_front(&self) -> bool;
        /// Local 00:00 of `day` and of the next day (DST-aware)
        fn day_bounds(
            &self,
            now_local: DateTime<FixedOffset>,
        ) -> (DateTime<FixedOffset>, DateTime<FixedOffset>);
        /// Today syncs with a paired iPhone (E2: sync on, Pro, a device that
        /// syncs Today): Record on offers the other devices
        async fn paired(&self) -> bool {
            false
        }
    }

    /// What the monitor remembers between ticks.
    #[derive(Default)]
    pub struct Monitor {
        plan_lock: tokio::sync::Mutex<()>,
        last_tick: Mutex<Option<DateTime<Utc>>>,
        launched: AtomicBool,
        front: AtomicBool,
        last_failure: Mutex<Option<DateTime<Utc>>>,
        /// (day, "+N more", the day's events for rule checks)
        last_plan: Mutex<Option<(String, usize, Vec<PlanEvent>)>>,
    }

    impl Monitor {
        /// The window came to the front (lib.rs): plan at the next tick if due.
        pub fn note_front(&self) {
            self.front.store(true, Ordering::SeqCst);
        }
        /// "+N more" for `day`, from the last plan.
        pub fn more(&self, day: &str) -> usize {
            self.last_plan
                .lock()
                .as_ref()
                .filter(|(d, _, _)| d == day)
                .map(|(_, n, _)| *n)
                .unwrap_or(0)
        }
        /// The day's events as last read (for the rule checks).
        pub fn events(&self, day: &str) -> Option<Vec<PlanEvent>> {
            self.last_plan
                .lock()
                .as_ref()
                .filter(|(d, _, _)| d == day)
                .map(|(_, _, e)| e.clone())
        }
    }

    /// The app's monitor.
    pub static MONITOR: Lazy<Monitor> = Lazy::new(Monitor::default);

    pub async fn enabled(host: &dyn Host) -> bool {
        host.setting(ENABLED_SETTING).await.as_deref() == Some("true")
    }

    fn screens_setting(v: Option<String>, default: Screens) -> Screens {
        v.as_deref()
            .and_then(Screens::parse)
            .filter(|s| *s != Screens::Ask)
            .unwrap_or(default)
    }

    /// Make (or merge again) today's plan. Single-flight: a launch and a
    /// window focus at the same moment make one plan. `announce`: post the
    /// §5.1 notification when the window is away.
    pub async fn plan_now(
        host: &dyn Host,
        mon: &Monitor,
        now_local: DateTime<FixedOffset>,
        announce: bool,
    ) -> Result<Vec<PlanItem>, TodayError> {
        let _one = mon.plan_lock.lock().await;
        let now = now_local.with_timezone(&Utc);
        let day = local_day(now_local);
        let (day_start, day_end) = host.day_bounds(now_local);
        let events = match host
            .read_events(day_start.with_timezone(&Utc), day_end.with_timezone(&Utc))
            .await
        {
            Ok(e) => e,
            Err(e) => {
                *mon.last_failure.lock() = Some(now);
                log::warn!(
                    "Today: couldn't read the calendar for {} ({})",
                    day,
                    crate::autorecord::error_code(&e)
                );
                return Err(e);
            }
        };
        let pool = host.pool();
        let read = async {
            let existing = store::load_day(pool, &day).await?;
            let rules = store::load_rules(pool).await?;
            let past = store::load_past(pool, now - Duration::days(PAST_DAYS)).await?;
            Ok::<_, sqlx::Error>((existing, rules, past))
        };
        let (existing, rules, past) = read.await.map_err(|e| {
            log::error!("Today: couldn't read the plan for {}: {}", day, e);
            TodayError::from(e)
        })?;
        let ctx = PlanContext {
            day: day.clone(),
            day_start,
            day_end,
            now,
            device: RecordOn::Mac,
            paired: host.paired().await,
            screens_link: screens_setting(
                host.setting(SCREENS_LINK_SETTING).await,
                Screens::Window,
            ),
            screens_other: screens_setting(
                host.setting(SCREENS_OTHER_SETTING).await,
                Screens::None,
            ),
        };
        let outcome = make_plan(&events, &past, &rules, &existing, &ctx, &mut || {
            uuid::Uuid::new_v4().to_string()
        });
        if let Err(e) = store::write_plan(pool, &existing, &outcome.items).await {
            *mon.last_failure.lock() = Some(now);
            log::error!("Today: couldn't save the plan for {}: {}", day, e);
            return Err(e.into());
        }
        if let Err(e) = host.set_setting(LAST_PLAN_DAY_SETTING, &day).await {
            log::error!("Today: couldn't save the plan day: {}", e);
        }
        // Days older than 30 go, on both devices (§9)
        if let Some(keep_from) = keep_from_day(&day) {
            match store::prune_before(pool, &keep_from).await {
                Ok(0) => {}
                Ok(n) => log::info!(
                    "Today: removed {} plan items older than {} days",
                    n,
                    SYNC_KEEP_DAYS
                ),
                Err(e) => log::warn!("Today: couldn't remove old plan items: {}", e),
            }
        }
        *mon.last_failure.lock() = None;
        *mon.last_plan.lock() = Some((day.clone(), outcome.more, events));
        let items = store::load_day(pool, &day).await.unwrap_or(outcome.items);
        let ticked = items
            .iter()
            .filter(|i| i.record && i.state == ItemState::Planned)
            .count();
        log::info!(
            "Today: plan for {} ({} meetings, {} ticked, {} more)",
            day,
            items.len(),
            ticked,
            outcome.more
        );
        host.changed();
        if announce && !host.window_in_front() {
            if let Some((title, body)) = plan_notice(&items, RecordOn::Mac) {
                host.notify(&title, &body);
            }
        }
        Ok(items)
    }

    /// The start plan for an item (§6.5): No limit, the item's type,
    /// notebook, screens and event.
    pub fn plan_for(item: &PlanItem) -> StartPlan {
        StartPlan {
            duration: Some("none".into()),
            recording_kind: item.recording_kind.clone(),
            notebook: item.notebook.clone(),
            remember: false,
            started_by: Some("today".into()),
            plan_item_id: Some(item.id.clone()),
            screens: Some(item.screens.as_str().to_string()),
            event_id: item.event_id.clone(),
        }
    }

    fn miss_reason_for(e: &StartError) -> MissReason {
        match e {
            StartError::Busy => MissReason::BusyUser,
            StartError::Mic => MissReason::Mic,
            StartError::Model => MissReason::Model,
            _ => MissReason::StartFailed,
        }
    }

    /// "Recording <title>" / "Tell people you're recording." (as Up next's)
    pub fn started_notice(title: &str) -> (String, String) {
        (
            format!("Recording {}", title),
            "Tell people you're recording. Click to open noFriction.".to_string(),
        )
    }

    async fn active_for_today(host: &dyn Host) -> ActiveRecording {
        match host.active() {
            Active::None => ActiveRecording::None,
            Active::AlwaysOn { .. } => ActiveRecording::AlwaysOn,
            Active::Recording {
                meeting_id,
                started_by,
                plan_item_id,
            } => {
                if started_by.as_deref() != Some("today") {
                    return ActiveRecording::Owner;
                }
                let item = match plan_item_id {
                    Some(id) => store::load_item(host.pool(), &id).await.ok().flatten(),
                    None => None,
                };
                match item {
                    Some(it) => ActiveRecording::Today {
                        item_id: it.id,
                        event_key: it.event_key,
                        meeting_id: Some(meeting_id),
                        end_at: it.end_at,
                    },
                    // Its item is gone: never stop what we can't place
                    None => ActiveRecording::Owner,
                }
            }
        }
    }

    async fn start_item(host: &dyn Host, items: &[PlanItem], id: &str, now: DateTime<Utc>) {
        let Some(item) = items.iter().find(|i| i.id == id) else {
            return;
        };
        match store::cas_start(host.pool(), id, now).await {
            Ok(true) => {}
            Ok(false) => {
                log::debug!("Today: item {} already started or changed", id);
                return;
            }
            Err(e) => {
                log::error!("Today: couldn't mark item {} recording: {}", id, e);
                return;
            }
        }
        match host.start(plan_for(item)).await {
            Ok(meeting_id) => {
                if let Err(e) = store::set_meeting(host.pool(), id, &meeting_id, now).await {
                    log::error!(
                        "Today: couldn't link item {} to recording {}: {}",
                        id,
                        meeting_id,
                        e
                    );
                }
                log::info!("Today: item {} started recording {}", id, meeting_id);
                let (t, b) = started_notice(&item.title);
                host.notify_started(&t, &b);
            }
            Err(e) => {
                let reason = miss_reason_for(&e);
                let level = if matches!(e, StartError::Busy) {
                    log::Level::Info
                } else {
                    log::Level::Warn
                };
                log::log!(level, "Today: item {} missed ({})", id, reason.as_str());
                if let Err(e) =
                    store::move_state(host.pool(), id, ItemState::Missed, Some(reason), now).await
                {
                    log::error!("Today: couldn't mark item {} missed: {}", id, e);
                }
                host.notify(&format!("Couldn't record {}", item.title), reason.label());
            }
        }
    }

    /// One monitor tick: plan if due, then start, switch, miss or hard-stop.
    /// With Today off it does nothing at all (no calendar, no database).
    pub async fn tick(host: &dyn Host, mon: &Monitor, now_local: DateTime<FixedOffset>) {
        let now = now_local.with_timezone(&Utc);
        let prev = mon.last_tick.lock().replace(now);
        let launch = !mon.launched.swap(true, Ordering::SeqCst);
        let front = mon.front.swap(false, Ordering::SeqCst);
        if !enabled(host).await {
            return;
        }
        let trigger = if launch {
            Trigger::Launch
        } else if front {
            Trigger::Front
        } else {
            let woke = prev.is_some_and(|p| now - p > Duration::seconds(SLEEP_GAP_SECS));
            Trigger::Tick {
                woke,
                active: host.idle_seconds() < 60.0,
            }
        };
        let last_day = host.setting(LAST_PLAN_DAY_SETTING).await;
        // After a failed read, a tick retries every 5 minutes (launch,
        // focus and opening the list retry at once)
        let backing_off = matches!(trigger, Trigger::Tick { .. })
            && mon
                .last_failure
                .lock()
                .is_some_and(|f| now - f < Duration::minutes(5));
        if plan_due(last_day.as_deref(), now_local, trigger) && !backing_off {
            let _ = plan_now(host, mon, now_local, true).await;
        }

        let day = local_day(now_local);
        let items = match store::load_day(host.pool(), &day).await {
            Ok(items) => items,
            Err(e) => {
                log::warn!("Today: couldn't read the plan: {}", e);
                return;
            }
        };
        let active = active_for_today(host).await;
        let actions = due_action(&items, now, &active, RecordOn::Mac, prev);
        if actions.is_empty() {
            return;
        }
        for action in actions {
            match action {
                DueAction::Start { item_id } => start_item(host, &items, &item_id, now).await,
                DueAction::Switch {
                    from_meeting_id,
                    to_item_id,
                } => {
                    log::info!(
                        "Today: back to back, stopping {} for item {}",
                        from_meeting_id,
                        to_item_id
                    );
                    if let Err(e) = host.stop().await {
                        log::warn!(
                            "Today: couldn't stop {} for the next meeting: {}",
                            from_meeting_id,
                            e
                        );
                        continue;
                    }
                    start_item(host, &items, &to_item_id, now).await;
                }
                DueAction::Miss {
                    item_id,
                    reason,
                    with_item_id,
                } => {
                    match store::move_state(
                        host.pool(),
                        &item_id,
                        ItemState::Missed,
                        Some(reason),
                        now,
                    )
                    .await
                    {
                        Ok(true) => {
                            log::info!("Today: item {} missed ({})", item_id, reason.as_str());
                            let title = items
                                .iter()
                                .find(|i| i.id == item_id)
                                .map(|i| i.title.clone())
                                .unwrap_or_default();
                            let body = match (&with_item_id, reason) {
                                (Some(other), MissReason::Overlap) => items
                                    .iter()
                                    .find(|i| &i.id == other)
                                    .map(|o| format!("{} was recording", o.title))
                                    .unwrap_or_else(|| reason.label().to_string()),
                                _ => reason.label().to_string(),
                            };
                            // Missed asleep is shown in the list, not posted
                            // hours later
                            if reason != MissReason::Asleep {
                                host.notify(&format!("Couldn't record {}", title), &body);
                            }
                        }
                        Ok(false) => {}
                        Err(e) => {
                            log::error!("Today: couldn't mark item {} missed: {}", item_id, e)
                        }
                    }
                }
                DueAction::HardStop { meeting_id } => host.request_end(&meeting_id),
            }
        }
        host.changed();
    }

    /// The real app.
    pub struct AppHost {
        pub app: tauri::AppHandle,
    }

    impl AppHost {
        fn state(&self) -> Option<tauri::State<'_, crate::AppState>> {
            use tauri::Manager;
            self.app.try_state::<crate::AppState>()
        }
    }

    #[async_trait]
    impl Host for AppHost {
        fn pool(&self) -> &Pool<Sqlite> {
            use tauri::Manager;
            // Only called once the state exists (`tick_app` checks)
            self.app.state::<crate::AppState>().inner().database.pool()
        }
        async fn setting(&self, key: &str) -> Option<String> {
            self.state()?.settings.get(key).await.ok().flatten()
        }
        async fn set_setting(&self, key: &str, value: &str) -> Result<(), String> {
            let state = self.state().ok_or("App not ready")?;
            state
                .settings
                .set(key, value)
                .await
                .map_err(|e| e.to_string())
        }
        async fn read_events(
            &self,
            start: DateTime<Utc>,
            end: DateTime<Utc>,
        ) -> Result<Vec<PlanEvent>, TodayError> {
            use crate::calendar_client::{CalendarAccessStatus, CalendarClient};
            if CalendarClient::check_access() != CalendarAccessStatus::Authorized {
                return Err(TodayError::CalendarDenied);
            }
            let client = self
                .state()
                .ok_or(TodayError::NotReady)?
                .calendar_client
                .clone();
            let read =
                tokio::task::spawn_blocking(move || client.read().fetch_events_between(start, end));
            match tokio::time::timeout(std::time::Duration::from_secs(5), read).await {
                Ok(Ok(Ok(events))) => Ok(events.iter().map(PlanEvent::from).collect()),
                Ok(Ok(Err(e))) => Err(TodayError::Calendar(e)),
                Ok(Err(e)) => Err(TodayError::Calendar(e.to_string())),
                Err(_) => Err(TodayError::Calendar("timed out".into())),
            }
        }
        fn active(&self) -> Active {
            match self.state() {
                Some(s) => crate::recording_state::active_for(&s),
                None => crate::recording_state::active(),
            }
        }
        async fn start(&self, plan: StartPlan) -> Result<String, StartError> {
            crate::commands::start_recording_core(&self.app, Some(plan)).await
        }
        async fn stop(&self) -> Result<(), String> {
            crate::commands::stop_recording_from_backend(&self.app).await
        }
        fn request_end(&self, meeting_id: &str) {
            crate::meeting_end::request_end(
                &self.app,
                meeting_id,
                crate::meeting_end::EndReason::PastEventEnd,
            );
        }
        fn notify(&self, title: &str, body: &str) {
            crate::notifications::post(&self.app, title, body);
        }
        fn notify_started(&self, title: &str, body: &str) {
            crate::notifications::post_started(&self.app, title, body);
        }
        fn changed(&self) {
            use tauri::Emitter;
            let _ = self.app.emit(CHANGED_EVENT, ());
        }
        fn idle_seconds(&self) -> f64 {
            self.state()
                .map(|s| s.power_manager.get_idle_seconds())
                .unwrap_or(f64::MAX)
        }
        fn window_in_front(&self) -> bool {
            use tauri::Manager;
            self.app
                .get_webview_window("main")
                .map(|w| w.is_visible().unwrap_or(false) && w.is_focused().unwrap_or(false))
                .unwrap_or(false)
        }
        fn day_bounds(
            &self,
            now_local: DateTime<FixedOffset>,
        ) -> (DateTime<FixedOffset>, DateTime<FixedOffset>) {
            local_day_bounds(now_local)
        }
        async fn paired(&self) -> bool {
            crate::sync::today_paired(self.pool()).await
        }
    }

    /// Local 00:00 of `now_local`'s day and of the next day, in this Mac's
    /// time zone (a DST day is 23 or 25 hours long).
    pub fn local_day_bounds(
        now_local: DateTime<FixedOffset>,
    ) -> (DateTime<FixedOffset>, DateTime<FixedOffset>) {
        use chrono::{Local, TimeZone};
        let date = now_local.date_naive();
        let at = |d: chrono::NaiveDate| {
            let midnight = d.and_hms_opt(0, 0, 0).unwrap_or_default();
            Local
                .from_local_datetime(&midnight)
                .earliest()
                .map(|t| t.fixed_offset())
                .unwrap_or_else(|| {
                    now_local
                        .offset()
                        .from_local_datetime(&midnight)
                        .single()
                        .unwrap_or(now_local)
                })
        };
        (at(date), at(date.succ_opt().unwrap_or(date)))
    }

    /// The monitor's tick for the app (up_next.rs loop).
    pub async fn tick_app(app: &tauri::AppHandle) {
        use tauri::Manager;
        if app.try_state::<crate::AppState>().is_none() {
            return;
        }
        let host = AppHost { app: app.clone() };
        tick(&host, &MONITOR, chrono::Local::now().fixed_offset()).await;
    }
}

/// The wire code of an error (`CALENDAR_DENIED`), for logs without details.
pub fn error_code(e: &TodayError) -> String {
    e.to_string()
        .split(':')
        .next()
        .unwrap_or_default()
        .to_string()
}

#[cfg(test)]
mod tests;
