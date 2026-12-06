//! Always on, quiet hours, Keep Always on for, the recording notice, Open at
//! login and Your day (docs/AUTO_RECORDING.md §6.3, §6.7, §6.9, §12). Every
//! input is checked here (the UI's checks are only for display); errors are
//! `CODE: message` strings (`always_on::AlwaysOnError`, `day_notes::DayError`).

use crate::always_on::{self as ao, live, retention, AlwaysOnError};
use crate::day_notes::{self, DayNote};
use crate::login_item::{self, LoginStatus};
use crate::AppState;
use serde::Serialize;
use tauri::{AppHandle, Manager};

/// What the Always on card and Settings show.
#[derive(Debug, Clone, Serialize)]
pub struct AlwaysOnView {
    pub enabled: bool,
    pub notice_accepted: bool,
    #[serde(flatten)]
    pub status: live::Status,
    pub quiet_hours: String,
    pub keep: String,
    /// The last Keep Always on for sweep: recordings that couldn't be removed
    pub not_removed: usize,
}

/// What choosing Keep Always on for did.
#[derive(Debug, Clone, Serialize)]
pub struct KeepResult {
    pub keep: String,
    pub removed: usize,
    pub failed: usize,
    /// Something was recording: removed soon after it stops
    pub waiting: bool,
}

fn app_state(app: &AppHandle) -> Result<tauri::State<'_, AppState>, AlwaysOnError> {
    app.try_state::<AppState>().ok_or(AlwaysOnError::NotReady)
}

async fn setting(state: &AppState, key: &str) -> Option<String> {
    state.settings.get(key).await.ok().flatten()
}

async fn save(state: &AppState, key: &str, value: &str) -> Result<(), AlwaysOnError> {
    state
        .settings
        .set(key, value)
        .await
        .map_err(|e| AlwaysOnError::Db(e.to_string()))
}

fn host(app: &AppHandle) -> live::AppHost {
    live::AppHost { app: app.clone() }
}

async fn view(app: &AppHandle) -> Result<AlwaysOnView, AlwaysOnError> {
    let state = app_state(app)?;
    Ok(AlwaysOnView {
        enabled: setting(&state, ao::ENABLED_SETTING).await.as_deref() == Some("true"),
        notice_accepted: setting(&state, ao::NOTICE_SETTING).await.as_deref() == Some("true"),
        status: live::LIVE.status(),
        quiet_hours: setting(&state, ao::QUIET_HOURS_SETTING)
            .await
            .unwrap_or_else(|| "off".into()),
        keep: setting(&state, ao::KEEP_SETTING)
            .await
            .unwrap_or_else(|| ao::DEFAULT_KEEP.into()),
        not_removed: retention::LAST.lock().failed,
    })
}

// ─── Always on ───────────────────────────────────────────────────────────────

/// Settings → Recording → Always on, the tray item, the card. Turning it on
/// needs the Always on notice accepted on this Mac (now or before), the
/// speech model and the microphone.
#[tauri::command(rename_all = "camelCase")]
pub async fn always_on_set(
    app: AppHandle,
    enabled: bool,
    notice_accepted: bool,
) -> Result<AlwaysOnView, String> {
    let state = app_state(&app).map_err(|e| e.to_string())?;
    let accepted_before = setting(&state, ao::NOTICE_SETTING).await.as_deref() == Some("true");
    ao::enable_check(enabled, notice_accepted, accepted_before).map_err(|e| e.to_string())?;
    if enabled {
        if notice_accepted && !accepted_before {
            save(&state, ao::NOTICE_SETTING, "true")
                .await
                .map_err(|e| e.to_string())?;
        }
        if let Err(e) = live::LIVE.start(&host(&app)).await {
            log::warn!("Always on: couldn't turn on ({})", e.code());
            return Err(e.to_string());
        }
        save(&state, ao::ENABLED_SETTING, "true")
            .await
            .map_err(|e| e.to_string())?;
    } else {
        save(&state, ao::ENABLED_SETTING, "false")
            .await
            .map_err(|e| e.to_string())?;
        live::LIVE.stop(&host(&app)).await;
    }
    view(&app).await.map_err(|e| e.to_string())
}

#[tauri::command(rename_all = "camelCase")]
pub async fn always_on_status(app: AppHandle) -> Result<AlwaysOnView, String> {
    view(&app).await.map_err(|e| e.to_string())
}

#[tauri::command(rename_all = "camelCase")]
pub async fn always_on_pause(app: AppHandle) -> Result<AlwaysOnView, String> {
    live::LIVE
        .pause(&host(&app))
        .await
        .map_err(|e| e.to_string())?;
    view(&app).await.map_err(|e| e.to_string())
}

/// Resume, and Try again after "Microphone unavailable" or "Couldn't save".
#[tauri::command(rename_all = "camelCase")]
pub async fn always_on_resume(app: AppHandle) -> Result<AlwaysOnView, String> {
    live::LIVE
        .resume(&host(&app))
        .await
        .map_err(|e| e.to_string())?;
    view(&app).await.map_err(|e| e.to_string())
}

/// `off` or `HH:MM-HH:MM`. Always on pauses and resumes by itself at the
/// next tick; Today recordings aren't affected.
#[tauri::command(rename_all = "camelCase")]
pub async fn quiet_hours_set(app: AppHandle, value: String) -> Result<String, String> {
    let state = app_state(&app).map_err(|e| e.to_string())?;
    let v = ao::check_quiet_hours(&value).map_err(|e| e.to_string())?;
    save(&state, ao::QUIET_HOURS_SETTING, &v)
        .await
        .map_err(|e| e.to_string())?;
    log::info!(
        "Always on: quiet hours {}",
        if v == "off" { "off" } else { "set" }
    );
    Ok(v)
}

/// How many Always on recordings `value` would delete now (the
/// confirmation's count).
#[tauri::command(rename_all = "camelCase")]
pub async fn always_on_keep_preview(app: AppHandle, value: String) -> Result<usize, String> {
    let state = app_state(&app).map_err(|e| e.to_string())?;
    let keep = ao::check_keep(&value).map_err(|e| e.to_string())?;
    retention::count(state.database.pool(), keep, chrono::Utc::now())
        .await
        .map_err(|e| AlwaysOnError::Db(e.to_string()).to_string())
}

/// Keep Always on for (after the confirmation): saved, then the sweep runs
/// at once unless something records.
#[tauri::command(rename_all = "camelCase")]
pub async fn always_on_keep_set(app: AppHandle, value: String) -> Result<KeepResult, String> {
    let state = app_state(&app).map_err(|e| e.to_string())?;
    let keep = ao::check_keep(&value).map_err(|e| e.to_string())?;
    save(&state, ao::KEEP_SETTING, keep)
        .await
        .map_err(|e| e.to_string())?;
    log::info!("Always on: keep for {}", keep);
    let sweep = if ao::keep_days(keep).is_some() {
        retention::run_app(&app).await?
    } else {
        retention::Sweep::default()
    };
    Ok(KeepResult {
        keep: keep.to_string(),
        removed: sweep.deleted,
        failed: sweep.failed,
        waiting: sweep.skipped,
    })
}

/// The Recordings list opened an Always on conversation: it is kept by the
/// default Keep Always on for (`unused_90`). Synced with the recording
/// (`opened`, earliest wins), so the other device keeps it too.
#[tauri::command(rename_all = "camelCase")]
pub async fn recording_opened(app: AppHandle, meeting_id: String) -> Result<(), String> {
    let state = app_state(&app).map_err(|e| e.to_string())?;
    sqlx::query(
        "UPDATE meetings SET opened_at = ? WHERE id = ? AND started_by = ? AND opened_at IS NULL",
    )
    .bind(chrono::Utc::now().to_rfc3339())
    .bind(&meeting_id)
    .bind(ao::STARTED_BY)
    .execute(state.database.pool())
    .await
    .map_err(|e| AlwaysOnError::Db(e.to_string()).to_string())?;
    Ok(())
}
// ─── The recording notice (E7) ───────────────────────────────────────────────

async fn notice_text(state: &AppState) -> String {
    setting(state, ao::NOTICE_TEXT_SETTING)
        .await
        .and_then(|t| ao::check_notice(&t).ok())
        .unwrap_or_else(|| ao::DEFAULT_NOTICE_TEXT.to_string())
}

#[tauri::command(rename_all = "camelCase")]
pub async fn recording_notice_get(app: AppHandle) -> Result<String, String> {
    let state = app_state(&app).map_err(|e| e.to_string())?;
    Ok(notice_text(&state).await)
}

/// Settings → Recording: 1 to 280 characters, no control characters.
#[tauri::command(rename_all = "camelCase")]
pub async fn recording_notice_set(app: AppHandle, text: String) -> Result<String, String> {
    let state = app_state(&app).map_err(|e| e.to_string())?;
    let t = ao::check_notice(&text).map_err(|e| e.to_string())?;
    save(&state, ao::NOTICE_TEXT_SETTING, &t)
        .await
        .map_err(|e| e.to_string())?;
    Ok(t)
}

/// The tray's Copy recording notice: the text on the clipboard.
#[tauri::command(rename_all = "camelCase")]
pub async fn recording_notice_copy(app: AppHandle) -> Result<(), String> {
    copy_notice_now(&app).await
}
/// The recording notice on the clipboard (the tray, and the start
/// notifications' Copy recording notice action).
pub async fn copy_notice_now(app: &AppHandle) -> Result<(), String> {
    let state = app_state(app).map_err(|e| e.to_string())?;
    let text = notice_text(&state).await;
    if !write_clipboard(&text) {
        log::warn!("Copy recording notice: the clipboard refused the text");
        return Err(AlwaysOnError::CopyFailed.to_string());
    }
    Ok(())
}

/// Put `text` on the general pasteboard (the counterpart of
/// `ai::connect::clipboard_text`).
#[cfg(target_os = "macos")]
pub fn write_clipboard(text: &str) -> bool {
    use objc::runtime::{Object, BOOL, NO};
    use objc::{class, msg_send, sel, sel_impl};
    let Ok(c) = std::ffi::CString::new(text) else {
        return false;
    };
    unsafe {
        let pb: *mut Object = msg_send![class!(NSPasteboard), generalPasteboard];
        if pb.is_null() {
            return false;
        }
        let s: *mut Object = msg_send![class!(NSString), stringWithUTF8String: c.as_ptr()];
        let kind: *mut Object =
            msg_send![class!(NSString), stringWithUTF8String: c"public.utf8-plain-text".as_ptr()];
        if s.is_null() || kind.is_null() {
            return false;
        }
        let _: isize = msg_send![pb, clearContents];
        let ok: BOOL = msg_send![pb, setString: s forType: kind];
        ok != NO
    }
}

#[cfg(not(target_os = "macos"))]
pub fn write_clipboard(_text: &str) -> bool {
    false
}

// ─── Open at login (§6.9) ────────────────────────────────────────────────────

#[tauri::command(rename_all = "camelCase")]
pub async fn login_item_status() -> Result<LoginStatus, String> {
    tokio::task::spawn_blocking(login_item::status)
        .await
        .map_err(|e| login_item::failed(&e.to_string()))?
}

/// Settings → General → Open at login. On failure the switch goes back and
/// shows the system's message (`LOGIN_ITEM_FAILED: …`).
#[tauri::command(rename_all = "camelCase")]
pub async fn login_item_set(enabled: bool) -> Result<LoginStatus, String> {
    tokio::task::spawn_blocking(move || login_item::set(enabled))
        .await
        .map_err(|e| login_item::failed(&e.to_string()))?
}

// ─── Your day (E3, Pro) ──────────────────────────────────────────────────────

/// The Your day of `day` (`YYYY-MM-DD`, up to 90 days back), if one was made
/// or removed.
#[tauri::command(rename_all = "camelCase")]
pub async fn your_day_get(app: AppHandle, day: String) -> Result<Option<DayNote>, String> {
    let state = app_state(&app).map_err(|e| e.to_string())?;
    let date =
        day_notes::parse_day(&day, chrono::Local::now().date_naive()).map_err(|e| e.to_string())?;
    day_notes::get(state.database.pool(), &date.format("%Y-%m-%d").to_string())
        .await
        .map_err(|e| day_notes::DayError::from(e).to_string())
}

/// Make Your day / Make again (the owner's click).
#[tauri::command(rename_all = "camelCase")]
pub async fn your_day_make(app: AppHandle, day: String) -> Result<DayNote, String> {
    match day_notes::make_in_app(&app, &day, &day_notes::ClickCompleter).await {
        Ok(n) => Ok(n),
        Err(e) => {
            log::warn!("Your day: not made ({})", day_notes::failure_kind(&e));
            Err(e.to_string())
        }
    }
}
