//! The one table of meeting apps (docs/AUTO_RECORDING.md §6.6): which apps
//! are installed, which one holds the microphone in a call, which app a
//! meeting link opens in, and which window is the meeting. Detection
//! (`meeting_end`), the microphone signal, links and windows all read it,
//! so they can't disagree.
//!
//! Link hosts here are plain strings matched against an event's link;
//! nothing in this file is fetched. Installed apps come from Launch
//! Services (allowed in the sandbox; no file scanning, nothing launched).

use crate::capture_engine::{CaptureSource, CaptureTarget, RecordingTargets};
use chrono::{DateTime, Duration, Utc};
use serde::Serialize;

/// Which windows of an app are its meeting, and what to call them.
pub struct WindowRule {
    pub label: &'static str,
    /// The title of one of this app's own windows is a meeting
    pub own_title: Option<fn(&str) -> bool>,
    /// A title that is this meeting whatever app shows it (a browser tab)
    pub any_title: Option<fn(&str) -> bool>,
}

pub struct MeetingApp {
    pub name: &'static str,
    /// Exact bundle ids, for "installed"
    pub bundle_ids: &'static [&'static str],
    /// Lowercase bundle-id prefixes of the process on the microphone
    pub mic_prefixes: &'static [&'static str],
    /// Link patterns: `host`, `*.host` (any subdomain) or `host/path-prefix`
    pub hosts: &'static [&'static str],
    /// Lowercase window owner names (browsers: exact; apps: contained)
    pub owners: &'static [&'static str],
    pub browser: bool,
    /// Runs only in a browser (Google Meet)
    pub web_only: bool,
    pub window: Option<WindowRule>,
}

fn zoom_own(t: &str) -> bool {
    t.contains("zoom meeting") || t == "meeting" || t.contains("zoom webinar")
}
fn zoom_any(t: &str) -> bool {
    t.contains("zoom meeting")
}
fn teams_own(t: &str) -> bool {
    t.contains("meeting") || t.contains("call")
}
fn teams_any(t: &str) -> bool {
    t.contains("microsoft teams") && (t.contains("meeting") || t.contains("call"))
}
fn webex_own(t: &str) -> bool {
    t.contains("meeting")
}
fn slack_own(t: &str) -> bool {
    t.contains("huddle")
}
fn meet_any(t: &str) -> bool {
    t.starts_with("meet - ")
        || t.contains("google meet")
        || meet_hosts().iter().any(|h| t.contains(h))
}

/// Google Meet's link hosts, from the table (host names live only there).
fn meet_hosts() -> &'static [&'static str] {
    MEETING_APPS
        .iter()
        .find(|a| a.web_only)
        .map(|a| a.hosts)
        .unwrap_or(&[])
}
fn whereby_any(t: &str) -> bool {
    t.contains("whereby")
}

const fn app(
    name: &'static str,
    bundle_ids: &'static [&'static str],
    mic_prefixes: &'static [&'static str],
    hosts: &'static [&'static str],
    owners: &'static [&'static str],
    window: Option<WindowRule>,
) -> MeetingApp {
    MeetingApp {
        name,
        bundle_ids,
        mic_prefixes,
        hosts,
        owners,
        browser: false,
        web_only: false,
        window,
    }
}

const fn browser(
    name: &'static str,
    bundle_ids: &'static [&'static str],
    mic_prefixes: &'static [&'static str],
    owner: &'static [&'static str],
) -> MeetingApp {
    MeetingApp {
        name,
        bundle_ids,
        mic_prefixes,
        hosts: &[],
        owners: owner,
        browser: true,
        web_only: false,
        window: None,
    }
}

/// Every meeting app noFriction knows. Order matters only for window
/// labels: own-window rules first (in this order), then any-title rules.
pub static MEETING_APPS: &[MeetingApp] = &[
    MeetingApp {
        name: "Google Meet",
        bundle_ids: &[],
        mic_prefixes: &[],
        hosts: &["meet.google.com"],
        owners: &[],
        browser: false,
        web_only: true,
        window: Some(WindowRule {
            label: "Google Meet",
            own_title: None,
            any_title: Some(meet_any),
        }),
    },
    app(
        "Zoom",
        &["us.zoom.xos"],
        &["us.zoom."],
        &["zoom.us", "*.zoom.us", "zoomgov.com", "*.zoomgov.com"],
        &["zoom"],
        Some(WindowRule {
            label: "Zoom meeting",
            own_title: Some(zoom_own),
            any_title: Some(zoom_any),
        }),
    ),
    app(
        "Microsoft Teams",
        &["com.microsoft.teams2", "com.microsoft.teams"],
        &["com.microsoft.teams"],
        &["teams.microsoft.com", "teams.live.com"],
        &["teams"],
        Some(WindowRule {
            label: "Teams call",
            own_title: Some(teams_own),
            any_title: Some(teams_any),
        }),
    ),
    app(
        "Webex",
        &["Cisco-Systems.Spark", "com.webex.meetingmanager"],
        &["cisco-systems.spark", "com.webex.", "com.cisco.webex"],
        &["*.webex.com"],
        &["webex"],
        Some(WindowRule {
            label: "Webex meeting",
            own_title: Some(webex_own),
            any_title: None,
        }),
    ),
    app(
        "Slack",
        &["com.tinyspeck.slackmacgap"],
        &["com.tinyspeck.slackmacgap"],
        &["app.slack.com/huddle"],
        &["slack"],
        Some(WindowRule {
            label: "Slack huddle",
            own_title: Some(slack_own),
            any_title: None,
        }),
    ),
    app(
        "FaceTime",
        &["com.apple.FaceTime"],
        &["com.apple.facetime", "com.apple.avconferenced"],
        &["facetime.apple.com"],
        &["facetime"],
        None,
    ),
    app(
        "Discord",
        &["com.hnc.Discord"],
        &["com.hnc.discord"],
        &["discord.com", "discord.gg"],
        &["discord"],
        None,
    ),
    app(
        "Whereby",
        &["com.whereby.app"],
        &["com.whereby"],
        &["whereby.com", "*.whereby.com"],
        &["whereby"],
        Some(WindowRule {
            label: "Whereby",
            own_title: None,
            any_title: Some(whereby_any),
        }),
    ),
    app(
        "Around",
        &["co.teamport.around"],
        &["co.teamport.around"],
        &["around.co", "*.around.co"],
        &["around"],
        None,
    ),
    app(
        "GoTo Meeting",
        &["com.logmein.GoToMeeting", "com.logmein.goto"],
        &["com.logmein.goto"],
        &["meet.goto.com", "*.gotomeeting.com"],
        &["goto"],
        None,
    ),
    app(
        "RingCentral",
        &["com.ringcentral.glip", "com.ringcentral.RingCentral"],
        &["com.ringcentral"],
        &["v.ringcentral.com", "meetings.ringcentral.com"],
        &["ringcentral"],
        None,
    ),
    app(
        "Amazon Chime",
        &["com.amazon.Amazon-Chime"],
        &["com.amazon.chime"],
        &["chime.aws", "*.chime.aws"],
        &["chime"],
        None,
    ),
    app(
        "Skype",
        &["com.skype.skype"],
        &["com.skype."],
        &["join.skype.com"],
        &["skype"],
        None,
    ),
    app(
        "WhatsApp",
        &["net.whatsapp.WhatsApp", "desktop.WhatsApp"],
        &["net.whatsapp", "desktop.whatsapp"],
        &["call.whatsapp.com"],
        &["whatsapp"],
        None,
    ),
    app(
        "Telegram",
        &["ru.keepcoder.Telegram"],
        &["ru.keepcoder.telegram"],
        &[],
        &["telegram"],
        None,
    ),
    browser(
        "Google Chrome",
        &["com.google.Chrome"],
        &["com.google.chrome"],
        &["google chrome"],
    ),
    browser(
        "Safari",
        &["com.apple.Safari"],
        &["com.apple.safari", "com.apple.webkit.gpu"],
        &["safari"],
    ),
    browser(
        "Arc",
        &["company.thebrowser.Browser"],
        &["company.thebrowser.browser"],
        &["arc"],
    ),
    browser(
        "Microsoft Edge",
        &["com.microsoft.edgemac"],
        &["com.microsoft.edgemac"],
        &["microsoft edge"],
    ),
    browser(
        "Firefox",
        &["org.mozilla.firefox"],
        &["org.mozilla.firefox"],
        &["firefox"],
    ),
    browser(
        "Brave",
        &["com.brave.Browser"],
        &["com.brave.browser"],
        &["brave browser"],
    ),
    browser(
        "Vivaldi",
        &["com.vivaldi.Vivaldi"],
        &["com.vivaldi.vivaldi"],
        &["vivaldi"],
    ),
    browser(
        "Opera",
        &["com.operasoftware.Opera"],
        &["com.operasoftware.opera"],
        &["opera"],
    ),
];

/// The link Launch Services is asked about to find the default browser
/// (asked, never opened): a Google Meet link, its host from the table.
fn browser_probe_url() -> String {
    format!(
        "https://{}",
        meet_hosts().first().copied().unwrap_or_default()
    )
}

/// Our own bundle id prefixes: never a call app.
const OWN_BUNDLE_PREFIXES: &[&str] = &["com.nofriction.", "ai.nofriction."];

pub fn by_name(name: &str) -> Option<&'static MeetingApp> {
    MEETING_APPS.iter().find(|a| a.name == name)
}

impl MeetingApp {
    fn owns_window(&self, owner: &str) -> bool {
        let o = owner.to_lowercase();
        if self.browser {
            self.owners.iter().any(|k| o == *k)
        } else {
            self.owners.iter().any(|k| o.contains(k))
        }
    }
}

/// The call app a bundle id (of a process on the microphone) belongs to.
pub fn call_app_name(bundle_id: &str) -> Option<&'static str> {
    let b = bundle_id.to_lowercase();
    if b.is_empty() || OWN_BUNDLE_PREFIXES.iter().any(|p| b.starts_with(p)) {
        return None;
    }
    MEETING_APPS
        .iter()
        .find(|a| a.mic_prefixes.iter().any(|p| b.starts_with(p)))
        .map(|a| a.name)
}

/// Label for a window that is an active call or meeting, if it is one.
pub fn window_label(owner: &str, title: &str) -> Option<String> {
    let t = title.trim().to_lowercase();
    if t.is_empty() {
        return None;
    }
    let o = owner.to_lowercase();
    let own = MEETING_APPS.iter().filter_map(|a| {
        let w = a.window.as_ref()?;
        let f = w.own_title?;
        (a.owners.iter().any(|k| o.contains(k)) && f(&t)).then_some(w.label)
    });
    let any = MEETING_APPS.iter().filter_map(|a| {
        let w = a.window.as_ref()?;
        let f = w.any_title?;
        f(&t).then_some(w.label)
    });
    own.chain(any).next().map(str::to_string)
}

// ─── Links ───────────────────────────────────────────────────────────────────

fn host_matches(pattern: &str, host: &str, path: &str) -> bool {
    let (pat_host, pat_path) = match pattern.split_once('/') {
        Some((h, p)) => (h, Some(p)),
        None => (pattern, None),
    };
    let host_ok = match pat_host.strip_prefix("*.") {
        Some(base) => host == base || host.ends_with(&format!(".{}", base)),
        None => host == pat_host,
    };
    host_ok && pat_path.map_or(true, |p| path.trim_start_matches('/').starts_with(p))
}

/// The meeting apps on this Mac (display names) and the default browser.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
pub struct Installed {
    pub apps: Vec<&'static str>,
    pub default_browser: Option<&'static str>,
}

impl Installed {
    fn has(&self, name: &str) -> bool {
        self.apps.contains(&name)
    }
}

/// Where a meeting link opens: the app to look in (None: unknown browser)
/// and the link's host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LinkTarget {
    pub app: Option<&'static str>,
    pub host: String,
}

/// The app a meeting link opens in: the app whose host matches, if it is
/// installed; else the default browser (Meet is always the browser). None
/// for a link no meeting app claims.
pub fn app_for_link(link: &str, installed: &Installed) -> Option<LinkTarget> {
    let url = url::Url::parse(link.trim()).ok()?;
    let host = url.host_str()?.trim_start_matches("www.").to_lowercase();
    let found = MEETING_APPS
        .iter()
        .find(|a| a.hosts.iter().any(|p| host_matches(p, &host, url.path())))?;
    let app = if found.web_only || !installed.has(found.name) {
        installed.default_browser
    } else {
        Some(found.name)
    };
    Some(LinkTarget { app, host })
}

/// The meeting's window among `sources` (largest first): a window of the
/// link's app that is a meeting window; in a browser also a `Meet - ` tab or
/// one naming the link's host. Without a link, any meeting window.
pub fn choose_window(
    sources: &[CaptureSource],
    target: Option<&LinkTarget>,
) -> Option<CaptureTarget> {
    let app = target.and_then(|t| t.app).and_then(by_name);
    let host = target.map(|t| t.host.as_str());
    sources
        .iter()
        .filter(|s| matches!(s.target, CaptureTarget::Window { .. }))
        .filter(|s| {
            let owner = s.app_name.as_deref().unwrap_or_default();
            let title = s.title.trim().to_lowercase();
            let label = window_label(owner, &s.title).is_some();
            let names_host = host.is_some_and(|h| !h.is_empty() && title.contains(h));
            match app {
                Some(a) if a.browser => {
                    a.owns_window(owner) && (label || names_host || title.starts_with("meet - "))
                }
                Some(a) => a.owns_window(owner) && label,
                None => label || names_host,
            }
        })
        .max_by_key(|s| (s.width as u64) * (s.height as u64))
        .map(|s| s.target.clone())
}

// ─── The Meeting window, over a recording ────────────────────────────────────

/// No window this long after the start: the whole screen (and keep looking).
pub const FIND_WITHIN_SECS: i64 = 120;
/// The window gone this long: the whole screen.
pub const LOST_FOR_SECS: i64 = 30;

/// What a Meeting-window recording captures as windows come and go (pure).
#[derive(Debug, Clone, PartialEq)]
pub struct WindowTracker {
    started: DateTime<Utc>,
    current: Option<CaptureTarget>,
    lost_since: Option<DateTime<Utc>>,
    fell_back: bool,
}

impl WindowTracker {
    pub fn new(started: DateTime<Utc>) -> Self {
        Self {
            started,
            current: None,
            lost_since: None,
            fell_back: false,
        }
    }

    /// One look at the windows: `found` is the meeting's window now.
    pub fn tick(&mut self, now: DateTime<Utc>, found: Option<CaptureTarget>) -> RecordingTargets {
        if let Some(w) = found {
            self.current = Some(w.clone());
            self.lost_since = None;
            self.fell_back = false;
            return RecordingTargets::These(vec![w]);
        }
        if let Some(w) = self.current.clone() {
            let since = *self.lost_since.get_or_insert(now);
            if now - since < Duration::seconds(LOST_FOR_SECS) {
                return RecordingTargets::These(vec![w]);
            }
            self.current = None;
            self.fell_back = true;
        }
        if self.fell_back || now - self.started >= Duration::seconds(FIND_WITHIN_SECS) {
            self.fell_back = true;
            RecordingTargets::WholeScreen
        } else {
            RecordingTargets::Nothing
        }
    }
}

// ─── Installed apps (Launch Services) ────────────────────────────────────────

#[cfg(target_os = "macos")]
fn lookup_installed() -> Installed {
    use objc::runtime::Object;
    use objc::{class, msg_send, sel, sel_impl};
    unsafe fn ns(s: &str) -> *mut Object {
        let c = std::ffi::CString::new(s).unwrap_or_default();
        msg_send![class!(NSString), stringWithUTF8String: c.as_ptr()]
    }
    unsafe fn rust(s: *mut Object) -> Option<String> {
        if s.is_null() {
            return None;
        }
        let utf8: *const std::os::raw::c_char = msg_send![s, UTF8String];
        (!utf8.is_null()).then(|| {
            std::ffi::CStr::from_ptr(utf8)
                .to_string_lossy()
                .into_owned()
        })
    }
    objc::rc::autoreleasepool(|| unsafe {
        let ws: *mut Object = msg_send![class!(NSWorkspace), sharedWorkspace];
        if ws.is_null() {
            return Installed::default();
        }
        let mut out = Installed::default();
        for a in MEETING_APPS {
            let present = a.bundle_ids.iter().any(|id| {
                let url: *mut Object = msg_send![ws, URLForApplicationWithBundleIdentifier: ns(id)];
                !url.is_null()
            });
            if present {
                out.apps.push(a.name);
            }
        }
        let probe: *mut Object = msg_send![class!(NSURL), URLWithString: ns(&browser_probe_url())];
        if !probe.is_null() {
            let app_url: *mut Object = msg_send![ws, URLForApplicationToOpenURL: probe];
            if !app_url.is_null() {
                let bundle: *mut Object = msg_send![class!(NSBundle), bundleWithURL: app_url];
                if !bundle.is_null() {
                    let id: *mut Object = msg_send![bundle, bundleIdentifier];
                    if let Some(id) = rust(id) {
                        out.default_browser = MEETING_APPS
                            .iter()
                            .filter(|a| a.browser)
                            .find(|a| a.bundle_ids.iter().any(|b| b.eq_ignore_ascii_case(&id)))
                            .map(|a| a.name);
                    }
                }
            }
        }
        out
    })
}

#[cfg(not(target_os = "macos"))]
fn lookup_installed() -> Installed {
    Installed::default()
}

/// The meeting apps on this Mac, cached for 10 minutes. Blocking (Launch
/// Services): call from a blocking context.
pub fn installed_meeting_apps() -> Installed {
    use once_cell::sync::Lazy;
    use parking_lot::Mutex;
    static CACHE: Lazy<Mutex<Option<(std::time::Instant, Installed)>>> =
        Lazy::new(|| Mutex::new(None));
    if let Some((at, i)) = CACHE.lock().as_ref() {
        if at.elapsed() < std::time::Duration::from_secs(600) {
            return i.clone();
        }
    }
    let fresh = lookup_installed();
    *CACHE.lock() = Some((std::time::Instant::now(), fresh.clone()));
    fresh
}

/// One row of Settings' "Meeting apps on this Mac".
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct InstalledApp {
    pub name: String,
    /// The default browser, listed for Google Meet
    pub for_meet: bool,
}

/// Settings' list: the installed meeting apps, then the default browser
/// "(for Google Meet)".
pub fn settings_list(installed: &Installed) -> Vec<InstalledApp> {
    let mut out: Vec<InstalledApp> = installed
        .apps
        .iter()
        .filter(|n| by_name(n).is_some_and(|a| !a.browser))
        .map(|n| InstalledApp {
            name: n.to_string(),
            for_meet: false,
        })
        .collect();
    if let Some(b) = installed.default_browser {
        out.push(InstalledApp {
            name: b.to_string(),
            for_meet: true,
        });
    }
    out
}

/// The Meeting-window resolver of a Today recording (§6.6).
pub mod live {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};
    use tauri::{AppHandle, Manager};

    static GENERATION: AtomicU64 = AtomicU64::new(0);
    /// Recordings whose Meeting window wasn't found, so the whole screen was
    /// used (§11: the Today item says so). Ids only; this run of the app.
    static WINDOW_NOT_FOUND: once_cell::sync::Lazy<parking_lot::Mutex<std::collections::HashSet<String>>> =
        once_cell::sync::Lazy::new(Default::default);

    /// The Meeting window of recording `meeting_id` wasn't found and the
    /// whole screen was used.
    pub fn window_not_found(meeting_id: &str) -> bool {
        WINDOW_NOT_FOUND.lock().contains(meeting_id)
    }

    fn note_window_not_found(app: &AppHandle, meeting_id: &str) {
        use tauri::Emitter;
        {
            let mut set = WINDOW_NOT_FOUND.lock();
            if set.len() >= 200 {
                set.clear();
            }
            if !set.insert(meeting_id.to_string()) {
                return;
            }
        }
        let _ = app.emit(crate::autorecord::CHANGED_EVENT, ());
    }

    /// The recording stopped: the resolver ends at its next look.
    pub fn stop() {
        GENERATION.fetch_add(1, Ordering::SeqCst);
    }

    /// Every 10 s find the meeting's window and capture only it, for this
    /// recording (the capture picker's saved targets are never written).
    /// Never asks for Screen Recording: without it nothing is listed and
    /// the recording is audio only.
    pub fn start(app: AppHandle, meeting_id: String, meeting_url: Option<String>) {
        let my_gen = GENERATION.fetch_add(1, Ordering::SeqCst) + 1;
        tauri::async_runtime::spawn(async move {
            let installed = tokio::task::spawn_blocking(installed_meeting_apps)
                .await
                .unwrap_or_default();
            let target = meeting_url
                .as_deref()
                .and_then(|u| app_for_link(u, &installed));
            let mut tracker = WindowTracker::new(Utc::now());
            let mut last: Option<RecordingTargets> = None;
            log::info!(
                "Meeting window: looking for recording {} (app known: {})",
                meeting_id,
                target.as_ref().is_some_and(|t| t.app.is_some())
            );
            loop {
                if GENERATION.load(Ordering::SeqCst) != my_gen {
                    break;
                }
                let Some(state) = app.try_state::<crate::AppState>() else {
                    break;
                };
                let ours = matches!(crate::recording_state::active_for(&state),
                    crate::recording_state::Active::Recording { meeting_id: ref m, .. } if *m == meeting_id);
                if !ours {
                    break;
                }
                let allowed = crate::commands::check_screen_recording_permission();
                let found = if allowed {
                    let t = target.clone();
                    tokio::task::spawn_blocking(move || {
                        crate::capture_engine::CaptureEngine::list_capture_sources(false)
                            .ok()
                            .and_then(|s| choose_window(&s, t.as_ref()))
                    })
                    .await
                    .ok()
                    .flatten()
                } else {
                    None
                };
                let want = tracker.tick(Utc::now(), found);
                if last.as_ref() != Some(&want) {
                    match &want {
                        RecordingTargets::These(t) => log::info!(
                            "Meeting window: recording {} captures {}",
                            meeting_id,
                            t.iter().map(|x| x.key()).collect::<Vec<_>>().join(", ")
                        ),
                        RecordingTargets::WholeScreen => {
                            log::info!("Meeting window: none found for recording {}, using the whole screen", meeting_id);
                            // Without Screen Recording the item says "Screens are off" instead
                            if allowed {
                                note_window_not_found(&app, &meeting_id);
                            }
                        }
                        RecordingTargets::Nothing => {}
                    }
                    state
                        .capture_engine
                        .read()
                        .set_recording_override(Some(want.clone()));
                    last = Some(want);
                }
                drop(state);
                tokio::time::sleep(std::time::Duration::from_secs(10)).await;
            }
        });
    }
}

#[cfg(test)]
mod tests;
