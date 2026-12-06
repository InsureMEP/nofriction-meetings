//! What is recording now (docs/AUTO_RECORDING.md §6.4): nothing, Always on,
//! or a recording, with who started it. Set by `start_recording_core`,
//! cleared by `stop_recording_core`. Up next and Today treat Always on as
//! "nothing recording" for starting; the capture bar and the tray treat it
//! as recording.

use once_cell::sync::Lazy;
use parking_lot::Mutex;
use serde::Serialize;

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Active {
    None,
    AlwaysOn {
        conversation: Option<String>,
    },
    Recording {
        meeting_id: String,
        /// None = the owner; "today", "up_next"
        started_by: Option<String>,
        plan_item_id: Option<String>,
    },
}

impl Active {
    /// A recording (not Always on) is running: nothing else may start.
    pub fn is_recording(&self) -> bool {
        matches!(self, Active::Recording { .. })
    }
    /// Something is being recorded: a recording, or an Always on
    /// conversation that is open. Work nobody clicked for (automatic notes,
    /// automatic Your day, Keep Always on for) waits while this is true;
    /// Always on listening with no conversation open records nothing.
    pub fn records_now(&self) -> bool {
        match self {
            Active::None => false,
            Active::AlwaysOn { conversation } => conversation.is_some(),
            Active::Recording { .. } => true,
        }
    }

    /// For work waiting on [`Self::records_now`]: None when nothing is
    /// recorded, Some(true) for a recording (its wait counts toward a
    /// give-up), Some(false) for an open Always on conversation (waited for
    /// without giving up: in steady speech the next one opens at once).
    pub fn waits(&self) -> Option<bool> {
        self.records_now().then(|| self.is_recording())
    }
}

static ACTIVE: Lazy<Mutex<Active>> = Lazy::new(|| Mutex::new(Active::None));

/// What was last set (no engine check; see [`active_for`]).
pub fn active() -> Active {
    ACTIVE.lock().clone()
}

/// A recording started (`start_recording_core`).
pub fn set(active: Active) {
    *ACTIVE.lock() = active;
}

/// Back to nothing; returns what was active (`stop_recording_core`).
pub fn take() -> Active {
    std::mem::replace(&mut *ACTIVE.lock(), Active::None)
}

/// Always on listens (with its open conversation), unless a recording holds
/// the microphone (`always_on::live`).
pub fn set_always_on(conversation: Option<String>) {
    let mut a = ACTIVE.lock();
    if !a.is_recording() {
        *a = Active::AlwaysOn { conversation };
    }
}

/// Always on stopped listening (paused, yielded, turned off).
pub fn clear_always_on() {
    let mut a = ACTIVE.lock();
    if matches!(*a, Active::AlwaysOn { .. }) {
        *a = Active::None;
    }
}

/// What is set, checked against the capture engine: a recording whose
/// engine stopped is over, and a running engine nobody claimed (a start
/// path that predates this) counts as the owner's recording.
pub fn combine(set: Active, engine_running: bool, current_meeting: Option<String>) -> Active {
    match set {
        Active::Recording { .. } if !engine_running => Active::None,
        Active::None if engine_running => Active::Recording {
            meeting_id: current_meeting.unwrap_or_default(),
            started_by: None,
            plan_item_id: None,
        },
        other => other,
    }
}

/// What is recording in the app now.
pub fn active_for(state: &crate::AppState) -> Active {
    let running = state.capture_engine.read().is_recording();
    let current = state.state_builder.read().current_meeting_id();
    combine(active(), running, current)
}

/// Why a start failed (§6.5, §11). Display is the wire code.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StartError {
    /// A recording is already running (one at a time)
    Busy,
    NotReady,
    /// Microphone permission missing (backend starts check it)
    Mic,
    /// The Whisper model isn't downloaded (backend starts check it)
    Model,
    /// A bad plan (length, type)
    Invalid(String),
    /// The database, the capture engine or the transcriber failed
    Failed(String),
}

impl std::fmt::Display for StartError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            StartError::Busy => write!(f, "BUSY: A recording is already running"),
            StartError::NotReady => write!(f, "NOT_READY: noFriction is still starting"),
            StartError::Mic => write!(f, "MIC_DENIED: Microphone access is off"),
            StartError::Model => write!(f, "MODEL_MISSING: Download the speech model"),
            StartError::Invalid(why) => write!(f, "INVALID: {}", why),
            StartError::Failed(why) => write!(f, "START_FAILED: {}", why),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rec(id: &str) -> Active {
        Active::Recording {
            meeting_id: id.into(),
            started_by: Some("today".into()),
            plan_item_id: Some("p1".into()),
        }
    }

    #[test]
    fn combine_follows_the_engine() {
        assert_eq!(combine(rec("m1"), true, Some("m1".into())), rec("m1"));
        assert_eq!(
            combine(rec("m1"), false, None),
            Active::None,
            "a recording whose engine stopped is over"
        );
        assert_eq!(
            combine(Active::None, true, Some("m2".into())),
            Active::Recording {
                meeting_id: "m2".into(),
                started_by: None,
                plan_item_id: None
            }
        );
        assert_eq!(combine(Active::None, false, None), Active::None);
        let ao = Active::AlwaysOn { conversation: None };
        assert_eq!(combine(ao.clone(), true, None), ao);
        assert!(!ao.is_recording() && rec("m").is_recording() && !Active::None.is_recording());
    }
    #[test]
    fn background_work_waits_only_while_something_is_recorded() {
        assert!(rec("m").records_now(), "a recording");
        assert!(
            Active::AlwaysOn {
                conversation: Some("c1".into())
            }
            .records_now(),
            "an open Always on conversation"
        );
        assert!(
            !Active::AlwaysOn { conversation: None }.records_now(),
            "Always on listening, nobody speaking"
        );
        assert!(!Active::None.records_now());
        // What waiting work counts toward its give-up: only a recording
        assert_eq!(rec("m").waits(), Some(true));
        assert_eq!(
            Active::AlwaysOn {
                conversation: Some("c1".into())
            }
            .waits(),
            Some(false)
        );
        assert_eq!(Active::AlwaysOn { conversation: None }.waits(), None);
        assert_eq!(Active::None.waits(), None);
    }

    #[test]
    fn errors_are_wire_codes() {
        assert!(StartError::Busy.to_string().starts_with("BUSY: "));
        assert!(StartError::Mic.to_string().starts_with("MIC_DENIED: "));
        assert!(StartError::Model.to_string().starts_with("MODEL_MISSING: "));
        assert_eq!(StartError::Invalid("x".into()).to_string(), "INVALID: x");
    }
}
