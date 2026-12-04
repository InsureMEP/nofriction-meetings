//! A logger for tests: keeps the lines the Today and Always on modules log,
//! so a test can show none of them carries a title, an attendee, a notebook
//! name or transcript text (docs/AUTO_RECORDING.md §10.3, criterion 24).

use once_cell::sync::Lazy;
use parking_lot::Mutex;

/// Module paths whose lines are kept.
const WATCHED: &[&str] = &[
    "::autorecord",
    "::always_on",
    "::meeting_apps",
    "::recording_state",
    "::commands::today",
    "::day_notes",
    "::login_item",
    "::commands::always_on",
];

static LINES: Lazy<Mutex<Vec<String>>> = Lazy::new(|| Mutex::new(Vec::new()));

struct Capture;

impl log::Log for Capture {
    fn enabled(&self, _: &log::Metadata) -> bool {
        true
    }
    fn log(&self, record: &log::Record) {
        let target = record.target();
        if WATCHED.iter().any(|w| target.contains(w)) {
            LINES
                .lock()
                .push(format!("{} {} {}", record.level(), target, record.args()));
        }
    }
    fn flush(&self) {}
}

/// Install the capture logger (once per test process). False if another
/// logger was installed first.
pub fn install() -> bool {
    static INSTALLED: Lazy<bool> = Lazy::new(|| {
        let ok = log::set_boxed_logger(Box::new(Capture)).is_ok();
        if ok {
            log::set_max_level(log::LevelFilter::Trace);
        }
        ok
    });
    *INSTALLED
}

/// Every kept line so far.
pub fn lines() -> Vec<String> {
    LINES.lock().clone()
}
