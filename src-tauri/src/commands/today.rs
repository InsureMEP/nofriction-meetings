//! Today's commands (docs/AUTO_RECORDING.md §6.3, §12): the day's list, a
//! meeting's Record / Screens / Type / Notebook, the setting with its
//! notice, the standing rules and the meeting apps on this Mac. Every input
//! is checked here; the UI's checks are only for display. Errors are
//! `CODE: message` strings (`autorecord::TodayError`).

use crate::autorecord::live::Host;
use crate::autorecord::{
    live, store, ItemState, PlanEvent, PlanItem, RecordOn, Rule, RuleAction, RuleKind, Screens,
    TodayError, Why,
};
use crate::AppState;
use chrono::{DateTime, Utc};
use serde::Serialize;
use serde_json::Value;
use sqlx::{Pool, Sqlite};
use tauri::{AppHandle, Emitter, Manager};

/// Longest series value (an EventKit identifier) a rule takes.
const MAX_SERIES: usize = 512;
/// Longest email a person rule takes.
const MAX_EMAIL: usize = 254;

/// What the Today card shows.
#[derive(Debug, Clone, Serialize)]
pub struct TodayView {
    pub day: String,
    pub enabled: bool,
    pub items: Vec<PlanItem>,
    /// "+N more in your calendar"
    pub more: usize,
    /// Why the calendar couldn't be read just now (`CALENDAR_DENIED: …`)
    pub error: Option<String>,
    /// The other attendees of each item's event, by item id (the item's
    /// "Always record meetings with <name>"), from the day's last read
    pub people: std::collections::BTreeMap<String, Vec<crate::autorecord::Attendee>>,
    /// Today syncs with an iPhone (E2): Record on offers the other devices
    pub paired: bool,
    /// Items whose Meeting window wasn't found, so the whole screen was used
    /// (§11 "Meeting window not found, used the whole screen")
    pub window_not_found: Vec<String>,
}

/// Each item's attendees, matched by the event's identifier.
pub fn people_of(
    items: &[PlanItem],
    events: &[PlanEvent],
) -> std::collections::BTreeMap<String, Vec<crate::autorecord::Attendee>> {
    items
        .iter()
        .filter_map(|i| {
            let id = i.event_id.as_deref()?;
            let e = events.iter().find(|e| e.event_id == id)?;
            (!e.attendees.is_empty()).then(|| (i.id.clone(), e.attendees.clone()))
        })
        .collect()
}

fn now_local() -> DateTime<chrono::FixedOffset> {
    chrono::Local::now().fixed_offset()
}

fn host(app: &AppHandle) -> Result<live::AppHost, TodayError> {
    app.try_state::<AppState>().ok_or(TodayError::NotReady)?;
    Ok(live::AppHost { app: app.clone() })
}

async fn view(host: &dyn live::Host, error: Option<String>) -> Result<TodayView, TodayError> {
    let day = crate::autorecord::local_day(now_local());
    let items = store::load_day(host.pool(), &day).await?;
    let people = people_of(&items, &live::MONITOR.events(&day).unwrap_or_default());
    let window_not_found = items
        .iter()
        .filter(|i| {
            i.meeting_id
                .as_deref()
                .is_some_and(crate::meeting_apps::live::window_not_found)
        })
        .map(|i| i.id.clone())
        .collect();
    Ok(TodayView {
        window_not_found,
        paired: host.paired().await,
        enabled: live::enabled(host).await,
        items,
        more: live::MONITOR.more(&day),
        day,
        error,
        people,
    })
}

// ─── Item edits ──────────────────────────────────────────────────────────────

/// A checked `today_set_item` patch. `notebook`: Some(None) clears it.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Patch {
    pub record: Option<bool>,
    pub record_on: Option<RecordOn>,
    pub screens: Option<Screens>,
    pub kind: Option<String>,
    pub notebook: Option<Option<String>>,
}

impl Patch {
    /// Only the type and notebook (what a recording item may still change).
    fn only_labels(&self) -> bool {
        self.record.is_none() && self.record_on.is_none() && self.screens.is_none()
    }
}

/// Check a patch (§12). Screens is None, Whole screen or Meeting window;
/// another device in Record on is checked by [`record_on_allowed`].
pub fn parse_patch(v: &Value) -> Result<Patch, TodayError> {
    let obj = v.as_object().ok_or(TodayError::Invalid("patch"))?;
    let field = |k: &str| obj.get(k).filter(|v| !v.is_null());
    let mut p = Patch::default();
    if let Some(r) = field("record") {
        p.record = Some(r.as_bool().ok_or(TodayError::Invalid("record"))?);
    }
    if let Some(r) = field("record_on").or_else(|| field("recordOn")) {
        let on = r
            .as_str()
            .and_then(RecordOn::parse)
            .ok_or(TodayError::Invalid("record_on"))?;
        p.record_on = Some(on);
    }
    if let Some(s) = field("screens") {
        let s = s
            .as_str()
            .and_then(Screens::parse)
            .filter(|s| matches!(s, Screens::None | Screens::Whole | Screens::Window))
            .ok_or(TodayError::Invalid("screens"))?;
        p.screens = Some(s);
    }
    if let Some(k) = field("kind").or_else(|| field("recording_kind")) {
        let kind = k
            .as_str()
            .and_then(crate::recording_kind::RecordingKind::parse)
            .ok_or(TodayError::Invalid("kind"))?;
        p.kind = Some(kind.as_str().to_string());
    }
    match obj.get("notebook") {
        None => {}
        Some(Value::Null) => p.notebook = Some(None),
        Some(Value::String(s)) => p.notebook = Some(crate::notebooks::normalize(s)),
        Some(_) => return Err(TodayError::Invalid("notebook")),
    }
    Ok(p)
}

/// Apply a patch to an item of `day`. A started item takes only a new type
/// or notebook while it records, and nothing after.
pub async fn set_item(
    pool: &Pool<Sqlite>,
    day: &str,
    id: &str,
    patch: &Patch,
    now: DateTime<Utc>,
) -> Result<PlanItem, TodayError> {
    let item = store::load_item(pool, id)
        .await?
        .filter(|i| i.day == day)
        .ok_or(TodayError::NotFound)?;
    match item.state {
        ItemState::Planned => {}
        ItemState::Recording if patch.only_labels() => {}
        _ => return Err(TodayError::AlreadyStarted),
    }
    let mut it = item.clone();
    if let Some(r) = patch.record {
        it.record = r;
        if r {
            it.why = Why::Picked;
        }
    }
    if let Some(on) = patch.record_on {
        it.record_on = on;
    }
    if let Some(s) = patch.screens {
        it.screens = s;
    }
    if let Some(k) = &patch.kind {
        it.recording_kind = Some(k.clone());
    }
    if let Some(n) = &patch.notebook {
        it.notebook = n.clone();
    }
    it.user_set = true;
    it.modified_at = now;
    if !store::save_edit(pool, &it, item.state).await? {
        // It started (or changed) in between
        return Err(TodayError::AlreadyStarted);
    }
    Ok(it)
}

/// Record on another device needs Today sync (§5.4, §10.2): Pro (the Sync
/// gate, enforced in the App Store build) and a paired iPhone that syncs
/// Today. This Mac is always allowed.
pub fn record_on_allowed(
    on: RecordOn,
    pro: Result<(), crate::entitlement::ProRequired>,
    paired: bool,
) -> Result<(), String> {
    if on == RecordOn::Mac {
        return Ok(());
    }
    pro.map_err(|e| e.to_string())?;
    if !paired {
        return Err(TodayError::Invalid("record_on").to_string());
    }
    Ok(())
}

async fn check_record_on(host: &dyn live::Host, on: Option<RecordOn>) -> Result<(), String> {
    match on {
        None | Some(RecordOn::Mac) => Ok(()),
        Some(on) => {
            let pro =
                crate::entitlement::require_pro_feature(crate::entitlement::ProFeature::Sync).await;
            record_on_allowed(on, pro, host.paired().await)
        }
    }
}

// ─── The setting and its notice ─────────────────────────────────────────────

/// Turning Today on needs the notice accepted now or before (§5.6, §12).
pub fn enable_check(
    enabled: bool,
    notice_accepted: bool,
    accepted_before: bool,
) -> Result<(), TodayError> {
    if enabled && !notice_accepted && !accepted_before {
        return Err(TodayError::NoticeRequired);
    }
    Ok(())
}

// ─── Rules ───────────────────────────────────────────────────────────────────

/// The external id inside an `x:<id>@<minute>` event key.
fn external_of(event_key: &str) -> Option<&str> {
    event_key
        .strip_prefix("x:")?
        .rsplit_once('@')
        .map(|(id, _)| id)
}

/// Check and build a rule (§12): a series of today's plan, an attendee of
/// today's plan, or "meetings with a call link". At most 200.
/// `other_devices`: Record on may name the iPhone or the watch (Today sync).
pub async fn add_rule(
    pool: &Pool<Sqlite>,
    items: &[PlanItem],
    events: &[PlanEvent],
    input: &Value,
    other_devices: bool,
    now: DateTime<Utc>,
) -> Result<Rule, TodayError> {
    let bad = TodayError::Invalid("rule");
    let obj = input.as_object().ok_or(bad.clone())?;
    let text = |k: &str| obj.get(k).and_then(|v| v.as_str()).map(str::trim);
    let kind = text("kind").and_then(RuleKind::parse).ok_or(bad.clone())?;
    let action = text("action")
        .and_then(RuleAction::parse)
        .ok_or(bad.clone())?;
    let value = text("value").unwrap_or_default();
    let record_on = match text("record_on").or_else(|| text("recordOn")) {
        None => RecordOn::Mac,
        Some(s) => RecordOn::parse(s)
            .filter(|o| *o == RecordOn::Mac || other_devices)
            .ok_or(bad.clone())?,
    };
    let screens_in = match text("screens") {
        None => None,
        Some(s) => Some(
            Screens::parse(s)
                .filter(|s| matches!(s, Screens::None | Screens::Whole | Screens::Window))
                .ok_or(bad.clone())?,
        ),
    };
    let (value, label, screens) = match kind {
        RuleKind::Series => {
            if value.is_empty() || value.chars().count() > MAX_SERIES {
                return Err(bad);
            }
            let item = items
                .iter()
                .find(|i| {
                    i.event_id.as_deref() == Some(value) || external_of(&i.event_key) == Some(value)
                })
                .ok_or(bad.clone())?;
            (
                value.to_string(),
                item.title.clone(),
                screens_in.unwrap_or(item.screens),
            )
        }
        RuleKind::Person => {
            let email = value.to_lowercase();
            if email.is_empty() || email.chars().count() > MAX_EMAIL || !email.contains('@') {
                return Err(bad);
            }
            let who = events
                .iter()
                .flat_map(|e| e.attendees.iter())
                .find(|a| a.email == email)
                .ok_or(bad.clone())?;
            let label = text("label")
                .and_then(crate::notebooks::normalize)
                .or_else(|| who.name.clone())
                .unwrap_or_else(|| email.clone());
            (email, label, screens_in.unwrap_or(Screens::None))
        }
        RuleKind::CallLink => {
            if !value.is_empty() {
                return Err(bad);
            }
            (
                String::new(),
                "Meetings with a call link".to_string(),
                screens_in.unwrap_or(Screens::Window),
            )
        }
    };
    let existing = store::load_rules(pool).await?;
    let is_update = existing.iter().any(|r| r.kind == kind && r.value == value);
    if !is_update && existing.len() >= crate::autorecord::MAX_RULES {
        return Err(TodayError::Limit("rules"));
    }
    let rule = Rule {
        id: uuid::Uuid::new_v4().to_string(),
        sync_id: uuid::Uuid::new_v4().to_string(),
        kind,
        value,
        label,
        action,
        record_on,
        screens,
        created_at: now,
        modified_at: now,
    };
    Ok(store::upsert_rule(pool, &rule).await?)
}

/// Merge today's plan again after a rule changed (only while Today is on).
async fn replan(host: &dyn live::Host) {
    if live::enabled(host).await {
        if let Err(e) = live::plan_now(host, &live::MONITOR, now_local(), false).await {
            log::warn!(
                "Today: couldn't apply the rule change now ({})",
                crate::autorecord::error_code(&e)
            );
        }
    }
}

// ─── Commands ────────────────────────────────────────────────────────────────

/// Today's items, sorted by start.
#[tauri::command(rename_all = "camelCase")]
pub async fn today_get(app: AppHandle) -> Result<TodayView, String> {
    let host = host(&app).map_err(|e| e.to_string())?;
    view(&host, None).await.map_err(|e| e.to_string())
}

/// The list was opened: read the calendar again and merge (§5.1). With
/// Today off nothing is read.
#[tauri::command(rename_all = "camelCase")]
pub async fn today_refresh(app: AppHandle) -> Result<TodayView, String> {
    let host = host(&app).map_err(|e| e.to_string())?;
    if live::enabled(&host).await {
        live::plan_now(&host, &live::MONITOR, now_local(), false)
            .await
            .map_err(|e| e.to_string())?;
    }
    view(&host, None).await.map_err(|e| e.to_string())
}

/// Record, Record on, Screens, Type, Notebook of one of today's meetings.
#[tauri::command(rename_all = "camelCase")]
pub async fn today_set_item(app: AppHandle, id: String, patch: Value) -> Result<PlanItem, String> {
    let host = host(&app).map_err(|e| e.to_string())?;
    let patch = parse_patch(&patch).map_err(|e| e.to_string())?;
    check_record_on(&host, patch.record_on).await?;
    let day = crate::autorecord::local_day(now_local());
    let it = set_item(host.pool(), &day, id.trim(), &patch, Utc::now())
        .await
        .map_err(|e| e.to_string())?;
    // A recording item's type and notebook are the recording's too
    if it.state == ItemState::Recording {
        if let (Some(mid), Some(state)) = (it.meeting_id.as_deref(), app.try_state::<AppState>()) {
            if let Some(kind) = patch
                .kind
                .as_deref()
                .and_then(crate::recording_kind::RecordingKind::parse)
            {
                let _ = state.database.set_meeting_kind(mid, kind).await;
            }
            if let Some(n) = &patch.notebook {
                let _ = state.database.set_meeting_notebook(mid, n.as_deref()).await;
            }
        }
    }
    log::info!("Today: item {} changed", it.id);
    let _ = app.emit(crate::autorecord::CHANGED_EVENT, ());
    Ok(it)
}

/// Settings → Recording → Starting → Plan today from my calendar. Turning
/// it on needs the Today notice accepted (now or before) and makes today's
/// plan at once.
#[tauri::command(rename_all = "camelCase")]
pub async fn today_set_enabled(
    app: AppHandle,
    enabled: bool,
    notice_accepted: bool,
) -> Result<TodayView, String> {
    use crate::autorecord::{ENABLED_SETTING, NOTICE_SETTING};
    let host = host(&app).map_err(|e| e.to_string())?;
    let accepted_before = host.setting(NOTICE_SETTING).await.as_deref() == Some("true");
    enable_check(enabled, notice_accepted, accepted_before).map_err(|e| e.to_string())?;
    if enabled && notice_accepted && !accepted_before {
        host.set_setting(NOTICE_SETTING, "true")
            .await
            .map_err(|e| TodayError::Db(e).to_string())?;
    }
    host.set_setting(ENABLED_SETTING, if enabled { "true" } else { "false" })
        .await
        .map_err(|e| TodayError::Db(e).to_string())?;
    log::info!("Today: turned {}", if enabled { "on" } else { "off" });
    let mut error = None;
    if enabled {
        if let Err(e) = live::plan_now(&host, &live::MONITOR, now_local(), false).await {
            error = Some(e.to_string());
        }
    }
    let _ = app.emit(crate::autorecord::CHANGED_EVENT, ());
    view(&host, error).await.map_err(|e| e.to_string())
}

#[tauri::command(rename_all = "camelCase")]
pub async fn today_rules_list(app: AppHandle) -> Result<Vec<Rule>, String> {
    let host = host(&app).map_err(|e| e.to_string())?;
    store::load_rules(host.pool())
        .await
        .map_err(|e| TodayError::from(e).to_string())
}

/// Always / Never record this series, meetings with <name>, meetings with
/// a call link.
#[tauri::command(rename_all = "camelCase")]
pub async fn today_rule_add(app: AppHandle, rule: Value) -> Result<Rule, String> {
    let host = host(&app).map_err(|e| e.to_string())?;
    let day = crate::autorecord::local_day(now_local());
    let items = store::load_day(host.pool(), &day)
        .await
        .map_err(|e| TodayError::from(e).to_string())?;
    let events = match live::MONITOR.events(&day) {
        Some(e) => e,
        None if live::enabled(&host).await => {
            let _ = live::plan_now(&host, &live::MONITOR, now_local(), false).await;
            live::MONITOR.events(&day).unwrap_or_default()
        }
        None => Vec::new(),
    };
    let record_on = rule
        .get("record_on")
        .or_else(|| rule.get("recordOn"))
        .and_then(|v| v.as_str())
        .and_then(|s| RecordOn::parse(s.trim()));
    check_record_on(&host, record_on).await?;
    let added = add_rule(host.pool(), &items, &events, &rule, true, Utc::now())
        .await
        .map_err(|e| e.to_string())?;
    log::info!(
        "Today: rule {} saved ({} {})",
        added.id,
        added.action.as_str(),
        added.kind.as_str()
    );
    replan(&host).await;
    Ok(added)
}

#[tauri::command(rename_all = "camelCase")]
pub async fn today_rule_delete(app: AppHandle, id: String) -> Result<(), String> {
    let host = host(&app).map_err(|e| e.to_string())?;
    if !store::delete_rule(host.pool(), id.trim())
        .await
        .map_err(|e| TodayError::from(e).to_string())?
    {
        return Err(TodayError::NotFound.to_string());
    }
    log::info!("Today: rule {} deleted", id.trim());
    replan(&host).await;
    Ok(())
}

/// Settings: "Meeting apps on this Mac: Zoom, Microsoft Teams, Safari (for
/// Google Meet)".
#[tauri::command(rename_all = "camelCase")]
pub async fn meeting_apps_installed() -> Result<Vec<crate::meeting_apps::InstalledApp>, String> {
    let installed = tokio::task::spawn_blocking(crate::meeting_apps::installed_meeting_apps)
        .await
        .map_err(|e| e.to_string())?;
    Ok(crate::meeting_apps::settings_list(&installed))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::autorecord::{Attendee, ItemState};
    use serde_json::json;

    async fn db() -> (std::path::PathBuf, crate::database::DatabaseManager) {
        let dir = std::env::temp_dir().join(format!("nf-today-cmd-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let db = crate::database::DatabaseManager::new(&dir.join("t.db"))
            .await
            .unwrap();
        db.run_migrations().await.unwrap();
        (dir, db)
    }

    fn t(s: &str) -> DateTime<Utc> {
        DateTime::parse_from_rfc3339(s).unwrap().with_timezone(&Utc)
    }

    fn item(id: &str, state: ItemState) -> PlanItem {
        PlanItem {
            id: id.into(),
            sync_id: format!("s-{}", id),
            day: "2026-12-03".into(),
            event_key: format!("x:EXT-{}@2026-12-03T17:00Z", id),
            event_id: Some(format!("EV-{}", id)),
            title: "Design review".into(),
            start_at: t("2026-12-03T17:00:00Z"),
            end_at: t("2026-12-03T18:00:00Z"),
            meeting_url: Some("https://zoom.us/j/1".into()),
            record: true,
            record_on: RecordOn::Mac,
            screens: Screens::Window,
            why: Why::CallLink,
            user_set: false,
            recording_kind: Some("meeting".into()),
            notebook: None,
            state,
            reason: None,
            meeting_id: None,
            modified_at: t("2026-12-03T08:00:00Z"),
        }
    }

    #[test]
    fn patch_validation() {
        assert_eq!(
            parse_patch(&json!({"record": false})).unwrap().record,
            Some(false)
        );
        assert_eq!(
            parse_patch(&json!({"record": "yes"})),
            Err(TodayError::Invalid("record"))
        );
        assert_eq!(
            parse_patch(&json!({"record_on": "mac"})).unwrap().record_on,
            Some(RecordOn::Mac)
        );
        assert_eq!(
            parse_patch(&json!({"record_on": "iphone"}))
                .unwrap()
                .record_on,
            Some(RecordOn::Iphone),
            "checked by record_on_allowed"
        );
        assert_eq!(
            parse_patch(&json!({"record_on": "tv"})),
            Err(TodayError::Invalid("record_on"))
        );
        assert_eq!(
            parse_patch(&json!({"screens": "window"})).unwrap().screens,
            Some(Screens::Window)
        );
        assert_eq!(
            parse_patch(&json!({"screens": "ask"})),
            Err(TodayError::Invalid("screens")),
            "iPhone only"
        );
        assert_eq!(
            parse_patch(&json!({"screens": "video"})),
            Err(TodayError::Invalid("screens"))
        );
        assert_eq!(
            parse_patch(&json!({"kind": " Class "}))
                .unwrap()
                .kind
                .as_deref(),
            Some("class")
        );
        assert_eq!(
            parse_patch(&json!({"kind": "party"})),
            Err(TodayError::Invalid("kind"))
        );
        assert_eq!(
            parse_patch(&json!({"notebook": "  BIO\n101 "}))
                .unwrap()
                .notebook,
            Some(Some("BIO 101".into()))
        );
        assert_eq!(
            parse_patch(&json!({"notebook": ""})).unwrap().notebook,
            Some(None),
            "empty clears it"
        );
        assert_eq!(
            parse_patch(&json!({"notebook": null})).unwrap().notebook,
            Some(None)
        );
        assert_eq!(parse_patch(&json!([1])), Err(TodayError::Invalid("patch")));
        assert_eq!(TodayError::Invalid("record").to_string(), "INVALID: record");
    }

    #[test]
    fn another_device_needs_today_sync() {
        use crate::entitlement::{ProFeature, ProRequired};
        let no_pro = || Err(ProRequired(ProFeature::Sync));
        assert_eq!(record_on_allowed(RecordOn::Mac, no_pro(), false), Ok(()));
        // Not paired (or the iPhone doesn't sync Today)
        assert_eq!(
            record_on_allowed(RecordOn::Iphone, Ok(()), false),
            Err("INVALID: record_on".to_string())
        );
        assert_eq!(record_on_allowed(RecordOn::Iphone, Ok(()), true), Ok(()));
        assert_eq!(record_on_allowed(RecordOn::Watch, Ok(()), true), Ok(()));
        // The App Store build without Pro: the paywall's code, paired or not
        for paired in [false, true] {
            let e = record_on_allowed(RecordOn::Iphone, no_pro(), paired).unwrap_err();
            assert!(e.starts_with("PRO_REQUIRED:sync:"), "{}", e);
        }
    }

    #[test]
    fn the_notice_comes_first() {
        assert_eq!(
            enable_check(true, false, false),
            Err(TodayError::NoticeRequired)
        );
        assert!(TodayError::NoticeRequired
            .to_string()
            .starts_with("NOTICE_REQUIRED"));
        assert_eq!(enable_check(true, true, false), Ok(()));
        assert_eq!(
            enable_check(true, false, true),
            Ok(()),
            "accepted before on this Mac"
        );
        assert_eq!(
            enable_check(false, false, false),
            Ok(()),
            "turning it off never needs it"
        );
    }

    #[test]
    fn people_by_item() {
        let a = item("a", ItemState::Planned);
        let mut b = item("b", ItemState::Planned);
        b.event_id = None;
        let ev = |id: &str, who: Vec<Attendee>| PlanEvent {
            event_id: id.into(),
            external_id: None,
            title: "x".into(),
            start: t("2026-12-03T17:00:00Z"),
            end: t("2026-12-03T18:00:00Z"),
            all_day: false,
            meeting_url: None,
            self_status: None,
            attendees: who,
        };
        let dana = Attendee {
            email: "dana@acme.com".into(),
            name: Some("Dana".into()),
        };
        let people = people_of(
            &[a, b],
            &[
                ev("EV-a", vec![dana.clone()]),
                ev("EV-b", vec![dana.clone()]),
            ],
        );
        assert_eq!(people.len(), 1, "an item without an event id has none");
        assert_eq!(people.get("a"), Some(&vec![dana]));
        assert!(people_of(&[item("a", ItemState::Planned)], &[ev("EV-a", vec![])]).is_empty());
    }

    #[tokio::test]
    async fn set_item_rules() {
        let (dir, db) = db().await;
        let pool = db.pool();
        let planned = item("a", ItemState::Planned);
        let recording = item("b", ItemState::Recording);
        let recorded = item("c", ItemState::Recorded);
        store::write_plan(
            pool,
            &[],
            &[planned.clone(), recording.clone(), recorded.clone()],
        )
        .await
        .unwrap();
        let now = t("2026-12-03T09:00:00Z");

        let p = parse_patch(&json!({"record": false, "screens": "whole"})).unwrap();
        let it = set_item(pool, "2026-12-03", "a", &p, now).await.unwrap();
        assert!(!it.record && it.user_set && it.screens == Screens::Whole);
        assert_eq!(store::load_item(pool, "a").await.unwrap().unwrap(), it);
        // Toggling twice quickly is idempotent (the patch sets a value)
        set_item(pool, "2026-12-03", "a", &p, now).await.unwrap();
        let it = set_item(
            pool,
            "2026-12-03",
            "a",
            &parse_patch(&json!({"record": true})).unwrap(),
            now,
        )
        .await
        .unwrap();
        assert_eq!(it.why, Why::Picked);

        assert_eq!(
            set_item(pool, "2026-12-03", "zzz", &p, now).await,
            Err(TodayError::NotFound)
        );
        assert_eq!(
            set_item(pool, "2026-12-04", "a", &p, now).await,
            Err(TodayError::NotFound),
            "not today's"
        );
        // While recording only the type and notebook change
        assert_eq!(
            set_item(pool, "2026-12-03", "b", &p, now).await,
            Err(TodayError::AlreadyStarted)
        );
        let it = set_item(
            pool,
            "2026-12-03",
            "b",
            &parse_patch(&json!({"kind": "class", "notebook": "CHEM 1"})).unwrap(),
            now,
        )
        .await
        .unwrap();
        assert_eq!(
            (it.recording_kind.as_deref(), it.notebook.as_deref()),
            (Some("class"), Some("CHEM 1"))
        );
        assert_eq!(
            set_item(
                pool,
                "2026-12-03",
                "c",
                &parse_patch(&json!({"kind": "class"})).unwrap(),
                now
            )
            .await,
            Err(TodayError::AlreadyStarted)
        );
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn rule_validation_and_limit() {
        let (dir, db) = db().await;
        let pool = db.pool();
        let now = t("2026-12-03T09:00:00Z");
        let items = vec![item("a", ItemState::Planned)];
        let events = vec![PlanEvent {
            event_id: "EV-a".into(),
            external_id: Some("EXT-a".into()),
            title: "Design review".into(),
            start: t("2026-12-03T17:00:00Z"),
            end: t("2026-12-03T18:00:00Z"),
            all_day: false,
            meeting_url: None,
            self_status: None,
            attendees: vec![Attendee {
                email: "dana@acme.com".into(),
                name: Some("Dana".into()),
            }],
        }];
        let r = add_rule(
            pool,
            &items,
            &events,
            &json!({"kind": "series", "value": "EXT-a", "action": "always"}),
            false,
            now,
        )
        .await
        .unwrap();
        assert_eq!(
            (r.label.as_str(), r.screens),
            ("Design review", Screens::Window)
        );
        let r = add_rule(
            pool,
            &items,
            &events,
            &json!({"kind": "series", "value": "EV-a", "action": "never"}),
            false,
            now,
        )
        .await
        .unwrap();
        assert_eq!(r.action, RuleAction::Never);
        let r = add_rule(
            pool,
            &items,
            &events,
            &json!({"kind": "person", "value": " Dana@ACME.com ", "action": "always"}),
            false,
            now,
        )
        .await
        .unwrap();
        assert_eq!(
            (r.value.as_str(), r.label.as_str()),
            ("dana@acme.com", "Dana")
        );
        add_rule(
            pool,
            &items,
            &events,
            &json!({"kind": "call_link", "value": "", "action": "always"}),
            false,
            now,
        )
        .await
        .unwrap();
        // Adding the same rule again changes it, not a new one
        add_rule(
            pool,
            &items,
            &events,
            &json!({"kind": "call_link", "action": "never"}),
            false,
            now,
        )
        .await
        .unwrap();
        // With Today sync a rule may record on the iPhone
        let r = add_rule(
            pool,
            &items,
            &events,
            &json!({"kind": "call_link", "action": "always", "record_on": "iphone"}),
            true,
            now,
        )
        .await
        .unwrap();
        assert_eq!(r.record_on, RecordOn::Iphone);
        assert_eq!(store::count_rules(pool).await.unwrap(), 4);

        for input in [
            json!({"kind": "series", "value": "not-today", "action": "always"}),
            json!({"kind": "series", "value": "", "action": "always"}),
            json!({"kind": "series", "value": "x".repeat(513), "action": "always"}),
            json!({"kind": "person", "value": "stranger@acme.com", "action": "always"}),
            json!({"kind": "person", "value": "not-an-email", "action": "always"}),
            json!({"kind": "call_link", "value": "zoom", "action": "always"}),
            json!({"kind": "topic", "value": "", "action": "always"}),
            json!({"kind": "call_link", "action": "sometimes"}),
            json!({"kind": "call_link", "action": "always", "record_on": "iphone"}),
            json!({"kind": "call_link", "action": "always", "screens": "ask"}),
        ] {
            assert_eq!(
                add_rule(pool, &items, &events, &input, false, now)
                    .await
                    .err(),
                Some(TodayError::Invalid("rule")),
                "{}",
                input
            );
        }

        // At most 200
        for i in 0..196 {
            sqlx::query(
                "INSERT INTO autorecord_rules (id, sync_id, kind, value, label, action, record_on, screens, created_at, modified_at) \
                 VALUES (?, ?, 'series', ?, 'x', 'always', 'mac', 'none', ?, ?)",
            )
            .bind(format!("r{}", i))
            .bind(format!("s{}", i))
            .bind(format!("v{}", i))
            .bind(store::ts(now))
            .bind(store::ts(now))
            .execute(pool)
            .await
            .unwrap();
        }
        assert_eq!(store::count_rules(pool).await.unwrap(), 200);
        let more = json!({"kind": "series", "value": "EXT-a", "action": "never"});
        assert!(
            add_rule(pool, &items, &events, &more, false, now)
                .await
                .is_ok(),
            "changing a rule at the limit is fine"
        );
        let new_items = vec![item("z", ItemState::Planned)];
        let r = add_rule(
            pool,
            &new_items,
            &events,
            &json!({"kind": "series", "value": "EXT-z", "action": "always"}),
            false,
            now,
        )
        .await;
        assert_eq!(r, Err(TodayError::Limit("rules")));
        assert_eq!(TodayError::Limit("rules").to_string(), "LIMIT: rules");
        let _ = std::fs::remove_dir_all(dir);
    }
}
