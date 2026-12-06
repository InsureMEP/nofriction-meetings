// noFriction - menu bar (tray) icon. Right-click: Start Recording · Stop ·
// Pause · Resume · Mark · Type a Note · Today ▸ · Always on · Copy recording
// notice · Open noFriction · Settings… · Quit. Nothing else
// (docs/design/FADELL_AUDIT.md F-22): the time limit, +15 min and the
// "seems to have ended" countdown live in the window's banner. Today,
// Always on and Copy recording notice: docs/AUTO_RECORDING.md §5.2, §5.5,
// §5.6. The icon is the red recording dot while anything records, Always on
// included (§5.5 Indicator).

use once_cell::sync::OnceCell;
use std::sync::atomic::{AtomicU8, Ordering};
use tauri::{
    menu::{
        CheckMenuItem, CheckMenuItemBuilder, MenuBuilder, MenuItem, MenuItemBuilder,
        PredefinedMenuItem, Submenu, SubmenuBuilder,
    },
    tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent},
    AppHandle, Emitter, Listener, Manager, Runtime, Wry,
};

const TRAY_ID: &str = "nofriction-main-tray";

/// The Start Recording item: its label shows the remembered type and
/// length ("Start Recording (Meeting, 60 min)"; `timed_recording::start_label`).
static START_ITEM: OnceCell<MenuItem<Wry>> = OnceCell::new();
/// The checkable Always on item.
static ALWAYS_ON_ITEM: OnceCell<CheckMenuItem<Wry>> = OnceCell::new();
/// Today ▸: one checkable item per meeting of today's plan.
static TODAY_MENU: OnceCell<Submenu<Wry>> = OnceCell::new();
/// What the tray shows now: 0 not set yet, 1 the template glyph, 2 the red dot.
static ICON_SHOWN: AtomicU8 = AtomicU8::new(0);
/// The Always on item's check as last set: 0 not set yet, 1 off, 2 on.
static ALWAYS_ON_SHOWN: AtomicU8 = AtomicU8::new(0);

/// Sent to the window when the tray's Always on needs it: the notice was
/// never accepted on this Mac, or turning on failed (no speech model, no
/// microphone). The Always on card takes it from there.
pub const ALWAYS_ON_REQUEST_EVENT: &str = "tray:always_on";

pub fn set_start_recording_label<R: Runtime>(_app: &AppHandle<R>, what: &str) {
    if let Some(item) = START_ITEM.get() {
        let _ = item.set_text(format!("Start Recording ({})", what));
    }
}

/// The Start item's whole text: "Record BIO 101" while something is up
/// next (up_next.rs); clicking it then starts that.
pub fn set_start_item_text<R: Runtime>(_app: &AppHandle<R>, text: &str) {
    if let Some(item) = START_ITEM.get() {
        let _ = item.set_text(text);
    }
}

/// Tray menu item IDs
pub mod tray_ids {
    pub const START_RECORDING: &str = "tray_start_recording";
    pub const STOP_RECORDING: &str = "tray_stop_recording";
    pub const PAUSE_RECORDING: &str = "tray_pause_recording";
    pub const RESUME_RECORDING: &str = "tray_resume_recording";
    pub const MARK_MOMENT: &str = "tray_mark_moment";
    pub const TYPE_NOTE: &str = "tray_type_note";
    pub const ASK: &str = "tray_ask";
    pub const SHOW_WINDOW: &str = "tray_show_window";
    pub const OPEN_SETTINGS: &str = "tray_open_settings";
    pub const TODAY: &str = "tray_today";
    /// Today ▸ item ids are this prefix + the plan item's id
    pub const TODAY_ITEM_PREFIX: &str = "tray_today_item:";
    /// Today ▸ with Today off: "Plan today from my calendar…" (Settings)
    pub const TODAY_TURN_ON: &str = "tray_today_turn_on";
    pub const TODAY_NOTE: &str = "tray_today_note";
    pub const ALWAYS_ON: &str = "tray_always_on";
    pub const COPY_NOTICE: &str = "tray_copy_recording_notice";
}

/// A Today ▸ item's text: "9:00 AM  Design review", with the state when it
/// can't be changed any more.
pub fn today_label(start_local: &str, title: &str, state: crate::autorecord::ItemState) -> String {
    use crate::autorecord::ItemState;
    let title: String = if title.chars().count() > 60 {
        format!("{}…", title.chars().take(59).collect::<String>())
    } else {
        title.to_string()
    };
    let suffix = match state {
        ItemState::Planned => "",
        ItemState::Recording => " · Recording now",
        ItemState::Recorded => " · Recorded",
        ItemState::Missed => " · Missed",
        ItemState::Canceled => " · Canceled",
    };
    format!("{}  {}{}", start_local, title, suffix)
}

/// The red dot shows while anything records, Always on included.
pub fn shows_recording(active: &crate::recording_state::Active) -> bool {
    !matches!(active, crate::recording_state::Active::None)
}

/// Build the menu bar icon with its right-click menu
pub fn create_tray(app: &AppHandle) -> tauri::Result<()> {
    if app.tray_by_id(TRAY_ID).is_some() {
        log::warn!("System tray already exists, skipping creation");
        return Ok(());
    }

    let start_item =
        MenuItemBuilder::with_id(tray_ids::START_RECORDING, "Start Recording").build(app)?;
    let today_menu = SubmenuBuilder::with_id(app, tray_ids::TODAY, "Today")
        .item(
            &MenuItemBuilder::with_id(tray_ids::TODAY_NOTE, "Reading your calendar…")
                .enabled(false)
                .build(app)?,
        )
        .build()?;
    let always_on_item = CheckMenuItemBuilder::with_id(tray_ids::ALWAYS_ON, "Always on")
        .checked(false)
        .build(app)?;

    let menu = MenuBuilder::new(app)
        .item(&start_item)
        .item(&MenuItemBuilder::with_id(tray_ids::STOP_RECORDING, "Stop").build(app)?)
        .item(&MenuItemBuilder::with_id(tray_ids::PAUSE_RECORDING, "Pause").build(app)?)
        .item(&MenuItemBuilder::with_id(tray_ids::RESUME_RECORDING, "Resume").build(app)?)
        .item(&MenuItemBuilder::with_id(tray_ids::MARK_MOMENT, "Mark").build(app)?)
        .item(
            // The key is shown beside it; the global key is what acts
            &MenuItemBuilder::with_id(tray_ids::TYPE_NOTE, "Type a Note")
                .accelerator(crate::quick_note::MENU_ACCELERATOR)
                .build(app)?,
        )
        .item(
            &MenuItemBuilder::with_id(tray_ids::ASK, "Ask About This Recording")
                .accelerator(crate::quick_note::ASK_MENU_ACCELERATOR)
                .build(app)?,
        )
        .separator()
        .item(&today_menu)
        .item(&always_on_item)
        .item(&MenuItemBuilder::with_id(tray_ids::COPY_NOTICE, "Copy recording notice").build(app)?)
        .separator()
        .item(
            &MenuItemBuilder::with_id(tray_ids::SHOW_WINDOW, "Open noFriction")
                .accelerator("CmdOrCtrl+Shift+N")
                .build(app)?,
        )
        .item(&MenuItemBuilder::with_id(tray_ids::OPEN_SETTINGS, "Settings…").build(app)?)
        .separator()
        .item(&PredefinedMenuItem::quit(app, Some("Quit noFriction"))?)
        .build()?;

    let _tray = TrayIconBuilder::with_id(TRAY_ID)
        // Monochrome template glyph: macOS tints it for light/dark menu bars
        .icon(tauri::image::Image::from_bytes(include_bytes!(
            "../icons/tray-template.png"
        ))?)
        .icon_as_template(true)
        .menu(&menu)
        .show_menu_on_left_click(false)
        .on_menu_event(|app, event| {
            handle_tray_event(app, event.id().as_ref());
        })
        .on_tray_icon_event(|tray, event| {
            if let TrayIconEvent::Click {
                button: MouseButton::Left,
                button_state: MouseButtonState::Up,
                ..
            } = event
            {
                show_window(tray.app_handle());
            }
        })
        .build(app)?;
    ICON_SHOWN.store(1, Ordering::SeqCst);

    let _ = START_ITEM.set(start_item);
    let _ = TODAY_MENU.set(today_menu);
    let _ = ALWAYS_ON_ITEM.set(always_on_item);

    // Today ▸ follows the plan; the icon and Always on follow what records
    let handle = app.clone();
    app.listen(crate::autorecord::CHANGED_EVENT, move |_| {
        let app = handle.clone();
        tauri::async_runtime::spawn(async move { refresh_today(&app).await });
    });
    let handle = app.clone();
    app.listen(crate::always_on::CHANGED_EVENT, move |_| {
        sync_indicator(&handle, true);
    });
    start_indicator(app.clone());

    log::info!("System tray created (ID: {})", TRAY_ID);
    Ok(())
}

/// Every second: the icon (red dot while anything records) and the Always
/// on check. Only a change touches the menu bar. Today ▸ is read again
/// when the icon changes (a Today item started or stopped).
fn start_indicator(app: AppHandle) {
    tauri::async_runtime::spawn(async move {
        refresh_today(&app).await;
        loop {
            if sync_indicator(&app, false) {
                refresh_today(&app).await;
            }
            tokio::time::sleep(std::time::Duration::from_secs(1)).await;
        }
    });
}

/// Set the icon and the Always on check from what is on now; true when the
/// icon changed. `force` sets the check even if it looks unchanged (a click
/// toggles a check by itself).
fn sync_indicator(app: &AppHandle, force: bool) -> bool {
    let recording = shows_recording(&crate::recording_state::active());
    let want = if recording { 2 } else { 1 };
    let icon_changed = ICON_SHOWN.swap(want, Ordering::SeqCst) != want;
    if icon_changed {
        if let Some(tray) = app.tray_by_id(TRAY_ID) {
            let bytes: &[u8] = if recording {
                include_bytes!("../icons/tray-recording.png")
            } else {
                include_bytes!("../icons/tray-template.png")
            };
            match tauri::image::Image::from_bytes(bytes) {
                Ok(img) => {
                    let _ = tray.set_icon(Some(img));
                    // The dot is red: not a template (macOS would tint it)
                    let _ = tray.set_icon_as_template(!recording);
                }
                Err(e) => log::warn!("Tray icon couldn't be read ({})", e),
            }
        }
    }
    let on = crate::always_on::live::LIVE.is_on();
    let want = if on { 2 } else { 1 };
    if ALWAYS_ON_SHOWN.swap(want, Ordering::SeqCst) != want || force {
        if let Some(item) = ALWAYS_ON_ITEM.get() {
            let _ = item.set_checked(on);
        }
    }
    icon_changed
}

/// Rebuild Today ▸ from today's plan.
async fn refresh_today(app: &AppHandle) {
    use crate::autorecord::live::Host;
    let Some(menu) = TODAY_MENU.get() else { return };
    if app.try_state::<crate::AppState>().is_none() {
        return;
    }
    let host = crate::autorecord::live::AppHost { app: app.clone() };
    let enabled = crate::autorecord::live::enabled(&host).await;
    let day = crate::autorecord::local_day(chrono::Local::now().fixed_offset());
    let items = if enabled {
        match crate::autorecord::store::load_day(host.pool(), &day).await {
            Ok(items) => items,
            Err(e) => {
                log::warn!("Tray: couldn't read today's plan ({})", e);
                return;
            }
        }
    } else {
        Vec::new()
    };
    let more = crate::autorecord::live::MONITOR.more(&day);

    if let Ok(old) = menu.items() {
        for item in old {
            let _ = menu.remove(&item);
        }
    }
    if !enabled {
        if let Ok(item) =
            MenuItemBuilder::with_id(tray_ids::TODAY_TURN_ON, "Plan today from my calendar…")
                .build(app)
        {
            let _ = menu.append(&item);
        }
        return;
    }
    if items.is_empty() {
        if let Ok(item) =
            MenuItemBuilder::with_id(tray_ids::TODAY_NOTE, "Nothing on your calendar today")
                .enabled(false)
                .build(app)
        {
            let _ = menu.append(&item);
        }
    }
    for it in &items {
        let start = it
            .start_at
            .with_timezone(&chrono::Local)
            .format("%-I:%M %p")
            .to_string();
        let built = CheckMenuItemBuilder::with_id(
            format!("{}{}", tray_ids::TODAY_ITEM_PREFIX, it.id),
            today_label(&start, &it.title, it.state),
        )
        .checked(it.record)
        .enabled(it.state == crate::autorecord::ItemState::Planned)
        .build(app);
        if let Ok(item) = built {
            let _ = menu.append(&item);
        }
    }
    if more > 0 {
        if let Ok(item) = MenuItemBuilder::with_id(
            tray_ids::TODAY_NOTE,
            format!("+{} more in your calendar", more),
        )
        .enabled(false)
        .build(app)
        {
            let _ = menu.append(&item);
        }
    }
}

/// A Today ▸ item was clicked: its Record switch flips (`today_set_item`).
fn toggle_today_item(app: &AppHandle, id: &str) {
    use crate::autorecord::live::Host;
    let app = app.clone();
    let id = id.to_string();
    tauri::async_runtime::spawn(async move {
        if app.try_state::<crate::AppState>().is_none() {
            return;
        }
        let host = crate::autorecord::live::AppHost { app: app.clone() };
        let day = crate::autorecord::local_day(chrono::Local::now().fixed_offset());
        let result = match crate::autorecord::store::load_item(host.pool(), &id).await {
            Ok(Some(item)) => {
                let patch = crate::commands::today::Patch {
                    record: Some(!item.record),
                    ..Default::default()
                };
                crate::commands::today::set_item(host.pool(), &day, &id, &patch, chrono::Utc::now())
                    .await
                    .map(|_| ())
            }
            Ok(None) => Err(crate::autorecord::TodayError::NotFound),
            Err(e) => Err(e.into()),
        };
        match result {
            Ok(()) => log::info!("Today: item {} changed from the menu bar", id),
            Err(e) => log::warn!(
                "Today: menu bar change of {} refused ({})",
                id,
                crate::autorecord::error_code(&e)
            ),
        }
        // Either way the menu and the window read the plan again
        let _ = app.emit(crate::autorecord::CHANGED_EVENT, ());
    });
}

/// The Always on item: off turns it off; on turns it on when the notice was
/// accepted on this Mac, else (or if it can't start) the window opens and
/// the Always on card shows the notice or the reason.
fn toggle_always_on(app: &AppHandle) {
    let app = app.clone();
    tauri::async_runtime::spawn(async move {
        let on = crate::always_on::live::LIVE.is_on();
        let accepted = match app.try_state::<crate::AppState>() {
            Some(state) => {
                state
                    .settings
                    .get(crate::always_on::NOTICE_SETTING)
                    .await
                    .ok()
                    .flatten()
                    .as_deref()
                    == Some("true")
            }
            None => false,
        };
        if on || accepted {
            if let Err(e) = crate::commands::always_on::always_on_set(app.clone(), !on, false).await
            {
                log::warn!(
                    "Always on: menu bar change refused ({})",
                    e.split(':').next().unwrap_or_default()
                );
                show_window(&app);
                emit_to_frontend(&app, ALWAYS_ON_REQUEST_EVENT);
            }
        } else {
            show_window(&app);
            emit_to_frontend(&app, ALWAYS_ON_REQUEST_EVENT);
        }
        sync_indicator(&app, true);
    });
}

/// Copy recording notice: the text on the clipboard, then a notification
/// (the menu bar has no other way to say it worked).
fn copy_recording_notice(app: &AppHandle) {
    let app = app.clone();
    tauri::async_runtime::spawn(async move {
        match crate::commands::always_on::recording_notice_copy(app.clone()).await {
            Ok(()) => {
                crate::notifications::post(
                    &app,
                    "Recording notice copied",
                    "Paste it in the meeting chat.",
                );
            }
            Err(_) => {
                crate::notifications::post(
                    &app,
                    "Couldn't copy",
                    "The recording notice wasn't put on the clipboard.",
                );
            }
        }
    });
}

fn show_window<R: Runtime>(app: &AppHandle<R>) {
    if let Some(window) = app.get_webview_window("main") {
        let _ = window.show();
        let _ = window.set_focus();
    }
}

/// Handle tray menu events
fn handle_tray_event(app: &AppHandle, id: &str) {
    if let Some(item_id) = id.strip_prefix(tray_ids::TODAY_ITEM_PREFIX) {
        log::info!("Tray menu event: today item");
        toggle_today_item(app, item_id);
        return;
    }
    log::info!("Tray menu event: {}", id);
    match id {
        // What is up next, if anything is; else the remembered type and length
        tray_ids::START_RECORDING => {
            if !crate::up_next::live::start_from_tray(app) {
                emit_to_frontend(app, "tray:start_recording")
            }
        }
        tray_ids::STOP_RECORDING => emit_to_frontend(app, "tray:stop_recording"),
        tray_ids::PAUSE_RECORDING => emit_to_frontend(app, "tray:pause_recording"),
        tray_ids::RESUME_RECORDING => emit_to_frontend(app, "tray:resume_recording"),
        tray_ids::MARK_MOMENT => crate::markers::commands::mark_from_shortcut(app),
        tray_ids::TYPE_NOTE => crate::quick_note::toggle(app),
        tray_ids::ASK => crate::quick_note::toggle_ask(app),
        tray_ids::SHOW_WINDOW => show_window(app),
        tray_ids::OPEN_SETTINGS | tray_ids::TODAY_TURN_ON => {
            emit_to_frontend(app, "menu:settings");
            show_window(app);
        }
        tray_ids::ALWAYS_ON => toggle_always_on(app),
        tray_ids::COPY_NOTICE => copy_recording_notice(app),
        _ => log::debug!("Unhandled tray event: {}", id),
    }
}

fn emit_to_frontend<R: Runtime>(app: &AppHandle<R>, event: &str) {
    if let Err(e) = app.emit(event, ()) {
        log::error!("Failed to emit {}: {}", event, e);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::autorecord::ItemState;
    use crate::recording_state::Active;

    #[test]
    fn today_item_text() {
        assert_eq!(
            today_label("9:00 AM", "Design review", ItemState::Planned),
            "9:00 AM  Design review"
        );
        assert_eq!(
            today_label("9:00 AM", "Design review", ItemState::Missed),
            "9:00 AM  Design review · Missed"
        );
        let long = "x".repeat(80);
        let label = today_label("1:30 PM", &long, ItemState::Recording);
        assert!(label.ends_with("… · Recording now"), "{}", label);
        assert_eq!(
            label.chars().count(),
            "1:30 PM  ".len() + 60 + " · Recording now".chars().count()
        );
    }

    #[test]
    fn red_dot_while_anything_records() {
        assert!(!shows_recording(&Active::None));
        assert!(shows_recording(&Active::AlwaysOn { conversation: None }));
        assert!(shows_recording(&Active::Recording {
            meeting_id: "m".into(),
            started_by: Some("today".into()),
            plan_item_id: None,
        }));
    }
}
