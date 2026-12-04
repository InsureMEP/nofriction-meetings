//! The meeting-app table (docs/AUTO_RECORDING.md §6.6): same answers as the
//! table `meeting_end.rs` had, links → apps, the meeting's window.

use super::*;

/// `meeting_end::CALL_APPS` before it moved here (main 64eec1d).
const OLD_CALL_APPS: &[(&str, &str)] = &[
    ("us.zoom.", "Zoom"),
    ("com.microsoft.teams", "Microsoft Teams"),
    ("cisco-systems.spark", "Webex"),
    ("com.webex.", "Webex"),
    ("com.cisco.webex", "Webex"),
    ("com.tinyspeck.slackmacgap", "Slack"),
    ("com.apple.facetime", "FaceTime"),
    ("com.apple.avconferenced", "FaceTime"),
    ("com.hnc.discord", "Discord"),
    ("com.google.chrome", "Google Chrome"),
    ("com.apple.safari", "Safari"),
    ("com.apple.webkit.gpu", "Safari"),
    ("company.thebrowser.browser", "Arc"),
    ("com.microsoft.edgemac", "Microsoft Edge"),
    ("org.mozilla.firefox", "Firefox"),
    ("com.brave.browser", "Brave"),
    ("com.vivaldi.vivaldi", "Vivaldi"),
    ("com.operasoftware.opera", "Opera"),
    ("co.teamport.around", "Around"),
    ("com.whereby", "Whereby"),
    ("com.skype.", "Skype"),
    ("com.logmein.goto", "GoTo Meeting"),
    ("com.ringcentral", "RingCentral"),
    ("com.amazon.chime", "Amazon Chime"),
    ("net.whatsapp", "WhatsApp"),
    ("desktop.whatsapp", "WhatsApp"),
    ("ru.keepcoder.telegram", "Telegram"),
];

#[test]
fn the_table_answers_what_call_apps_did() {
    for (prefix, name) in OLD_CALL_APPS {
        for id in [
            prefix.to_string(),
            format!("{}helper", prefix),
            prefix.to_uppercase(),
        ] {
            assert_eq!(call_app_name(&id), Some(*name), "{}", id);
        }
    }
    let every_prefix: usize = MEETING_APPS.iter().map(|a| a.mic_prefixes.len()).sum();
    assert_eq!(every_prefix, OLD_CALL_APPS.len(), "no prefix added or lost");
    for own in [
        "com.nofriction.meetings",
        "ai.nofriction.meetings",
        "",
        "com.apple.Music",
    ] {
        assert_eq!(call_app_name(own), None, "{}", own);
    }
}

#[test]
fn window_labels_as_before() {
    let cases: &[(&str, &str, Option<&str>)] = &[
        ("zoom.us", "Zoom Meeting", Some("Zoom meeting")),
        ("zoom.us", "Meeting", Some("Zoom meeting")),
        ("zoom.us", "Zoom Webinar", Some("Zoom meeting")),
        ("zoom.us", "Zoom Workplace", None),
        (
            "Microsoft Teams",
            "Weekly sync | Meeting | Microsoft Teams",
            Some("Teams call"),
        ),
        ("Microsoft Teams", "Call with Dana", Some("Teams call")),
        ("Webex", "Personal Room Meeting", Some("Webex meeting")),
        ("Slack", "Huddle in #eng", Some("Slack huddle")),
        ("Arc", "Meet - xyz-abcd-efg", Some("Google Meet")),
        ("Google Chrome", "Google Meet", Some("Google Meet")),
        (
            "Safari",
            "meet.google.com/abc-defg-hij",
            Some("Google Meet"),
        ),
        ("Google Chrome", "Zoom Meeting", Some("Zoom meeting")),
        (
            "Google Chrome",
            "Standup | Microsoft Teams meeting",
            Some("Teams call"),
        ),
        ("Firefox", "Whereby - room", Some("Whereby")),
        ("Safari", "Inbox", None),
        ("zoom.us", "", None),
    ];
    for (owner, title, want) in cases {
        assert_eq!(
            window_label(owner, title).as_deref(),
            *want,
            "{} / {}",
            owner,
            title
        );
        assert_eq!(
            crate::meeting_end::meeting_window_label(owner, title).as_deref(),
            *want
        );
    }
}

fn installed(apps: &[&'static str], browser: Option<&'static str>) -> Installed {
    Installed {
        apps: apps.to_vec(),
        default_browser: browser,
    }
}

#[test]
fn links_open_in_their_app_or_the_browser() {
    let mine = installed(&["Zoom", "Microsoft Teams", "Safari"], Some("Safari"));
    let app = |link: &str| app_for_link(link, &mine).map(|t| (t.app, t.host));
    assert_eq!(
        app("https://acme.zoom.us/j/123456789?pwd=x"),
        Some((Some("Zoom"), "acme.zoom.us".to_string())),
        "vanity domain"
    );
    assert_eq!(
        app("https://zoom.us/j/1"),
        Some((Some("Zoom"), "zoom.us".to_string()))
    );
    assert_eq!(
        app("https://www.zoomgov.com/j/1").map(|a| a.0),
        Some(Some("Zoom"))
    );
    assert_eq!(
        app("https://teams.microsoft.com/l/meetup-join/19%3ameeting_x%40thread.v2/0").map(|a| a.0),
        Some(Some("Microsoft Teams")),
        "Teams v2 link"
    );
    assert_eq!(
        app("https://teams.live.com/meet/9341").map(|a| a.0),
        Some(Some("Microsoft Teams"))
    );
    assert_eq!(
        app("https://meet.google.com/abc-defg-hij"),
        Some((Some("Safari"), "meet.google.com".to_string())),
        "Meet is the browser"
    );
    assert_eq!(
        app("https://acme.webex.com/meet/dana"),
        Some((Some("Safari"), "acme.webex.com".to_string())),
        "Webex not installed"
    );
    assert_eq!(
        app("https://app.slack.com/huddle/T1/C2").map(|a| a.0),
        Some(Some("Safari"))
    );
    assert_eq!(app("https://app.slack.com/client/T1"), None, "not a huddle");
    assert_eq!(app("https://example.com/notes"), None);
    assert_eq!(app("not a link"), None);
    // No default browser known: the host still finds the window
    let bare = installed(&[], None);
    assert_eq!(
        app_for_link("https://meet.google.com/x", &bare),
        Some(LinkTarget {
            app: None,
            host: "meet.google.com".into()
        })
    );
}

fn win(id: u32, app: &str, title: &str, w: u32, h: u32) -> CaptureSource {
    CaptureSource {
        target: CaptureTarget::Window { id },
        title: title.into(),
        app_name: Some(app.into()),
        width: w,
        height: h,
        is_primary: false,
        thumbnail: None,
    }
}

fn sources() -> Vec<CaptureSource> {
    vec![
        CaptureSource {
            target: CaptureTarget::Display { id: 1 },
            title: "Built-in Display".into(),
            app_name: None,
            width: 3000,
            height: 2000,
            is_primary: true,
            thumbnail: None,
        },
        win(10, "zoom.us", "Zoom Workplace", 900, 600),
        win(11, "zoom.us", "Zoom Meeting", 1400, 900),
        win(12, "zoom.us", "Zoom Meeting", 800, 500),
        win(
            20,
            "Microsoft Teams",
            "Design review | Meeting | Microsoft Teams",
            1200,
            800,
        ),
        win(30, "Safari", "Meet - abc-defg-hij", 1500, 900),
        win(31, "Safari", "Inbox", 1600, 1000),
        win(40, "Google Chrome", "acme.webex.com - Webex", 1000, 700),
    ]
}

#[test]
fn choosing_the_meeting_window() {
    let s = sources();
    let pick = |app: Option<&'static str>, host: &str| {
        choose_window(
            &s,
            Some(&LinkTarget {
                app,
                host: host.into(),
            }),
        )
    };
    assert_eq!(
        pick(Some("Zoom"), "acme.zoom.us"),
        Some(CaptureTarget::Window { id: 11 }),
        "the largest meeting window"
    );
    assert_eq!(
        pick(Some("Microsoft Teams"), "teams.microsoft.com"),
        Some(CaptureTarget::Window { id: 20 })
    );
    assert_eq!(
        pick(Some("Safari"), "meet.google.com"),
        Some(CaptureTarget::Window { id: 30 }),
        "a Meet tab, not the bigger inbox"
    );
    assert_eq!(
        pick(Some("Google Chrome"), "acme.webex.com"),
        Some(CaptureTarget::Window { id: 40 }),
        "the browser window naming the host"
    );
    assert_eq!(
        pick(Some("Webex"), "acme.webex.com"),
        None,
        "no Webex window"
    );
    assert_eq!(
        pick(None, "meet.google.com"),
        Some(CaptureTarget::Window { id: 30 })
    );
    // No link: any meeting window
    assert_eq!(
        choose_window(&s, None),
        Some(CaptureTarget::Window { id: 30 })
    );
    assert_eq!(choose_window(&s[..2], None), None, "no window: None");
    assert_eq!(choose_window(&[], None), None);
}

#[test]
fn the_window_tracker() {
    let t0 = DateTime::parse_from_rfc3339("2026-12-03T17:00:00Z")
        .unwrap()
        .with_timezone(&Utc);
    let at = |s: i64| t0 + Duration::seconds(s);
    let w = CaptureTarget::Window { id: 11 };
    let w2 = CaptureTarget::Window { id: 12 };
    let mut tr = WindowTracker::new(t0);
    assert_eq!(
        tr.tick(at(0), None),
        RecordingTargets::Nothing,
        "nothing captured until found"
    );
    assert_eq!(tr.tick(at(110), None), RecordingTargets::Nothing);
    assert_eq!(
        tr.tick(at(120), None),
        RecordingTargets::WholeScreen,
        "2 minutes without one"
    );
    assert_eq!(
        tr.tick(at(130), Some(w.clone())),
        RecordingTargets::These(vec![w.clone()]),
        "keeps looking"
    );
    assert_eq!(
        tr.tick(at(140), None),
        RecordingTargets::These(vec![w.clone()]),
        "gone a moment"
    );
    assert_eq!(
        tr.tick(at(150), Some(w2.clone())),
        RecordingTargets::These(vec![w2.clone()]),
        "replaced by the next match"
    );
    assert_eq!(
        tr.tick(at(160), None),
        RecordingTargets::These(vec![w2.clone()])
    );
    assert_eq!(
        tr.tick(at(190), None),
        RecordingTargets::WholeScreen,
        "30 s without any"
    );
    assert_eq!(tr.tick(at(200), None), RecordingTargets::WholeScreen);
}

#[test]
fn a_recording_override_never_touches_the_saved_targets() {
    use crate::capture_engine::tick_targets;
    let saved = vec![
        CaptureTarget::Display { id: 2 },
        CaptureTarget::Window { id: 9 },
    ];
    assert_eq!(tick_targets(None, &saved), Some(saved.clone()));
    assert_eq!(tick_targets(Some(&RecordingTargets::Nothing), &saved), None);
    assert_eq!(
        tick_targets(Some(&RecordingTargets::WholeScreen), &saved),
        Some(vec![CaptureTarget::Display { id: 2 }])
    );
    assert_eq!(
        tick_targets(Some(&RecordingTargets::WholeScreen), &[]),
        Some(vec![]),
        "the main display"
    );
    let w = vec![CaptureTarget::Window { id: 11 }];
    assert_eq!(
        tick_targets(Some(&RecordingTargets::These(w.clone())), &saved),
        Some(w)
    );
    let engine = crate::capture_engine::CaptureEngine::new();
    engine.set_capture_targets(saved.clone());
    engine.set_recording_override(Some(RecordingTargets::WholeScreen));
    assert_eq!(engine.capture_targets(), saved);
}

#[test]
fn settings_list_names_the_browser_for_meet() {
    let list = settings_list(&installed(
        &["Zoom", "Microsoft Teams", "Safari", "Google Chrome"],
        Some("Safari"),
    ));
    let names: Vec<(&str, bool)> = list.iter().map(|a| (a.name.as_str(), a.for_meet)).collect();
    assert_eq!(
        names,
        vec![
            ("Zoom", false),
            ("Microsoft Teams", false),
            ("Safari", true)
        ]
    );
}

/// Host names live only in the table (policy guard check 4): the Meet
/// window rule and the default-browser probe read them from there.
#[test]
fn meet_hosts_come_from_the_table() {
    assert_eq!(meet_hosts(), &["meet.google.com"]);
    assert_eq!(browser_probe_url(), "https://meet.google.com");
    assert!(meet_any("abc-defg-hij - meet.google.com"));
}
