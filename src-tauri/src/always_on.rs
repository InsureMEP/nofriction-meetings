//! Always on (docs/AUTO_RECORDING.md §5.5, §6.7): the microphone stays on,
//! everything said is transcribed, and each conversation becomes an
//! ordinary Personal recording in the **Always on** notebook.
//!
//! This file holds the pure part shared with the iPhone and the watch
//! (`ConversationClock`, `in_quiet_hours`; Swift twin
//! `ios/NoFriction/Today/ConversationClock.swift`, golden fixtures in
//! `ios/NoFrictionTests/TodayFixtures/`), the Mac runtime (`live`: the
//! microphone, the conversations, pauses, the hooks the recording paths
//! call) and Keep Always on for (`retention`).

use chrono::{DateTime, Duration, FixedOffset, NaiveTime, Utc};
use serde::{Deserialize, Serialize};

/// A conversation ends this long after the last line that passed the filter.
pub const SILENCE_END_SECS: i64 = 10 * 60;
/// …or after this long (§16.2).
pub const MAX_CONVERSATION_SECS: i64 = 3 * 60 * 60;
/// A finished conversation ends this long after its last speech.
pub const END_PAD_SECS: i64 = 5;
/// A tick this long after the previous one: the Mac slept.
pub const SLEEP_GAP_SECS: i64 = 30;

/// Whether Always on is listening (§18.1 state machine; a conversation is
/// open or not inside `Listening`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Mode {
    Listening,
    /// A recording took the microphone
    Yielded,
    /// Sleep, battery, quiet hours, disk
    Paused,
    Stopped,
}

/// The open conversation, if any.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum ClockState {
    Idle,
    Open {
        /// The recording's id once its row exists
        id: Option<String>,
        started: DateTime<FixedOffset>,
        last_speech: DateTime<FixedOffset>,
    },
}

/// What the clock says happened.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "event", rename_all = "snake_case")]
pub enum ClockEvent {
    /// A conversation starts at this line
    Opened { started: DateTime<FixedOffset> },
    /// Finish it (`finish_meeting(id, ended_at)`)
    Finished {
        id: Option<String>,
        started: DateTime<FixedOffset>,
        ended_at: DateTime<FixedOffset>,
    },
    /// The wall clock jumped: the Mac slept (restart the microphone)
    Slept,
}

/// Splits what is heard into conversations (pure; every input carries its
/// time). A conversation opens at the first kept line and ends 10 minutes
/// after the last, at local midnight, after 3 hours, or when Always on
/// yields, pauses or stops. Filtered lines never open one.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ConversationClock {
    pub mode: Mode,
    pub state: ClockState,
    pub last_tick: Option<DateTime<FixedOffset>>,
}

impl Default for ConversationClock {
    fn default() -> Self {
        Self::new()
    }
}

impl ConversationClock {
    pub fn new() -> Self {
        Self {
            mode: Mode::Listening,
            state: ClockState::Idle,
            last_tick: None,
        }
    }

    /// The open conversation's id, if its row exists.
    pub fn conversation(&self) -> Option<&str> {
        match &self.state {
            ClockState::Open { id, .. } => id.as_deref(),
            ClockState::Idle => None,
        }
    }

    /// The row for the open conversation was made.
    pub fn set_id(&mut self, new_id: &str) {
        if let ClockState::Open { id, .. } = &mut self.state {
            *id = Some(new_id.to_string());
        }
    }

    /// The open conversation `deleted` was deleted: drop it without
    /// finishing it, so the next kept line opens a new one. True when it was
    /// the open one.
    pub fn forget(&mut self, deleted: &str) -> bool {
        if self.conversation() == Some(deleted) {
            self.state = ClockState::Idle;
            return true;
        }
        false
    }

    fn ends_at(
        started: DateTime<FixedOffset>,
        last: DateTime<FixedOffset>,
        now: DateTime<FixedOffset>,
    ) -> bool {
        now - last >= Duration::seconds(SILENCE_END_SECS)
            || now.date_naive() != started.with_timezone(now.offset()).date_naive()
            || now - started >= Duration::seconds(MAX_CONVERSATION_SECS)
    }

    fn finish(&mut self) -> Option<ClockEvent> {
        match std::mem::replace(&mut self.state, ClockState::Idle) {
            ClockState::Idle => None,
            ClockState::Open {
                id,
                started,
                last_speech,
            } => Some(ClockEvent::Finished {
                id,
                started,
                ended_at: last_speech + Duration::seconds(END_PAD_SECS),
            }),
        }
    }

    /// A final segment at `at`; `kept` = it passed the transcript filter.
    pub fn segment(&mut self, at: DateTime<FixedOffset>, kept: bool) -> Vec<ClockEvent> {
        let mut out = Vec::new();
        if !kept || self.mode != Mode::Listening {
            return out;
        }
        if let ClockState::Open {
            started,
            last_speech,
            ..
        } = &self.state
        {
            if Self::ends_at(*started, *last_speech, at) {
                out.extend(self.finish());
            }
        }
        match &mut self.state {
            ClockState::Open { last_speech, .. } => {
                if at > *last_speech {
                    *last_speech = at;
                }
            }
            ClockState::Idle => {
                self.state = ClockState::Open {
                    id: None,
                    started: at,
                    last_speech: at,
                };
                out.push(ClockEvent::Opened { started: at });
            }
        }
        out
    }

    /// The 5-second tick. A jump of more than 30 s means the Mac slept: the
    /// conversation finishes at its last speech.
    pub fn tick(&mut self, now: DateTime<FixedOffset>) -> Vec<ClockEvent> {
        let mut out = Vec::new();
        let slept = self
            .last_tick
            .is_some_and(|t| now - t > Duration::seconds(SLEEP_GAP_SECS));
        self.last_tick = Some(now);
        if slept {
            out.extend(self.finish());
            out.push(ClockEvent::Slept);
            return out;
        }
        if let ClockState::Open {
            started,
            last_speech,
            ..
        } = &self.state
        {
            if Self::ends_at(*started, *last_speech, now) {
                out.extend(self.finish());
            }
        }
        out
    }

    /// A kept line ended at `at` (the last real speech): the open
    /// conversation lasts at least until then. Never opens or splits one.
    pub fn extend(&mut self, at: DateTime<FixedOffset>) {
        if self.mode != Mode::Listening {
            return;
        }
        if let ClockState::Open {
            started,
            last_speech,
            ..
        } = &mut self.state
        {
            if at > *last_speech && at >= *started && !Self::ends_at(*started, *last_speech, at) {
                *last_speech = at;
            }
        }
    }

    /// A recording takes the microphone.
    pub fn yield_now(&mut self) -> Vec<ClockEvent> {
        self.set_mode(Mode::Yielded)
    }

    pub fn pause(&mut self) -> Vec<ClockEvent> {
        self.set_mode(Mode::Paused)
    }

    pub fn stop(&mut self) -> Vec<ClockEvent> {
        self.set_mode(Mode::Stopped)
    }

    /// Listening again (after a recording, a pause, or turned back on).
    pub fn resume(&mut self) {
        self.mode = Mode::Listening;
    }

    fn set_mode(&mut self, mode: Mode) -> Vec<ClockEvent> {
        self.mode = mode;
        self.finish().into_iter().collect()
    }
}

/// Bad `quiet_hours` value (§12: `INVALID: quiet_hours`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InvalidQuietHours;

/// `"off"` → None; `"HH:MM-HH:MM"` (00:00 to 23:59, start ≠ end) → the span.
pub fn parse_quiet_hours(value: &str) -> Result<Option<(NaiveTime, NaiveTime)>, InvalidQuietHours> {
    let v = value.trim();
    if v == "off" {
        return Ok(None);
    }
    let (a, b) = v.split_once('-').ok_or(InvalidQuietHours)?;
    let parse = |s: &str| {
        let s = s.trim();
        let (h, m) = s.split_once(':').ok_or(InvalidQuietHours)?;
        if h.len() != 2 || m.len() != 2 {
            return Err(InvalidQuietHours);
        }
        let (h, m) = (
            h.parse::<u32>().map_err(|_| InvalidQuietHours)?,
            m.parse::<u32>().map_err(|_| InvalidQuietHours)?,
        );
        NaiveTime::from_hms_opt(h, m, 0).ok_or(InvalidQuietHours)
    };
    let (start, end) = (parse(a)?, parse(b)?);
    if start == end {
        return Err(InvalidQuietHours);
    }
    Ok(Some((start, end)))
}

/// Is `now_local` inside quiet hours? Spans can cross midnight
/// ("21:00-07:00"); the start minute is inside, the end minute isn't.
pub fn in_quiet_hours(
    value: &str,
    now_local: DateTime<FixedOffset>,
) -> Result<bool, InvalidQuietHours> {
    let Some((start, end)) = parse_quiet_hours(value)? else {
        return Ok(false);
    };
    let t = now_local.time();
    Ok(if start < end {
        t >= start && t < end
    } else {
        t >= start || t < end
    })
}

// ═══════════════════════════════════════════════════════════════════════════
// Settings, inputs and errors (§6.2, §11, §12)
// ═══════════════════════════════════════════════════════════════════════════

pub const ENABLED_SETTING: &str = "always_on_enabled";
pub const NOTICE_SETTING: &str = "always_on_notice_accepted";
/// "unused_90" | "forever" | "365" | "90" | "30" | "7" (Keep Always on for)
pub const KEEP_SETTING: &str = "always_on_keep";
/// "off" or "HH:MM-HH:MM"
pub const QUIET_HOURS_SETTING: &str = "quiet_hours";
pub const NOTICE_TEXT_SETTING: &str = "recording_notice_text";
pub const DEFAULT_NOTICE_TEXT: &str = "This meeting is recorded and transcribed with noFriction.";
pub const MAX_NOTICE_CHARS: usize = 280;
pub const KEEP_VALUES: [&str; 6] = ["unused_90", "forever", "365", "90", "30", "7"];
/// Keep Always on for, when it was never chosen: 90 days for conversations
/// never opened, marked, typed into or used in Your day (D10, amended 1b).
pub const DEFAULT_KEEP: &str = "unused_90";
/// Every conversation's notebook
pub const NOTEBOOK: &str = "Always on";
/// `meetings.started_by` of a conversation
pub const STARTED_BY: &str = "always_on";
/// No payload: the window reads `always_on_status` again.
pub const CHANGED_EVENT: &str = "always_on_changed";
/// The microphone's level while Always on listens (§6.7 level meter):
/// `{ level }`, 0 to 1, about 10 times a second. A number, never audio.
pub const LEVEL_EVENT: &str = "always_on_level";
/// Milliseconds between two level events
pub const LEVEL_EVERY_MS: u128 = 100;

/// The meter's level of some samples: their RMS on a 60 dB scale
/// (-60 dBFS or quieter is 0, full scale is 1).
pub fn meter_level(samples: &[f32]) -> f32 {
    if samples.is_empty() {
        return 0.0;
    }
    let mean = samples.iter().map(|s| s * s).sum::<f32>() / samples.len() as f32;
    let rms = mean.sqrt();
    if rms <= 0.0 || !rms.is_finite() {
        return 0.0;
    }
    ((20.0 * rms.log10() + 60.0) / 60.0).clamp(0.0, 1.0)
}
/// Lines kept in memory while a conversation's row can't be made (§11)
pub const MAX_HELD_SEGMENTS: usize = 200;
pub const MAX_HELD_SECS: i64 = 10 * 60;
/// A line the transcriber finishes this soon after the microphone stopped
/// still goes into the conversation it was said in.
pub const LATE_LINE_SECS: i64 = 60;
pub const BATTERY_PAUSE_BELOW: u8 = 20;
pub const BATTERY_RESUME_AT: u8 = 25;
pub const DISK_PAUSE_BELOW: u64 = 500_000_000;
pub const DISK_RESUME_ABOVE: u64 = 1_000_000_000;

/// Why an Always on command failed. Display is the wire code (§11).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AlwaysOnError {
    NoticeRequired,
    ModelMissing,
    MicDenied,
    /// The input that failed (`quiet_hours`, `keep`, `notice`)
    Invalid(&'static str),
    /// Pause or resume while Always on is off
    Off,
    NotReady,
    CopyFailed,
    Db(String),
}

impl AlwaysOnError {
    /// The code alone (`MODEL_MISSING`), for logs.
    pub fn code(&self) -> &'static str {
        match self {
            AlwaysOnError::NoticeRequired => "NOTICE_REQUIRED",
            AlwaysOnError::ModelMissing => "MODEL_MISSING",
            AlwaysOnError::MicDenied => "MIC_DENIED",
            AlwaysOnError::Invalid(_) => "INVALID",
            AlwaysOnError::Off => "OFF",
            AlwaysOnError::NotReady => "NOT_READY",
            AlwaysOnError::CopyFailed => "COPY_FAILED",
            AlwaysOnError::Db(_) => "DB_ERROR",
        }
    }
}

impl std::fmt::Display for AlwaysOnError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            AlwaysOnError::NoticeRequired => {
                write!(f, "NOTICE_REQUIRED: the notice must be accepted first")
            }
            AlwaysOnError::ModelMissing => write!(f, "MODEL_MISSING: Download the speech model"),
            AlwaysOnError::MicDenied => write!(f, "MIC_DENIED: Microphone access is off"),
            AlwaysOnError::Invalid(what) => write!(f, "INVALID: {}", what),
            AlwaysOnError::Off => write!(f, "OFF: Always on is off"),
            AlwaysOnError::NotReady => write!(f, "NOT_READY: noFriction is still starting"),
            AlwaysOnError::CopyFailed => write!(f, "COPY_FAILED: Couldn't copy"),
            AlwaysOnError::Db(why) => write!(f, "DB_ERROR: {}", why),
        }
    }
}

/// Turning Always on on needs its notice accepted, now or before, on this
/// Mac (§5.6). Turning it off never does.
pub fn enable_check(
    enabled: bool,
    notice_accepted: bool,
    accepted_before: bool,
) -> Result<(), AlwaysOnError> {
    if enabled && !notice_accepted && !accepted_before {
        return Err(AlwaysOnError::NoticeRequired);
    }
    Ok(())
}

/// `off` or `HH:MM-HH:MM` (00:00 to 23:59, start ≠ end), as stored.
pub fn check_quiet_hours(value: &str) -> Result<String, AlwaysOnError> {
    let v = value.trim();
    parse_quiet_hours(v).map_err(|_| AlwaysOnError::Invalid("quiet_hours"))?;
    Ok(v.to_string())
}

/// Keep Always on for: `unused_90` | `forever` | `365` | `90` | `30` | `7`.
pub fn check_keep(value: &str) -> Result<&'static str, AlwaysOnError> {
    let v = value.trim();
    KEEP_VALUES
        .iter()
        .copied()
        .find(|k| *k == v)
        .ok_or(AlwaysOnError::Invalid("keep"))
}

/// Days a conversation is kept; None = forever (also for a value this
/// build doesn't know, the side that deletes nothing).
pub fn keep_days(value: &str) -> Option<i64> {
    match check_keep(value) {
        Ok("forever") | Err(_) => None,
        Ok("unused_90") => Some(90),
        Ok(days) => days.parse().ok(),
    }
}

/// Whether `keep` keeps a conversation that was opened, marked, typed into
/// or used in Your day (only the default, `unused_90`).
pub fn keeps_used(value: &str) -> bool {
    check_keep(value) == Ok("unused_90")
}

/// The recording notice: trimmed, 1 to 280 characters, no control
/// characters (§12).
pub fn check_notice(text: &str) -> Result<String, AlwaysOnError> {
    let t = text.trim();
    let n = t.chars().count();
    if n == 0 || n > MAX_NOTICE_CHARS || t.chars().any(char::is_control) {
        return Err(AlwaysOnError::Invalid("notice"));
    }
    Ok(t.to_string())
}

/// "Always on — Dec 3, 9:14 AM" (a calendar event it overlaps names it).
pub fn conversation_title(started_local: DateTime<FixedOffset>) -> String {
    format!("Always on — {}", started_local.format("%b %-d, %-I:%M %p"))
}

// ═══════════════════════════════════════════════════════════════════════════
// Pauses (§5.5, §6.7)
// ═══════════════════════════════════════════════════════════════════════════

/// Why Always on isn't listening while it is on.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum PauseReason {
    /// The owner's Pause
    Owner,
    Battery,
    QuietHours,
    Disk,
    /// The microphone didn't start again (Try again)
    Mic,
    /// Lines couldn't be saved (§11)
    CouldntSave,
}

impl PauseReason {
    pub fn as_str(&self) -> &'static str {
        match self {
            PauseReason::Owner => "owner",
            PauseReason::Battery => "battery",
            PauseReason::QuietHours => "quiet_hours",
            PauseReason::Disk => "disk",
            PauseReason::Mic => "mic",
            PauseReason::CouldntSave => "couldnt_save",
        }
    }

    /// What the Always on card says.
    pub fn label(&self) -> &'static str {
        match self {
            PauseReason::Owner => "Paused",
            PauseReason::Battery => "Paused: battery low",
            PauseReason::QuietHours => "Paused: quiet hours",
            PauseReason::Disk => "Paused: the disk is almost full",
            PauseReason::Mic => "Microphone unavailable",
            PauseReason::CouldntSave => "Couldn't save",
        }
    }

    /// Ends only with the owner's Resume (Try again).
    pub fn sticky(&self) -> bool {
        matches!(
            self,
            PauseReason::Owner | PauseReason::Mic | PauseReason::CouldntSave
        )
    }
}

/// The pause Always on should be in now (pure). Sticky reasons stay;
/// quiet hours first; battery below 20% on battery (until 25% or power);
/// free space under 500 MB (until above 1 GB). A Mac without a battery, or
/// a disk that can't be measured, never pauses for it.
pub fn auto_pause(
    current: Option<PauseReason>,
    battery: Option<crate::power_manager::Battery>,
    quiet: bool,
    free_bytes: Option<u64>,
) -> Option<PauseReason> {
    if let Some(r) = current.filter(|r| r.sticky()) {
        return Some(r);
    }
    if quiet {
        return Some(PauseReason::QuietHours);
    }
    if let Some(b) = battery {
        let low = !b.on_power && b.percent < BATTERY_PAUSE_BELOW;
        let back = b.on_power || b.percent >= BATTERY_RESUME_AT;
        if low || (current == Some(PauseReason::Battery) && !back) {
            return Some(PauseReason::Battery);
        }
    }
    if let Some(free) = free_bytes {
        if free < DISK_PAUSE_BELOW
            || (current == Some(PauseReason::Disk) && free <= DISK_RESUME_ABOVE)
        {
            return Some(PauseReason::Disk);
        }
    }
    None
}

/// A kept line the Whisper writer couldn't store yet (its conversation's
/// row couldn't be made). Never logged.
#[derive(Debug, Clone, PartialEq)]
pub struct HeldSegment {
    pub text: String,
    pub start: DateTime<Utc>,
    pub word_timings: Option<String>,
    /// This Mac's microphone or the computer's audio (audio_source.rs)
    pub side: Option<&'static str>,
}

// ═══════════════════════════════════════════════════════════════════════════
// The runtime (§6.7)
// ═══════════════════════════════════════════════════════════════════════════

/// Always on on the Mac: the microphone only, live Whisper, one Personal
/// recording per conversation. Run by the Up next loop's 5-second tick
/// (after Today), the recording paths' hooks and the commands. It never
/// takes the sleep assertion (that is for recordings only).
pub mod live {
    use super::*;
    use crate::power_manager::Battery;
    use async_trait::async_trait;
    use once_cell::sync::Lazy;
    use parking_lot::Mutex;

    /// What the runtime needs from the app (a fake in tests).
    #[async_trait]
    pub trait Host: Send + Sync {
        fn now(&self) -> DateTime<Utc>;
        /// `t` in this Mac's time zone (conversations end at local midnight)
        fn local(&self, t: DateTime<Utc>) -> DateTime<FixedOffset>;
        async fn setting(&self, key: &str) -> Option<String>;
        fn mic_allowed(&self) -> bool;
        fn model_ready(&self) -> bool;
        /// A recording (not Always on) holds the microphone
        fn recording(&self) -> bool;
        /// Microphone only, Whisper with `MeetingResolver::AlwaysOn`
        fn start_capture(&self) -> Result<(), String>;
        fn stop_capture(&self);
        /// A moment for the audio device between a stop and a start
        async fn settle(&self);
        /// The conversation's row (called from the Whisper writer's thread)
        fn create_conversation(&self, started: DateTime<Utc>) -> Result<String, String>;
        /// Lines held while the row couldn't be made; how many were saved
        fn write_held(&self, meeting_id: &str, held: &[HeldSegment]) -> usize;
        /// `commands::finish_meeting`
        async fn finish(&self, meeting_id: &str, ended_at: DateTime<Utc>);
        /// `meeting_end::last_real_speech`
        fn last_speech(&self) -> Option<DateTime<Utc>>;
        fn battery(&self) -> Option<Battery>;
        fn free_bytes(&self) -> Option<u64>;
        /// `recording_state`: listening (with the open conversation) or not
        fn set_active(&self, listening: bool, conversation: Option<String>);
        fn notify(&self, title: &str, body: &str);
        fn changed(&self);
    }

    /// What the Always on card shows.
    #[derive(Debug, Clone, PartialEq, Serialize)]
    pub struct Status {
        /// "off" | "starting" | "listening" | "yielded" | "paused"
        pub state: &'static str,
        pub reason: Option<&'static str>,
        pub label: Option<&'static str>,
        /// The open conversation's recording, once it has a row
        pub conversation: Option<String>,
        pub conversation_started: Option<String>,
        /// Lines waiting for their row (§11)
        pub waiting_lines: usize,
        /// When the owner's Pause ends by itself (RFC 3339)
        pub paused_until: Option<String>,
    }

    struct Runtime {
        on: bool,
        clock: ConversationClock,
        paused: Option<PauseReason>,
        /// When the owner's Pause ends (Pause for 1 hour)
        paused_until: Option<DateTime<Utc>>,
        /// A recording has the microphone; listen again when it stops
        yielded: bool,
        capturing: bool,
        /// Lines of the open conversation whose row couldn't be made
        held: Vec<HeldSegment>,
        /// Held lines of conversations that finished before a row was made
        orphans: Vec<(DateTime<FixedOffset>, Vec<HeldSegment>)>,
        row_failed: bool,
        save_failed: bool,
        /// Conversations the writer's thread saw end, finished at the next tick
        pending: Vec<ClockEvent>,
        /// The conversation finished last and when (late lines go there)
        last_finished: Option<(String, DateTime<Utc>)>,
        /// When the open conversation was deleted: lines said before it
        /// (Whisper hands them over a few seconds late) are dropped
        forgot_at: Option<DateTime<Utc>>,
        launched: bool,
    }

    impl Runtime {
        fn off() -> Self {
            let mut clock = ConversationClock::new();
            clock.mode = Mode::Stopped;
            Self {
                on: false,
                clock,
                paused: None,
                paused_until: None,
                yielded: false,
                capturing: false,
                held: Vec::new(),
                orphans: Vec::new(),
                row_failed: false,
                save_failed: false,
                pending: Vec::new(),
                last_finished: None,
                forgot_at: None,
                launched: false,
            }
        }
    }

    pub struct Live {
        st: Mutex<Runtime>,
        /// One operation at a time (tick, commands, hooks); the state lock
        /// is never held across a capture start or stop
        op: tokio::sync::Mutex<()>,
    }

    impl Default for Live {
        fn default() -> Self {
            Self::new()
        }
    }

    impl Live {
        pub fn new() -> Self {
            Self {
                st: Mutex::new(Runtime::off()),
                op: tokio::sync::Mutex::new(()),
            }
        }

        pub fn is_on(&self) -> bool {
            self.st.lock().on
        }

        pub fn status(&self) -> Status {
            let st = self.st.lock();
            let state = if !st.on {
                "off"
            } else if st.paused.is_some() {
                "paused"
            } else if st.yielded {
                "yielded"
            } else if st.capturing {
                "listening"
            } else {
                "starting"
            };
            let (conversation, conversation_started) = match &st.clock.state {
                ClockState::Open { id, started, .. } if st.on => {
                    (id.clone(), Some(started.to_rfc3339()))
                }
                _ => (None, None),
            };
            Status {
                state,
                reason: st.paused.filter(|_| st.on).map(|r| r.as_str()),
                label: st.paused.filter(|_| st.on).map(|r| r.label()),
                conversation,
                conversation_started,
                waiting_lines: st.held.len()
                    + st.orphans.iter().map(|(_, h)| h.len()).sum::<usize>(),
                paused_until: st
                    .paused_until
                    .filter(|_| st.on && st.paused == Some(PauseReason::Owner))
                    .map(|t| t.to_rfc3339()),
            }
        }

        /// Turn Always on on (the setting and the notice are the caller's).
        pub async fn start(&self, host: &dyn Host) -> Result<(), AlwaysOnError> {
            let _op = self.op.lock().await;
            self.start_locked(host).await
        }

        async fn start_locked(&self, host: &dyn Host) -> Result<(), AlwaysOnError> {
            if !host.model_ready() {
                return Err(AlwaysOnError::ModelMissing);
            }
            if !host.mic_allowed() {
                return Err(AlwaysOnError::MicDenied);
            }
            {
                let mut st = self.st.lock();
                if st.on {
                    return Ok(());
                }
                let launched = st.launched;
                *st = Runtime::off();
                st.launched = launched;
                st.on = true;
                // Not listening until the microphone is on
                st.clock.mode = Mode::Paused;
            }
            log::info!("Always on: started");
            match self.wanted_pause(host, None).await {
                Some(r) => self.set_paused(host, r).await,
                None => self.try_capture(host).await,
            }
            host.changed();
            Ok(())
        }

        async fn wanted_pause(
            &self,
            host: &dyn Host,
            current: Option<PauseReason>,
        ) -> Option<PauseReason> {
            let value = host
                .setting(QUIET_HOURS_SETTING)
                .await
                .unwrap_or_else(|| "off".into());
            let quiet = in_quiet_hours(&value, host.local(host.now())).unwrap_or(false);
            auto_pause(current, host.battery(), quiet, host.free_bytes())
        }

        /// The microphone on, unless paused or a recording holds it.
        async fn try_capture(&self, host: &dyn Host) {
            {
                let mut st = self.st.lock();
                if !st.on || st.paused.is_some() || st.capturing {
                    return;
                }
                if host.recording() {
                    st.yielded = true;
                    return;
                }
                st.yielded = false;
            }
            // Claimed first, so a start racing this sees Always on, not an
            // unclaimed running engine
            host.set_active(true, None);
            match host.start_capture() {
                Ok(()) => {
                    let mut st = self.st.lock();
                    st.capturing = true;
                    st.clock.resume();
                    log::info!("Always on: listening");
                }
                Err(e) => {
                    host.set_active(false, None);
                    log::warn!("Always on: the microphone didn't start ({})", e);
                    self.st.lock().paused = Some(PauseReason::Mic);
                }
            }
            host.changed();
        }

        /// The microphone off; the open conversation finishes.
        async fn release(&self, host: &dyn Host, mode: Mode) {
            let (events, was) = {
                let mut st = self.st.lock();
                let events = match mode {
                    Mode::Yielded => st.clock.yield_now(),
                    Mode::Stopped => st.clock.stop(),
                    _ => st.clock.pause(),
                };
                (events, std::mem::replace(&mut st.capturing, false))
            };
            if was {
                host.stop_capture();
                host.set_active(false, None);
            }
            self.finish_all(host, events).await;
        }

        async fn set_paused(&self, host: &dyn Host, reason: PauseReason) {
            {
                let mut st = self.st.lock();
                st.paused = Some(reason);
                if reason != PauseReason::Owner {
                    st.paused_until = None;
                }
            }
            self.release(host, Mode::Paused).await;
            log::info!("Always on: paused ({})", reason.as_str());
            host.changed();
        }

        /// Finish what the clock says ended, through `finish_meeting`.
        async fn finish_all(&self, host: &dyn Host, events: Vec<ClockEvent>) {
            for e in events {
                let ClockEvent::Finished {
                    id,
                    started,
                    ended_at,
                } = e
                else {
                    continue;
                };
                let Some(id) = id.or_else(|| self.rescue(host, started)) else {
                    continue;
                };
                let ended = ended_at.with_timezone(&Utc);
                self.st.lock().last_finished = Some((id.clone(), host.now()));
                log::info!(
                    "Always on: conversation {} finished ({} s)",
                    id,
                    (ended - started.with_timezone(&Utc)).num_seconds()
                );
                host.finish(&id, ended).await;
            }
            if self.st.lock().capturing {
                host.set_active(true, None);
            }
        }

        /// A conversation ended before its row could be made: one more try
        /// with its held lines.
        fn rescue(&self, host: &dyn Host, started: DateTime<FixedOffset>) -> Option<String> {
            let held = {
                let mut st = self.st.lock();
                if let Some(i) = st.orphans.iter().position(|(s, _)| *s == started) {
                    st.orphans.remove(i).1
                } else if matches!(st.clock.state, ClockState::Idle) {
                    std::mem::take(&mut st.held)
                } else {
                    Vec::new()
                }
            };
            if held.is_empty() {
                return None;
            }
            match host.create_conversation(started.with_timezone(&Utc)) {
                Ok(id) => {
                    let n = host.write_held(&id, &held);
                    log::info!("Always on: saved {} waiting lines in {}", n, id);
                    Some(id)
                }
                Err(e) => {
                    log::error!("Always on: {} lines couldn't be saved ({})", held.len(), e);
                    None
                }
            }
        }

        /// The conversation a kept line starting at `at` belongs to; its row
        /// is made here, at the first kept line (the Whisper writer's
        /// `MeetingResolver::AlwaysOn`). None: not stored.
        pub fn conversation_for(&self, host: &dyn Host, at: DateTime<Utc>) -> Option<String> {
            let mut st = self.st.lock();
            if !st.on {
                return None;
            }
            if st.clock.mode != Mode::Listening {
                // A line the transcriber finished after the microphone stopped
                let now = host.now();
                return st
                    .last_finished
                    .as_ref()
                    .filter(|(_, when)| {
                        at <= *when && now - *when < Duration::seconds(LATE_LINE_SECS)
                    })
                    .map(|(id, _)| id.clone());
            }
            // Said before the open conversation was deleted: it goes with it
            if st.forgot_at.is_some_and(|t| at < t) {
                return None;
            }
            let events = st.clock.segment(host.local(at), true);
            for e in &events {
                if let ClockEvent::Finished {
                    id: None, started, ..
                } = e
                {
                    if !st.held.is_empty() {
                        let held = std::mem::take(&mut st.held);
                        st.orphans.push((*started, held));
                    }
                }
            }
            st.pending.extend(
                events
                    .into_iter()
                    .filter(|e| matches!(e, ClockEvent::Finished { .. })),
            );
            if let Some(id) = st.clock.conversation() {
                return Some(id.to_string());
            }
            let ClockState::Open { started, .. } = st.clock.state.clone() else {
                return None;
            };
            match host.create_conversation(started.with_timezone(&Utc)) {
                Ok(id) => {
                    st.clock.set_id(&id);
                    st.row_failed = false;
                    let held = std::mem::take(&mut st.held);
                    drop(st);
                    if !held.is_empty() {
                        let n = host.write_held(&id, &held);
                        log::info!("Always on: saved {} waiting lines in {}", n, id);
                    }
                    log::info!("Always on: conversation {} started", id);
                    host.set_active(true, Some(id.clone()));
                    host.changed();
                    Some(id)
                }
                Err(e) => {
                    if !st.row_failed {
                        log::error!("Always on: couldn't save a conversation ({})", e);
                    }
                    st.row_failed = true;
                    None
                }
            }
        }

        /// Keep a line its row couldn't be made for (at most 200 lines or
        /// 10 minutes; past that, Always on pauses "Couldn't save").
        pub fn hold(&self, seg: HeldSegment) {
            let mut st = self.st.lock();
            if !st.on || !st.row_failed || st.clock.mode != Mode::Listening {
                return;
            }
            let too_long = st
                .held
                .first()
                .is_some_and(|f| seg.start - f.start > Duration::seconds(MAX_HELD_SECS));
            if st.held.len() >= MAX_HELD_SEGMENTS || too_long {
                if !st.save_failed {
                    log::error!(
                        "Always on: {} lines are waiting to be saved; pausing",
                        st.held.len()
                    );
                }
                st.save_failed = true;
                return;
            }
            st.held.push(seg);
        }

        /// Recording `meeting_id` was deleted. When it is the open
        /// conversation, it is dropped without `finish_meeting`, lines said
        /// before the Delete are dropped, and the next kept line opens a new
        /// one; late lines and pending finishes for it are forgotten too.
        pub fn forget(&self, host: &dyn Host, meeting_id: &str) {
            let (was_open, capturing) = {
                let mut st = self.st.lock();
                let was_open = st.clock.forget(meeting_id);
                if was_open {
                    st.forgot_at = Some(host.now());
                }
                st.pending.retain(
                    |e| !matches!(e, ClockEvent::Finished { id: Some(id), .. } if id == meeting_id),
                );
                if st
                    .last_finished
                    .as_ref()
                    .is_some_and(|(id, _)| id == meeting_id)
                {
                    st.last_finished = None;
                }
                (was_open, st.capturing)
            };
            if was_open {
                log::info!("Always on: conversation {} was deleted", meeting_id);
                if capturing {
                    host.set_active(true, None);
                }
                host.changed();
            }
        }

        /// A recording is starting: finish the conversation, give the
        /// microphone up (§6.5).
        pub async fn yield_now(&self, host: &dyn Host) {
            let _op = self.op.lock().await;
            {
                let mut st = self.st.lock();
                if !st.on {
                    return;
                }
                st.yielded = true;
            }
            self.release(host, Mode::Yielded).await;
            log::info!("Always on: gave the microphone to a recording");
            host.changed();
        }

        /// The recording stopped: listen again if Always on gave way to it.
        pub async fn resume_after_recording(&self, host: &dyn Host) {
            let _op = self.op.lock().await;
            {
                let mut st = self.st.lock();
                if !st.on || !st.yielded {
                    return;
                }
                st.yielded = false;
            }
            self.try_capture(host).await;
        }

        /// The owner's Pause for 1 hour: it ends by itself at the next tick
        /// after the hour, unless quiet hours, the battery or the disk say so.
        pub async fn pause(&self, host: &dyn Host) -> Result<(), AlwaysOnError> {
            let _op = self.op.lock().await;
            if !self.is_on() {
                return Err(AlwaysOnError::Off);
            }
            self.st.lock().paused_until = Some(host.now() + Duration::hours(1));
            self.set_paused(host, PauseReason::Owner).await;
            Ok(())
        }

        /// The owner's Resume (Try again): clears every reason, then pauses
        /// again at once if quiet hours, the battery or the disk say so.
        pub async fn resume(&self, host: &dyn Host) -> Result<(), AlwaysOnError> {
            let _op = self.op.lock().await;
            if !self.is_on() {
                return Err(AlwaysOnError::Off);
            }
            let want = self.wanted_pause(host, None).await;
            {
                let mut st = self.st.lock();
                st.paused = None;
                st.paused_until = None;
                st.save_failed = false;
            }
            match want {
                Some(r) => self.set_paused(host, r).await,
                None => {
                    log::info!("Always on: resumed");
                    self.try_capture(host).await;
                }
            }
            Ok(())
        }

        /// Turn Always on off (finishes the conversation).
        pub async fn stop(&self, host: &dyn Host) {
            let _op = self.op.lock().await;
            if !self.is_on() {
                return;
            }
            self.release(host, Mode::Stopped).await;
            {
                let mut st = self.st.lock();
                let launched = st.launched;
                *st = Runtime::off();
                st.launched = launched;
            }
            log::info!("Always on: stopped");
            host.changed();
        }

        /// Stop pressed while a conversation is open: that conversation is
        /// finished; Always on keeps listening (Turn off is the card's).
        pub async fn end_conversation(&self, host: &dyn Host) {
            let _op = self.op.lock().await;
            let events = {
                let mut st = self.st.lock();
                if !st.on {
                    return;
                }
                let mode = st.clock.mode;
                let events = st.clock.pause();
                st.clock.mode = mode;
                events
            };
            self.finish_all(host, events).await;
            host.changed();
        }

        /// The 5-second tick (Up next's loop, after Today): resume at launch,
        /// finish conversations, notice sleep, pause and resume by itself.
        pub async fn tick(&self, host: &dyn Host) {
            let _op = self.op.lock().await;
            let launch = {
                let mut st = self.st.lock();
                !std::mem::replace(&mut st.launched, true)
            };
            if launch
                && !self.is_on()
                && host.setting(ENABLED_SETTING).await.as_deref() == Some("true")
            {
                match self.start_locked(host).await {
                    Ok(()) => host.notify(
                        "Always on is listening",
                        "noFriction writes down what it hears. Click to open it.",
                    ),
                    Err(e) => {
                        log::warn!("Always on: couldn't turn back on at launch ({})", e.code())
                    }
                }
            }
            if !self.is_on() {
                return;
            }
            let now = host.now();
            let (events, slept) = {
                let mut st = self.st.lock();
                if st.capturing {
                    if let Some(t) = host.last_speech() {
                        st.clock.extend(host.local(t));
                    }
                }
                let mut events = std::mem::take(&mut st.pending);
                let ticked = st.clock.tick(host.local(now));
                let slept = st.capturing && ticked.contains(&ClockEvent::Slept);
                events.extend(ticked);
                (events, slept)
            };
            self.finish_all(host, events).await;
            if slept {
                self.restart_mic(host).await;
            }
            let (current, save_failed, yielded, pause_over) = {
                let mut st = self.st.lock();
                // The owner's hour is over: the usual checks decide
                let pause_over = st.paused == Some(PauseReason::Owner)
                    && st.paused_until.is_some_and(|t| now >= t);
                if pause_over {
                    st.paused_until = None;
                }
                (
                    st.paused,
                    std::mem::take(&mut st.save_failed),
                    st.yielded,
                    pause_over,
                )
            };
            let want = if save_failed {
                Some(PauseReason::CouldntSave)
            } else {
                self.wanted_pause(host, current.filter(|_| !pause_over))
                    .await
            };
            if want != current {
                match want {
                    Some(r) => self.set_paused(host, r).await,
                    None => {
                        self.st.lock().paused = None;
                        log::info!("Always on: resumed by itself");
                        self.try_capture(host).await;
                    }
                }
            } else if yielded && current.is_none() && !host.recording() {
                // The recording ended without its hook (the engine stopped)
                self.st.lock().yielded = false;
                self.try_capture(host).await;
            }
        }

        /// The Mac woke: the audio stream doesn't survive sleep. Restart
        /// once more if the first try fails, then pause.
        async fn restart_mic(&self, host: &dyn Host) {
            log::info!("Always on: the Mac woke; restarting the microphone");
            host.stop_capture();
            host.settle().await;
            let mut ok = host.start_capture().is_ok();
            if !ok {
                host.settle().await;
                ok = host.start_capture().is_ok();
            }
            if !ok {
                {
                    let mut st = self.st.lock();
                    st.capturing = false;
                    st.paused = Some(PauseReason::Mic);
                    st.clock.pause();
                }
                host.set_active(false, None);
                log::warn!("Always on: the microphone didn't come back after sleep");
                host.changed();
            }
        }
    }

    /// The app's Always on.
    pub static LIVE: Lazy<Live> = Lazy::new(Live::new);

    fn app_host() -> Option<AppHost> {
        crate::notifications::app().map(|app| AppHost { app })
    }

    /// A recording is starting while Always on listens: finish the
    /// conversation and give the microphone up.
    pub async fn yield_now(app: &tauri::AppHandle) {
        LIVE.yield_now(&AppHost { app: app.clone() }).await
    }

    /// A recording stopped: listen again if Always on yielded to it.
    pub async fn resume_after_recording() {
        if let Some(host) = app_host() {
            LIVE.resume_after_recording(&host).await
        }
    }

    /// Stop pressed while a conversation is open.
    pub async fn end_conversation() {
        if let Some(host) = app_host() {
            LIVE.end_conversation(&host).await
        }
    }

    /// The conversation a kept segment starting at `segment_start` belongs
    /// to (the Whisper writer's `MeetingResolver::AlwaysOn`). None: don't
    /// store it (then [`hold`] it).
    pub fn conversation_for(segment_start: DateTime<Utc>) -> Option<String> {
        LIVE.conversation_for(&app_host()?, segment_start)
    }

    /// Recording `meeting_id` was deleted (the Recordings list's Delete, Keep
    /// Always on for, a Delete from the other device).
    pub fn forget(meeting_id: &str) {
        if let Some(host) = app_host() {
            LIVE.forget(&host, meeting_id)
        }
    }

    /// A kept line whose conversation's row couldn't be made.
    pub fn hold(seg: HeldSegment) {
        LIVE.hold(seg)
    }

    /// The Up next loop's tick.
    pub async fn tick_app(app: &tauri::AppHandle) {
        use tauri::Manager;
        if app.try_state::<crate::AppState>().is_none() {
            return;
        }
        LIVE.tick(&AppHost { app: app.clone() }).await
    }

    /// Run a database call from a thread that may or may not be inside the
    /// async runtime (the Whisper writer's thread is not; the tick is).
    fn run_sync<F: std::future::Future>(f: F) -> F::Output {
        match tokio::runtime::Handle::try_current() {
            Ok(h) => tokio::task::block_in_place(|| h.block_on(f)),
            Err(_) => tauri::async_runtime::block_on(f),
        }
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

        /// The calendar event on at `at`, read only with calendar access
        /// already granted (nothing is prompted).
        fn event_at(
            &self,
            at: DateTime<Utc>,
        ) -> Option<crate::calendar_client::CalendarEventNative> {
            use crate::calendar_client::{CalendarAccessStatus, CalendarClient};
            if CalendarClient::check_access() != CalendarAccessStatus::Authorized {
                return None;
            }
            let client = self.state()?.calendar_client.clone();
            let events = client.read().fetch_events().ok()?;
            events
                .into_iter()
                .find(|e| !e.is_all_day && e.start_time <= at && at < e.end_time)
        }
    }

    #[async_trait]
    impl Host for AppHost {
        fn now(&self) -> DateTime<Utc> {
            Utc::now()
        }
        fn local(&self, t: DateTime<Utc>) -> DateTime<FixedOffset> {
            t.with_timezone(&chrono::Local).fixed_offset()
        }
        async fn setting(&self, key: &str) -> Option<String> {
            self.state()?.settings.get(key).await.ok().flatten()
        }
        fn mic_allowed(&self) -> bool {
            #[cfg(target_os = "macos")]
            {
                crate::commands::check_microphone_permission()
            }
            #[cfg(not(target_os = "macos"))]
            {
                true
            }
        }
        fn model_ready(&self) -> bool {
            crate::transcription::local_whisper::resolve_model_path().is_ok()
        }
        fn recording(&self) -> bool {
            crate::commands::start_in_progress()
                || self
                    .state()
                    .map(|s| crate::recording_state::active_for(&s).is_recording())
                    .unwrap_or(false)
        }
        fn start_capture(&self) -> Result<(), String> {
            use crate::capture_engine::AudioBuffer;
            use std::sync::Arc;
            let state = self.state().ok_or("App not ready")?;
            let tm = state.transcription_manager.clone();
            tm.set_context(
                self.app.clone(),
                state.database.clone(),
                crate::transcription::MeetingResolver::AlwaysOn,
                state.live_intel_agent.clone(),
            );
            tm.start();
            let to_whisper = tm.clone();
            let mixer = Arc::new(crate::audio_mixer::AudioMixer::new());
            let app = self.app.clone();
            let last_level = parking_lot::Mutex::new(std::time::Instant::now());
            let audio: Arc<dyn Fn(AudioBuffer) + Send + Sync> = Arc::new(move |buffer| {
                if buffer.samples.is_empty() {
                    return;
                }
                // The card's level meter (microphone only, so every buffer is the mic)
                {
                    let mut last = last_level.lock();
                    if last.elapsed().as_millis() >= LEVEL_EVERY_MS {
                        *last = std::time::Instant::now();
                        use tauri::Emitter;
                        let _ = app.emit(
                            LEVEL_EVENT,
                            serde_json::json!({ "level": meter_level(&buffer.samples) }),
                        );
                    }
                }
                mixer.push_with(
                    buffer.source,
                    &buffer.samples,
                    buffer.sample_rate,
                    buffer.channels,
                    |mixed| {
                        to_whisper.process_audio(mixed, crate::audio_mixer::MIX_SAMPLE_RATE, 1);
                    },
                );
            });
            let engine = state.capture_engine.read();
            engine.set_audio_callback(audio);
            // The microphone only: no screens, no computer audio
            engine.set_sources(true, false, false);
            engine.set_recording_override(None);
            if let Err(e) = engine.start(self.app.clone()) {
                tm.stop();
                return Err(e);
            }
            Ok(())
        }
        fn stop_capture(&self) {
            if let Some(state) = self.state() {
                if let Err(e) = state.capture_engine.read().stop() {
                    log::warn!("Always on: the capture didn't stop cleanly ({})", e);
                }
                state.transcription_manager.stop();
            }
        }
        async fn settle(&self) {
            tokio::time::sleep(std::time::Duration::from_secs(1)).await;
        }
        fn create_conversation(&self, started: DateTime<Utc>) -> Result<String, String> {
            let state = self.state().ok_or("App not ready")?;
            let db = state.database.clone();
            let id = uuid::Uuid::new_v4().to_string();
            let title = conversation_title(self.local(started));
            let event = self.event_at(started);
            run_sync(async {
                db.create_meeting(&id, &title)
                    .await
                    .map_err(|e| e.to_string())?;
                let origin =
                    sqlx::query("UPDATE meetings SET started_at = ?, started_by = ? WHERE id = ?")
                        .bind(started.to_rfc3339())
                        .bind(STARTED_BY)
                        .bind(&id)
                        .execute(db.pool())
                        .await;
                if let Err(e) = origin {
                    let _ = db.delete_meeting(&id).await;
                    return Err(e.to_string());
                }
                if let Err(e) = db
                    .set_meeting_kind(&id, crate::recording_kind::RecordingKind::Personal)
                    .await
                {
                    log::warn!("Always on: couldn't set the type of {} ({})", id, e);
                }
                let notebook = crate::notebooks::normalize(NOTEBOOK);
                if let Err(e) = db.set_meeting_notebook(&id, notebook.as_deref()).await {
                    log::warn!("Always on: couldn't set the notebook of {} ({})", id, e);
                }
                if let Some(ev) = event {
                    let _ = db.update_meeting_title(&id, &ev.title).await;
                    let _ = db.set_meeting_calendar_event(&id, &ev.event_id).await;
                    if let Err(e) = crate::people::link_meeting_to_event(db.pool(), &id, &ev).await
                    {
                        log::warn!(
                            "Always on: couldn't link the calendar event to {} ({})",
                            id,
                            e
                        );
                    }
                }
                Ok(id)
            })
        }
        fn write_held(&self, meeting_id: &str, held: &[HeldSegment]) -> usize {
            let Some(state) = self.state() else { return 0 };
            let db = state.database.clone();
            run_sync(async {
                let mut n = 0;
                for s in held {
                    match db
                        .add_transcript_full(
                            meeting_id,
                            &s.text,
                            None,
                            true,
                            0.9,
                            s.start,
                            s.word_timings.as_deref(),
                        )
                        .await
                    {
                        Ok(tid) => {
                            n += 1;
                            if let Some(side) = s.side {
                                let _ = db.set_transcript_source(tid, side).await;
                            }
                        }
                        Err(e) => log::warn!("Always on: a waiting line wasn't saved ({})", e),
                    }
                }
                n
            })
        }
        async fn finish(&self, meeting_id: &str, ended_at: DateTime<Utc>) {
            if let Some(state) = self.state() {
                crate::commands::finish_meeting(&state, meeting_id, ended_at, None).await;
            }
        }
        fn last_speech(&self) -> Option<DateTime<Utc>> {
            crate::meeting_end::last_real_speech()
        }
        fn battery(&self) -> Option<Battery> {
            crate::power_manager::battery()
        }
        fn free_bytes(&self) -> Option<u64> {
            crate::space::free_bytes(&crate::paths::app_data_dir())
        }
        fn set_active(&self, listening: bool, conversation: Option<String>) {
            if listening {
                crate::recording_state::set_always_on(conversation);
            } else {
                crate::recording_state::clear_always_on();
            }
        }
        fn notify(&self, title: &str, body: &str) {
            crate::notifications::post(&self.app, title, body);
        }
        fn changed(&self) {
            use tauri::Emitter;
            let _ = self.app.emit(CHANGED_EVENT, ());
        }
    }
}

// ═══════════════════════════════════════════════════════════════════════════
// Keep Always on for (§5.5 retention, D10)
// ═══════════════════════════════════════════════════════════════════════════

/// Deletes Always on recordings older than Keep Always on for, through the
/// Recordings list's Delete (`commands::delete_recording`: the row with its
/// transcript and AI outputs, the files, and the sync tombstone). Runs when
/// the setting is chosen, 90 seconds after launch and once a day; never
/// while a recording runs. While only Always on listens it runs, and leaves
/// the open conversation alone.
pub mod retention {
    use super::*;
    use once_cell::sync::Lazy;
    use parking_lot::Mutex;
    use sqlx::{Pool, Sqlite};

    #[derive(Debug, Default, Clone, PartialEq, Serialize)]
    pub struct Sweep {
        pub deleted: usize,
        /// Retried at the next sweep (Storage: "1 recording couldn't be removed")
        pub failed: usize,
        /// Something was recording: nothing was done
        pub skipped: bool,
    }

    /// The last sweep, for the status.
    pub static LAST: Lazy<Mutex<Sweep>> = Lazy::new(|| Mutex::new(Sweep::default()));

    /// Always on recordings that started before `cutoff`, oldest first;
    /// `skip_used`: not those opened, marked, typed into or used in Your day.
    pub async fn older_than(
        pool: &Pool<Sqlite>,
        cutoff: DateTime<Utc>,
        skip_used: bool,
    ) -> Result<Vec<String>, sqlx::Error> {
        let sql = if skip_used {
            "SELECT id, started_at FROM meetings WHERE started_by = ? \
             AND opened_at IS NULL \
             AND NOT EXISTS (SELECT 1 FROM meeting_markers k WHERE k.meeting_id = meetings.id) \
             AND NOT EXISTS (SELECT 1 FROM day_note_sources s WHERE s.meeting_id = meetings.id)"
        } else {
            "SELECT id, started_at FROM meetings WHERE started_by = ?"
        };
        let rows: Vec<(String, String)> = sqlx::query_as(sql)
            .bind(STARTED_BY)
            .fetch_all(pool)
            .await?;
        let mut old: Vec<(DateTime<Utc>, String)> = rows
            .into_iter()
            .filter_map(|(id, at)| {
                let at = DateTime::parse_from_rfc3339(&at).ok()?.with_timezone(&Utc);
                (at < cutoff).then_some((at, id))
            })
            .collect();
        old.sort();
        Ok(old.into_iter().map(|(_, id)| id).collect())
    }

    /// How many recordings `keep` would delete now (the confirmation's count).
    pub async fn count(
        pool: &Pool<Sqlite>,
        keep: &str,
        now: DateTime<Utc>,
    ) -> Result<usize, sqlx::Error> {
        match keep_days(keep) {
            None => Ok(0),
            Some(days) => Ok(older_than(pool, now - Duration::days(days), keeps_used(keep))
                .await?
                .len()),
        }
    }

    /// Whether the sweep waits: a recording runs or one is starting. Always
    /// on listening doesn't count (its open conversation is left alone).
    pub fn busy(active: &crate::recording_state::Active, starting: bool) -> bool {
        starting || active.is_recording()
    }

    /// Delete what `keep` no longer keeps, except `open` (Always on's open
    /// conversation); `busy`: a recording runs, so nothing is deleted. One
    /// failure doesn't stop the others.
    pub async fn sweep<F, Fut>(
        pool: &Pool<Sqlite>,
        keep: &str,
        now: DateTime<Utc>,
        busy: bool,
        open: Option<&str>,
        delete: F,
    ) -> Result<Sweep, sqlx::Error>
    where
        F: Fn(String) -> Fut,
        Fut: std::future::Future<Output = Result<(), String>>,
    {
        if busy {
            return Ok(Sweep {
                skipped: true,
                ..Default::default()
            });
        }
        let Some(days) = keep_days(keep) else {
            return Ok(Sweep::default());
        };
        let mut out = Sweep::default();
        for id in older_than(pool, now - Duration::days(days), keeps_used(keep)).await? {
            if open == Some(id.as_str()) {
                continue;
            }
            match delete(id.clone()).await {
                Ok(()) => out.deleted += 1,
                Err(e) => {
                    out.failed += 1;
                    log::error!("Always on: couldn't remove recording {} ({})", id, e);
                }
            }
        }
        if out.deleted + out.failed > 0 {
            log::info!(
                "Always on: kept for {} days: {} removed, {} failed",
                days,
                out.deleted,
                out.failed
            );
        }
        Ok(out)
    }

    /// One sweep in the app.
    pub async fn run_app(app: &tauri::AppHandle) -> Result<Sweep, String> {
        use tauri::{Emitter, Manager};
        let state = app.try_state::<crate::AppState>().ok_or("App not ready")?;
        let keep = state
            .settings
            .get(KEEP_SETTING)
            .await
            .ok()
            .flatten()
            .unwrap_or_else(|| DEFAULT_KEEP.into());
        let active = crate::recording_state::active_for(&state);
        let busy = busy(&active, crate::commands::start_in_progress());
        let open = match &active {
            crate::recording_state::Active::AlwaysOn { conversation } => conversation.clone(),
            _ => None,
        }
        .or_else(|| live::LIVE.status().conversation);
        let db = state.database.clone();
        let out = sweep(db.pool(), &keep, Utc::now(), busy, open.as_deref(), |id| {
            let db = db.clone();
            async move { crate::commands::delete_recording(&db, &id).await }
        })
        .await
        .map_err(|e| e.to_string())?;
        if !out.skipped {
            *LAST.lock() = out.clone();
        }
        if out.deleted > 0 {
            let _ = app.emit(CHANGED_EVENT, ());
        }
        Ok(out)
    }

    /// 90 seconds after launch, then once a day (every 10 minutes while
    /// a recording runs, so it runs soon after).
    pub fn start(app: tauri::AppHandle) {
        tauri::async_runtime::spawn(async move {
            tokio::time::sleep(std::time::Duration::from_secs(90)).await;
            loop {
                let again = match run_app(&app).await {
                    Ok(s) if s.skipped => 600,
                    _ => 24 * 3600,
                };
                tokio::time::sleep(std::time::Duration::from_secs(again)).await;
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    pub(crate) fn t(s: &str) -> DateTime<FixedOffset> {
        DateTime::parse_from_rfc3339(s).unwrap()
    }

    #[test]
    fn first_kept_speech_opens_and_ten_quiet_minutes_finish() {
        let mut c = ConversationClock::new();
        assert!(c.tick(t("2026-12-03T09:00:00-08:00")).is_empty());
        let ev = c.segment(t("2026-12-03T09:00:03-08:00"), true);
        assert_eq!(
            ev,
            vec![ClockEvent::Opened {
                started: t("2026-12-03T09:00:03-08:00")
            }]
        );
        c.set_id("m1");
        assert_eq!(c.conversation(), Some("m1"));
        c.segment(t("2026-12-03T09:02:00-08:00"), true);
        // Tick every 5 s up to 9:11:59: still open
        let mut now = t("2026-12-03T09:00:05-08:00");
        while now < t("2026-12-03T09:12:00-08:00") {
            assert!(c.tick(now).is_empty(), "{}", now);
            now += Duration::seconds(5);
        }
        assert_eq!(
            c.tick(now),
            vec![ClockEvent::Finished {
                id: Some("m1".into()),
                started: t("2026-12-03T09:00:03-08:00"),
                ended_at: t("2026-12-03T09:02:05-08:00")
            }]
        );
        assert_eq!(c.state, ClockState::Idle);
    }

    #[test]
    fn filtered_segments_never_open_a_conversation() {
        let mut c = ConversationClock::new();
        for s in 0..20 {
            assert!(c
                .segment(
                    t("2026-12-03T09:00:00-08:00") + Duration::seconds(s * 10),
                    false
                )
                .is_empty());
        }
        assert_eq!(c.state, ClockState::Idle);
    }

    #[test]
    fn midnight_and_three_hours_split() {
        let mut c = ConversationClock::new();
        c.segment(t("2026-12-03T23:58:00-08:00"), true);
        let ev = c.segment(t("2026-12-04T00:00:30-08:00"), true);
        assert!(matches!(ev[0], ClockEvent::Finished { .. }));
        assert_eq!(
            ev[1],
            ClockEvent::Opened {
                started: t("2026-12-04T00:00:30-08:00")
            }
        );

        let mut c = ConversationClock::new();
        let t0 = t("2026-12-03T09:00:00-08:00");
        c.segment(t0, true);
        let mut at = t0;
        // Ticks every 5 s and someone talking every minute, for 3 hours
        while at < t0 + Duration::hours(3) - Duration::seconds(5) {
            at += Duration::seconds(5);
            if (at - t0).num_seconds() % 60 == 0 {
                assert!(c.segment(at, true).is_empty(), "{}", at);
            }
            assert!(c.tick(at).is_empty(), "{}", at);
        }
        let ev = c.tick(t0 + Duration::hours(3));
        assert!(matches!(&ev[..], [ClockEvent::Finished { .. }]), "{:?}", ev);
    }

    #[test]
    fn yield_pause_and_stop_finish_and_ignore_speech_until_resume() {
        let mut c = ConversationClock::new();
        c.segment(t("2026-12-03T09:00:00-08:00"), true);
        assert_eq!(c.yield_now().len(), 1);
        assert_eq!(c.mode, Mode::Yielded);
        assert!(c.segment(t("2026-12-03T09:01:00-08:00"), true).is_empty());
        c.resume();
        assert_eq!(c.segment(t("2026-12-03T09:30:00-08:00"), true).len(), 1);
        assert_eq!(c.pause().len(), 1);
        assert!(c.segment(t("2026-12-03T09:31:00-08:00"), true).is_empty());
        assert!(c.stop().is_empty(), "nothing open");
        assert_eq!(c.mode, Mode::Stopped);
    }

    #[test]
    fn clock_jump_finishes_at_last_speech() {
        let mut c = ConversationClock::new();
        c.tick(t("2026-12-03T09:00:00-08:00"));
        c.segment(t("2026-12-03T09:00:02-08:00"), true);
        c.tick(t("2026-12-03T09:00:05-08:00"));
        let ev = c.tick(t("2026-12-03T11:00:00-08:00"));
        assert_eq!(
            ev,
            vec![
                ClockEvent::Finished {
                    id: None,
                    started: t("2026-12-03T09:00:02-08:00"),
                    ended_at: t("2026-12-03T09:00:07-08:00")
                },
                ClockEvent::Slept
            ]
        );
    }

    #[test]
    fn quiet_hours() {
        let at = |s| t(s);
        assert_eq!(
            in_quiet_hours("off", at("2026-12-03T23:00:00-08:00")),
            Ok(false)
        );
        assert_eq!(
            in_quiet_hours("21:00-07:00", at("2026-12-03T23:00:00-08:00")),
            Ok(true)
        );
        assert_eq!(
            in_quiet_hours("21:00-07:00", at("2026-12-04T06:59:00-08:00")),
            Ok(true)
        );
        assert_eq!(
            in_quiet_hours("21:00-07:00", at("2026-12-04T07:00:00-08:00")),
            Ok(false)
        );
        assert_eq!(
            in_quiet_hours("21:00-07:00", at("2026-12-03T20:59:00-08:00")),
            Ok(false)
        );
        assert_eq!(
            in_quiet_hours("12:00-13:00", at("2026-12-03T12:30:00-08:00")),
            Ok(true)
        );
        assert_eq!(
            in_quiet_hours("12:00-13:00", at("2026-12-03T13:30:00-08:00")),
            Ok(false)
        );
        for bad in [
            "07:00-07:00",
            "",
            "7:00-9:00",
            "24:00-07:00",
            "21:00",
            "aa:bb-cc:dd",
            "21:60-07:00",
        ] {
            assert_eq!(
                in_quiet_hours(bad, at("2026-12-03T12:00:00-08:00")),
                Err(InvalidQuietHours),
                "{:?}",
                bad
            );
        }
    }

    // ─── Inputs (§12) ────────────────────────────────────────────────────────

    #[test]
    fn inputs_are_checked() {
        assert_eq!(
            enable_check(true, false, false),
            Err(AlwaysOnError::NoticeRequired)
        );
        assert!(AlwaysOnError::NoticeRequired
            .to_string()
            .starts_with("NOTICE_REQUIRED: "));
        assert_eq!(enable_check(true, true, false), Ok(()));
        assert_eq!(
            enable_check(true, false, true),
            Ok(()),
            "accepted before on this Mac"
        );
        assert_eq!(enable_check(false, false, false), Ok(()));

        assert_eq!(
            check_quiet_hours(" 21:00-07:00 ").as_deref(),
            Ok("21:00-07:00")
        );
        assert_eq!(check_quiet_hours("off").as_deref(), Ok("off"));
        for bad in ["07:00-07:00", "25:00-07:00", "9pm-7am", ""] {
            assert_eq!(
                check_quiet_hours(bad),
                Err(AlwaysOnError::Invalid("quiet_hours")),
                "{:?}",
                bad
            );
        }
        assert_eq!(
            AlwaysOnError::Invalid("quiet_hours").to_string(),
            "INVALID: quiet_hours"
        );

        for ok in KEEP_VALUES {
            assert_eq!(check_keep(ok), Ok(ok));
        }
        for bad in ["14", "forever!", "", "-7", "0"] {
            assert_eq!(
                check_keep(bad),
                Err(AlwaysOnError::Invalid("keep")),
                "{:?}",
                bad
            );
        }
        assert_eq!(keep_days("forever"), None);
        assert_eq!(keep_days("30"), Some(30));
        assert_eq!(check_keep("unused_90"), Ok("unused_90"));
        assert_eq!(keep_days("unused_90"), Some(90));
        assert_eq!(KEEP_VALUES[0], DEFAULT_KEEP);
        assert!(keeps_used("unused_90"));
        for other in ["forever", "365", "90", "30", "7", "14"] {
            assert!(!keeps_used(other), "{}", other);
        }
        assert_eq!(keep_days("14"), None, "an unknown value deletes nothing");

        assert_eq!(
            check_notice("  Recorded with noFriction.  ").as_deref(),
            Ok("Recorded with noFriction.")
        );
        assert!(
            check_notice(&"é".repeat(280)).is_ok(),
            "280 characters, not bytes"
        );
        for bad in [
            "".to_string(),
            "   ".into(),
            "x".repeat(281),
            "line\nbreak".into(),
            "bell\u{7}".into(),
        ] {
            assert_eq!(
                check_notice(&bad),
                Err(AlwaysOnError::Invalid("notice")),
                "{:?}",
                bad
            );
        }
        assert!(check_notice(DEFAULT_NOTICE_TEXT).is_ok());
        assert_eq!(
            conversation_title(t("2026-12-03T09:14:00-08:00")),
            "Always on — Dec 3, 9:14 AM"
        );
        assert_eq!(
            conversation_title(t("2026-12-03T21:05:00-08:00")),
            "Always on — Dec 3, 9:05 PM"
        );
        // Untitled, so a calendar event it overlaps names it
        assert!(crate::recording_kind::is_untitled_title(
            &conversation_title(t("2026-12-03T21:05:00-08:00"))
        ));
    }

    #[test]
    fn pauses_come_and_go_by_themselves() {
        use crate::power_manager::Battery;
        let bat = |percent, on_power| Some(Battery { percent, on_power });
        let gb = Some(50_000_000_000u64);
        assert_eq!(
            auto_pause(None, None, false, gb),
            None,
            "no battery never pauses"
        );
        assert_eq!(
            auto_pause(None, bat(19, false), false, gb),
            Some(PauseReason::Battery)
        );
        assert_eq!(auto_pause(None, bat(19, true), false, gb), None, "on power");
        assert_eq!(
            auto_pause(Some(PauseReason::Battery), bat(24, false), false, gb),
            Some(PauseReason::Battery)
        );
        assert_eq!(
            auto_pause(Some(PauseReason::Battery), bat(25, false), false, gb),
            None
        );
        assert_eq!(
            auto_pause(Some(PauseReason::Battery), bat(21, true), false, gb),
            None
        );
        assert_eq!(
            auto_pause(None, bat(22, false), false, gb),
            None,
            "between 20 and 25 keeps listening"
        );
        assert_eq!(
            auto_pause(None, None, true, gb),
            Some(PauseReason::QuietHours)
        );
        assert_eq!(
            auto_pause(Some(PauseReason::QuietHours), None, false, gb),
            None
        );
        assert_eq!(
            auto_pause(None, None, false, Some(499_000_000)),
            Some(PauseReason::Disk)
        );
        assert_eq!(
            auto_pause(Some(PauseReason::Disk), None, false, Some(900_000_000)),
            Some(PauseReason::Disk)
        );
        assert_eq!(
            auto_pause(Some(PauseReason::Disk), None, false, Some(1_100_000_000)),
            None
        );
        assert_eq!(auto_pause(None, None, false, None), None, "unmeasured disk");
        for sticky in [
            PauseReason::Owner,
            PauseReason::Mic,
            PauseReason::CouldntSave,
        ] {
            assert_eq!(auto_pause(Some(sticky), None, false, gb), Some(sticky));
        }
    }

    // ─── The runtime, with a fake app ────────────────────────────────────────

    use super::live::{Host, Live};
    use parking_lot::Mutex as PMutex;
    use std::collections::HashMap;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    struct Fake {
        now: PMutex<DateTime<Utc>>,
        settings: PMutex<HashMap<String, String>>,
        mic: AtomicBool,
        model: AtomicBool,
        recording: AtomicBool,
        fail_starts: AtomicUsize,
        starts: AtomicUsize,
        stops: AtomicUsize,
        row_fails: AtomicBool,
        rows: PMutex<Vec<(String, DateTime<Utc>)>>,
        written: PMutex<Vec<(String, String)>>,
        finished: PMutex<Vec<(String, DateTime<Utc>)>>,
        last_speech: PMutex<Option<DateTime<Utc>>>,
        battery: PMutex<Option<crate::power_manager::Battery>>,
        free: PMutex<Option<u64>>,
        active: PMutex<Option<Option<String>>>,
        notices: PMutex<Vec<String>>,
    }

    impl Fake {
        fn new(at: &str) -> Self {
            Self {
                now: PMutex::new(t(at).with_timezone(&Utc)),
                settings: PMutex::new(HashMap::new()),
                mic: AtomicBool::new(true),
                model: AtomicBool::new(true),
                recording: AtomicBool::new(false),
                fail_starts: AtomicUsize::new(0),
                starts: AtomicUsize::new(0),
                stops: AtomicUsize::new(0),
                row_fails: AtomicBool::new(false),
                rows: PMutex::new(Vec::new()),
                written: PMutex::new(Vec::new()),
                finished: PMutex::new(Vec::new()),
                last_speech: PMutex::new(None),
                battery: PMutex::new(None),
                free: PMutex::new(Some(50_000_000_000)),
                active: PMutex::new(None),
                notices: PMutex::new(Vec::new()),
            }
        }
        fn at(&self, secs: i64) -> DateTime<Utc> {
            *self.now.lock() + Duration::seconds(secs)
        }
        fn advance(&self, secs: i64) {
            *self.now.lock() += Duration::seconds(secs);
        }
        /// Tick every 5 s for `secs`
        async fn run(&self, live: &Live, secs: i64) {
            let mut left = secs;
            while left > 0 {
                self.advance(5);
                left -= 5;
                live.tick(self).await;
            }
        }
        fn finished(&self) -> Vec<(String, DateTime<Utc>)> {
            self.finished.lock().clone()
        }
    }

    #[async_trait::async_trait]
    impl Host for Fake {
        fn now(&self) -> DateTime<Utc> {
            *self.now.lock()
        }
        fn local(&self, t: DateTime<Utc>) -> DateTime<FixedOffset> {
            t.with_timezone(&FixedOffset::west_opt(8 * 3600).unwrap())
        }
        async fn setting(&self, key: &str) -> Option<String> {
            self.settings.lock().get(key).cloned()
        }
        fn mic_allowed(&self) -> bool {
            self.mic.load(Ordering::SeqCst)
        }
        fn model_ready(&self) -> bool {
            self.model.load(Ordering::SeqCst)
        }
        fn recording(&self) -> bool {
            self.recording.load(Ordering::SeqCst)
        }
        fn start_capture(&self) -> Result<(), String> {
            if self
                .fail_starts
                .fetch_update(Ordering::SeqCst, Ordering::SeqCst, |n| n.checked_sub(1))
                .is_ok()
            {
                return Err("no input device".into());
            }
            self.starts.fetch_add(1, Ordering::SeqCst);
            Ok(())
        }
        fn stop_capture(&self) {
            self.stops.fetch_add(1, Ordering::SeqCst);
        }
        async fn settle(&self) {}
        fn create_conversation(&self, started: DateTime<Utc>) -> Result<String, String> {
            if self.row_fails.load(Ordering::SeqCst) {
                return Err("database is locked".into());
            }
            let mut rows = self.rows.lock();
            let id = format!("c{}", rows.len() + 1);
            rows.push((id.clone(), started));
            Ok(id)
        }
        fn write_held(&self, meeting_id: &str, held: &[HeldSegment]) -> usize {
            let mut w = self.written.lock();
            for h in held {
                w.push((meeting_id.to_string(), h.text.clone()));
            }
            held.len()
        }
        async fn finish(&self, meeting_id: &str, ended_at: DateTime<Utc>) {
            self.finished
                .lock()
                .push((meeting_id.to_string(), ended_at));
        }
        fn last_speech(&self) -> Option<DateTime<Utc>> {
            *self.last_speech.lock()
        }
        fn battery(&self) -> Option<crate::power_manager::Battery> {
            *self.battery.lock()
        }
        fn free_bytes(&self) -> Option<u64> {
            *self.free.lock()
        }
        fn set_active(&self, listening: bool, conversation: Option<String>) {
            *self.active.lock() = listening.then_some(conversation);
        }
        fn notify(&self, title: &str, _body: &str) {
            self.notices.lock().push(title.to_string());
        }
        fn changed(&self) {}
    }

    fn line(f: &Fake, secs: i64, text: &str) -> HeldSegment {
        HeldSegment {
            text: text.into(),
            start: f.at(secs),
            word_timings: None,
            side: Some("mic"),
        }
    }

    #[tokio::test]
    async fn a_conversation_row_is_made_at_its_first_kept_line_only() {
        let f = Fake::new("2026-12-03T09:00:00-08:00");
        let live = Live::new();
        assert_eq!(
            live.conversation_for(&f, f.at(0)),
            None,
            "off: nothing is stored"
        );
        live.start(&f).await.unwrap();
        assert_eq!(live.status().state, "listening");
        assert_eq!(f.starts.load(Ordering::SeqCst), 1);
        assert_eq!(
            *f.active.lock(),
            Some(None),
            "listening, no conversation yet"
        );
        // Silence and filtered lines (they never reach the resolver): no row
        f.run(&live, 30 * 60).await;
        assert!(f.rows.lock().is_empty());
        let first = live.conversation_for(&f, f.at(-2));
        assert_eq!(first.as_deref(), Some("c1"));
        assert_eq!(f.rows.lock()[0].1, f.at(-2), "started at the line's start");
        assert_eq!(*f.active.lock(), Some(Some("c1".to_string())));
        assert_eq!(live.conversation_for(&f, f.at(3)).as_deref(), Some("c1"));
        assert_eq!(f.rows.lock().len(), 1, "one row per conversation");
        assert_eq!(live.status().conversation.as_deref(), Some("c1"));
    }

    #[test]
    fn the_meter_follows_the_microphone_level() {
        assert_eq!(meter_level(&[]), 0.0);
        assert_eq!(meter_level(&[0.0; 160]), 0.0, "silence");
        assert_eq!(meter_level(&[0.0001; 160]), 0.0, "below -60 dBFS");
        let full = meter_level(&[1.0, -1.0, 1.0, -1.0]);
        assert!((full - 1.0).abs() < 1e-6, "full scale");
        let speech = meter_level(&[0.1, -0.1, 0.1, -0.1]);
        assert!((speech - 2.0 / 3.0).abs() < 1e-3, "-20 dBFS is two thirds");
        assert!(meter_level(&[f32::NAN; 4]) == 0.0);
    }

    #[tokio::test]
    async fn deleting_the_open_conversation_lets_the_next_line_open_a_new_one() {
        let f = Fake::new("2026-12-03T09:00:00-08:00");
        let live = Live::new();
        live.start(&f).await.unwrap();
        let first = live.conversation_for(&f, f.at(0)).unwrap();
        *f.last_speech.lock() = Some(f.at(1));
        f.run(&live, 10).await;
        // Another recording's delete changes nothing
        live.forget(&f, "someone-else");
        assert_eq!(live.status().conversation.as_deref(), Some(first.as_str()));
        live.forget(&f, &first);
        assert_eq!(live.status().conversation, None);
        assert_eq!(*f.active.lock(), Some(None), "still listening");
        assert_eq!(live.status().state, "listening");
        // Lines said before the Delete that Whisper hands over after it go with it
        assert_eq!(live.conversation_for(&f, f.at(-5)), None);
        assert_eq!(live.status().conversation, None);
        assert_eq!(f.rows.lock().len(), 1, "no row for them");
        let next = live.conversation_for(&f, f.at(1)).unwrap();
        assert_ne!(next, first, "the next kept line opens a new conversation");
        assert_eq!(f.rows.lock().len(), 2);
        f.run(&live, 11 * 60).await;
        assert_eq!(
            f.finished()
                .iter()
                .map(|(id, _)| id.clone())
                .collect::<Vec<_>>(),
            vec![next],
            "the deleted one is never finished"
        );
    }

    #[tokio::test]
    async fn a_recording_takes_the_microphone_and_gives_it_back() {
        let f = Fake::new("2026-12-03T09:00:00-08:00");
        let live = Live::new();
        live.start(&f).await.unwrap();
        let id = live.conversation_for(&f, f.at(0)).unwrap();
        *f.last_speech.lock() = Some(f.at(4));
        f.run(&live, 10).await;
        live.yield_now(&f).await;
        assert_eq!(
            f.finished(),
            vec![(id.clone(), f.at(-10 + 4 + END_PAD_SECS))]
        );
        assert_eq!(f.stops.load(Ordering::SeqCst), 1);
        assert_eq!(live.status().state, "yielded");
        assert_eq!(*f.active.lock(), None);
        // A line finished just after the microphone stopped joins its conversation
        assert_eq!(
            live.conversation_for(&f, f.at(-1)).as_deref(),
            Some(id.as_str())
        );
        // Nothing new is stored while the recording runs
        f.recording.store(true, Ordering::SeqCst);
        f.advance(120);
        assert_eq!(live.conversation_for(&f, f.at(0)), None);
        f.run(&live, 60).await;
        assert_eq!(
            f.starts.load(Ordering::SeqCst),
            1,
            "not while the recording runs"
        );
        f.recording.store(false, Ordering::SeqCst);
        live.resume_after_recording(&f).await;
        assert_eq!(live.status().state, "listening");
        assert_eq!(f.starts.load(Ordering::SeqCst), 2);
        assert_eq!(f.finished().len(), 1, "finished once");
        // Turned on while the owner records: it waits for the recording
        let f2 = Fake::new("2026-12-03T09:00:00-08:00");
        f2.recording.store(true, Ordering::SeqCst);
        let live2 = Live::new();
        live2.start(&f2).await.unwrap();
        assert_eq!(
            (live2.status().state, f2.starts.load(Ordering::SeqCst)),
            ("yielded", 0)
        );
        f2.recording.store(false, Ordering::SeqCst);
        f2.run(&live2, 5).await;
        assert_eq!(
            live2.status().state,
            "listening",
            "the tick notices the recording ended"
        );
    }

    #[tokio::test]
    async fn each_conversation_is_finished_once() {
        let f = Fake::new("2026-12-03T09:00:00-08:00");
        let live = Live::new();
        live.start(&f).await.unwrap();
        live.conversation_for(&f, f.at(0)).unwrap();
        *f.last_speech.lock() = Some(f.at(3));
        f.run(&live, 9 * 60).await;
        assert!(f.finished().is_empty(), "nine quiet minutes: still open");
        f.run(&live, 2 * 60).await;
        assert_eq!(
            f.finished(),
            vec![("c1".to_string(), f.at(-11 * 60 + 3 + 5))]
        );
        f.run(&live, 30 * 60).await;
        live.conversation_for(&f, f.at(0)).unwrap();
        live.end_conversation(&f).await;
        assert_eq!(
            live.status().state,
            "listening",
            "Stop ends the conversation, not Always on"
        );
        live.stop(&f).await;
        live.stop(&f).await;
        let ids: Vec<String> = f.finished().into_iter().map(|(id, _)| id).collect();
        assert_eq!(ids, vec!["c1".to_string(), "c2".to_string()]);
        assert_eq!(live.status().state, "off");
        assert_eq!(*f.active.lock(), None);
    }

    #[tokio::test]
    async fn sleep_finishes_at_the_last_line_and_restarts_the_microphone() {
        let f = Fake::new("2026-12-03T09:00:00-08:00");
        let live = Live::new();
        live.start(&f).await.unwrap();
        f.run(&live, 5).await;
        live.conversation_for(&f, f.at(0)).unwrap();
        *f.last_speech.lock() = Some(f.at(2));
        f.run(&live, 5).await;
        let last = *f.last_speech.lock();
        f.advance(2 * 3600);
        live.tick(&f).await;
        assert_eq!(
            f.finished(),
            vec![("c1".to_string(), last.unwrap() + Duration::seconds(5))]
        );
        assert_eq!(
            (
                f.stops.load(Ordering::SeqCst),
                f.starts.load(Ordering::SeqCst)
            ),
            (1, 2)
        );
        assert_eq!(live.status().state, "listening");
        // The microphone doesn't come back twice: paused, Try again
        f.fail_starts.store(2, Ordering::SeqCst);
        f.advance(3600);
        live.tick(&f).await;
        assert_eq!(live.status().reason, Some("mic"));
        assert_eq!(live.status().label, Some("Microphone unavailable"));
        f.run(&live, 60).await;
        assert_eq!(live.status().reason, Some("mic"), "only Try again ends it");
        live.resume(&f).await.unwrap();
        assert_eq!(live.status().state, "listening");
    }

    #[tokio::test]
    async fn battery_quiet_hours_and_disk_pause_and_resume() {
        use crate::power_manager::Battery;
        let f = Fake::new("2026-12-03T20:59:00-08:00");
        f.settings
            .lock()
            .insert(QUIET_HOURS_SETTING.into(), "21:00-07:00".into());
        let live = Live::new();
        live.start(&f).await.unwrap();
        live.conversation_for(&f, f.at(0)).unwrap();
        f.run(&live, 60).await;
        assert_eq!(live.status().reason, Some("quiet_hours"));
        assert_eq!(f.finished().len(), 1, "the conversation finishes first");
        assert_eq!(f.stops.load(Ordering::SeqCst), 1);
        // The owner's Resume in quiet hours: still quiet hours
        live.resume(&f).await.unwrap();
        assert_eq!(live.status().reason, Some("quiet_hours"));
        f.settings
            .lock()
            .insert(QUIET_HOURS_SETTING.into(), "off".into());
        f.run(&live, 5).await;
        assert_eq!(live.status().state, "listening");

        *f.battery.lock() = Some(Battery {
            percent: 19,
            on_power: false,
        });
        f.run(&live, 5).await;
        assert_eq!(live.status().reason, Some("battery"));
        *f.battery.lock() = Some(Battery {
            percent: 24,
            on_power: false,
        });
        f.run(&live, 5).await;
        assert_eq!(live.status().reason, Some("battery"));
        *f.battery.lock() = Some(Battery {
            percent: 24,
            on_power: true,
        });
        f.run(&live, 5).await;
        assert_eq!(live.status().state, "listening", "on power");

        *f.free.lock() = Some(400_000_000);
        f.run(&live, 5).await;
        assert_eq!(live.status().reason, Some("disk"));
        *f.free.lock() = Some(2_000_000_000);
        f.run(&live, 5).await;
        assert_eq!(live.status().state, "listening");

        live.pause(&f).await.unwrap();
        f.run(&live, 60).await;
        assert_eq!(
            live.status().reason,
            Some("owner"),
            "the owner's Pause stays"
        );
        assert!(live.status().paused_until.is_some());
        // Pause for 1 hour: it ends by itself
        f.run(&live, 3600).await;
        assert_eq!(live.status().state, "listening", "the hour is over");
        assert_eq!(live.status().paused_until, None);
        // Resume clears it
        live.pause(&f).await.unwrap();
        live.resume(&f).await.unwrap();
        assert_eq!(live.status().paused_until, None);
        // The hour ends in quiet hours: quiet hours win
        live.pause(&f).await.unwrap();
        f.settings
            .lock()
            .insert(QUIET_HOURS_SETTING.into(), "00:00-23:59".into());
        f.run(&live, 3600).await;
        assert_eq!(live.status().reason, Some("quiet_hours"));
        assert_eq!(live.status().paused_until, None);
        live.stop(&f).await;
        assert_eq!(live.pause(&f).await, Err(AlwaysOnError::Off));
    }

    #[tokio::test]
    async fn lines_wait_while_the_row_cant_be_made() {
        let f = Fake::new("2026-12-03T09:00:00-08:00");
        let live = Live::new();
        live.start(&f).await.unwrap();
        f.row_fails.store(true, Ordering::SeqCst);
        assert_eq!(live.conversation_for(&f, f.at(0)), None);
        live.hold(line(&f, 0, "first"));
        assert_eq!(live.conversation_for(&f, f.at(5)), None);
        live.hold(line(&f, 5, "second"));
        assert_eq!(live.status().waiting_lines, 2);
        f.row_fails.store(false, Ordering::SeqCst);
        assert_eq!(live.conversation_for(&f, f.at(10)).as_deref(), Some("c1"));
        assert_eq!(
            *f.written.lock(),
            vec![
                ("c1".to_string(), "first".to_string()),
                ("c1".to_string(), "second".to_string())
            ]
        );
        assert_eq!(
            f.rows.lock()[0].1,
            f.at(0),
            "the conversation started at its first line"
        );
        assert_eq!(live.status().waiting_lines, 0);

        // Past the cap: Always on pauses "Couldn't save"
        f.row_fails.store(true, Ordering::SeqCst);
        live.end_conversation(&f).await;
        f.advance(60);
        assert_eq!(live.conversation_for(&f, f.at(0)), None);
        for i in 0..(MAX_HELD_SEGMENTS as i64 + 5) {
            live.hold(line(&f, i, "more"));
        }
        assert_eq!(live.status().waiting_lines, MAX_HELD_SEGMENTS);
        live.tick(&f).await;
        assert_eq!(live.status().reason, Some("couldnt_save"));
        assert_eq!(live.status().label, Some("Couldn't save"));
        // The pause finished the conversation, which tried its row once more
        assert_eq!(f.rows.lock().len(), 1);
        f.row_fails.store(false, Ordering::SeqCst);
        live.resume(&f).await.unwrap();
        assert_eq!(live.status().state, "listening");
    }

    #[tokio::test]
    async fn turning_on_needs_the_model_and_the_microphone_and_resumes_at_launch() {
        let f = Fake::new("2026-12-03T09:00:00-08:00");
        let live = Live::new();
        f.model.store(false, Ordering::SeqCst);
        assert_eq!(live.start(&f).await, Err(AlwaysOnError::ModelMissing));
        f.model.store(true, Ordering::SeqCst);
        f.mic.store(false, Ordering::SeqCst);
        assert_eq!(live.start(&f).await, Err(AlwaysOnError::MicDenied));
        assert!(!live.is_on());
        f.mic.store(true, Ordering::SeqCst);
        // At launch, with the setting on, it starts by itself and says so
        f.settings
            .lock()
            .insert(ENABLED_SETTING.into(), "true".into());
        live.tick(&f).await;
        assert!(live.is_on());
        assert_eq!(
            *f.notices.lock(),
            vec!["Always on is listening".to_string()]
        );
        live.stop(&f).await;
        live.tick(&f).await;
        assert!(!live.is_on(), "only at launch");
    }

    /// Always on never holds the sleep assertion (recordings do, DMG only):
    /// nothing in its runtime asks for it.
    #[test]
    fn always_on_never_keeps_the_mac_awake() {
        let src = include_str!("always_on.rs");
        let code = src.split("#[cfg(test)]").next().unwrap();
        assert!(!code.contains("prevent_sleep"));
        assert!(!code.contains("power_manager.prevent"));
        assert!(!code.contains("IOPMAssertion"));
    }

    #[tokio::test]
    async fn logs_carry_ids_never_lines() {
        crate::test_log::install();
        let f = Fake::new("2026-12-03T09:00:00-08:00");
        let live = Live::new();
        live.start(&f).await.unwrap();
        f.row_fails.store(true, Ordering::SeqCst);
        live.conversation_for(&f, f.at(0));
        live.hold(line(&f, 0, "the zanzibar launch codes"));
        f.row_fails.store(false, Ordering::SeqCst);
        live.conversation_for(&f, f.at(3));
        live.stop(&f).await;
        let lines = crate::test_log::lines();
        assert!(
            lines.iter().any(|l| l.contains("::always_on")),
            "{:?}",
            lines
        );
        assert!(
            !lines.iter().any(|l| l.to_lowercase().contains("zanzibar")),
            "{:?}",
            lines
        );
    }

    // ─── Keep Always on for ──────────────────────────────────────────────────

    async fn db() -> (std::path::PathBuf, crate::database::DatabaseManager) {
        let dir = std::env::temp_dir().join(format!("nf-always-on-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let db = crate::database::DatabaseManager::new(&dir.join("t.db"))
            .await
            .unwrap();
        db.run_migrations().await.unwrap();
        (dir, db)
    }

    async fn recording(
        db: &crate::database::DatabaseManager,
        id: &str,
        by: Option<&str>,
        days_ago: i64,
    ) {
        db.create_meeting(id, "Always on — Dec 3, 9:14 AM")
            .await
            .unwrap();
        sqlx::query("UPDATE meetings SET started_by = ?, started_at = ? WHERE id = ?")
            .bind(by)
            .bind((Utc::now() - Duration::days(days_ago)).to_rfc3339())
            .bind(id)
            .execute(db.pool())
            .await
            .unwrap();
    }

    #[tokio::test]
    async fn keep_counts_and_deletes_with_the_full_purge() {
        let (dir, db) = db().await;
        let now = Utc::now();
        recording(&db, "a-old", Some(STARTED_BY), 40).await;
        recording(&db, "a-new", Some(STARTED_BY), 10).await;
        recording(&db, "owner-old", None, 400).await;
        recording(&db, "today-old", Some("today"), 400).await;
        db.add_transcript_at("a-old", "a line", None, true, 0.9, now - Duration::days(40))
            .await
            .unwrap();
        let pool = db.pool();
        assert_eq!(retention::count(pool, "forever", now).await.unwrap(), 0);
        assert_eq!(retention::count(pool, "30", now).await.unwrap(), 1);
        assert_eq!(retention::count(pool, "7", now).await.unwrap(), 2);
        let out = retention::sweep(pool, "30", now, false, None, |id| {
            let db = &db;
            async move { crate::commands::delete_recording(db, &id).await }
        })
        .await
        .unwrap();
        assert_eq!(
            out,
            retention::Sweep {
                deleted: 1,
                failed: 0,
                skipped: false
            }
        );
        assert!(db.get_meeting("a-old").await.unwrap().is_none());
        let lines: i64 =
            sqlx::query_scalar("SELECT COUNT(*) FROM transcripts WHERE meeting_id = 'a-old'")
                .fetch_one(pool)
                .await
                .unwrap();
        assert_eq!(lines, 0);
        let gone: Option<i64> = sqlx::query_scalar(
            "SELECT deleted FROM sync_meta WHERE entity = 'recording' AND record_id = 'a-old'",
        )
        .fetch_optional(pool)
        .await
        .unwrap();
        assert_eq!(gone, Some(1), "the other device deletes it too");
        for kept in ["a-new", "owner-old", "today-old"] {
            assert!(db.get_meeting(kept).await.unwrap().is_some(), "{}", kept);
        }
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn the_default_keeps_what_was_opened_marked_or_used_in_your_day() {
        let (dir, db) = db().await;
        let now = Utc::now();
        for id in ["untouched", "opened", "marked", "in-your-day"] {
            recording(&db, id, Some(STARTED_BY), 100).await;
        }
        let pool = db.pool();
        sqlx::query("UPDATE meetings SET opened_at = ? WHERE id = 'opened'")
            .bind(now.to_rfc3339())
            .execute(pool)
            .await
            .unwrap();
        sqlx::query(
            "INSERT INTO meeting_markers (id, meeting_id, ts, kind, note, created_at) \
             VALUES ('k1', 'marked', ?, 'important', NULL, ?)",
        )
        .bind(now.to_rfc3339())
        .bind(now.to_rfc3339())
        .execute(pool)
        .await
        .unwrap();
        sqlx::query(
            "INSERT INTO day_notes (id, day, markdown, model_used, created_at, removed_note) \
             VALUES ('d1', '2026-08-26', '', NULL, ?, NULL)",
        )
        .bind(now.to_rfc3339())
        .execute(pool)
        .await
        .unwrap();
        sqlx::query("INSERT INTO day_note_sources (day_note_id, meeting_id) VALUES ('d1', 'in-your-day')")
            .execute(pool)
            .await
            .unwrap();
        assert_eq!(retention::count(pool, DEFAULT_KEEP, now).await.unwrap(), 1);
        assert_eq!(retention::count(pool, "30", now).await.unwrap(), 4);
        let out = retention::sweep(pool, DEFAULT_KEEP, now, false, None, |id| {
            let db = &db;
            async move { crate::commands::delete_recording(db, &id).await }
        })
        .await
        .unwrap();
        assert_eq!(out.deleted, 1);
        assert!(db.get_meeting("untouched").await.unwrap().is_none());
        for kept in ["opened", "marked", "in-your-day"] {
            assert!(db.get_meeting(kept).await.unwrap().is_some(), "{}", kept);
        }
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn retention_waits_while_recording_and_one_failure_doesnt_stop_the_rest() {
        let (dir, db) = db().await;
        let now = Utc::now();
        for (i, id) in ["a1", "a2", "a3"].iter().enumerate() {
            recording(&db, id, Some(STARTED_BY), 100 + i as i64).await;
        }
        let pool = db.pool();
        let tried = PMutex::new(Vec::new());
        let out = retention::sweep(pool, "90", now, true, None, |id| {
            tried.lock().push(id);
            async { Ok(()) }
        })
        .await
        .unwrap();
        assert!(
            out.skipped && tried.lock().is_empty(),
            "never while something records"
        );
        let out = retention::sweep(pool, "90", now, false, None, |id| {
            let db = &db;
            async move {
                if id == "a2" {
                    return Err("disk I/O error".to_string());
                }
                crate::commands::delete_recording(db, &id).await
            }
        })
        .await
        .unwrap();
        assert_eq!((out.deleted, out.failed), (2, 1));
        assert!(db.get_meeting("a2").await.unwrap().is_some());
        assert!(
            db.get_meeting("a1").await.unwrap().is_none()
                && db.get_meeting("a3").await.unwrap().is_none()
        );
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn retention_runs_while_always_on_listens_and_spares_the_open_conversation() {
        use crate::recording_state::Active;
        let listening = Active::AlwaysOn {
            conversation: Some("a1".into()),
        };
        assert!(
            !retention::busy(&listening, false),
            "Always on listening isn't a recording"
        );
        assert!(!retention::busy(
            &Active::AlwaysOn { conversation: None },
            false
        ));
        assert!(retention::busy(&Active::None, true), "a start under way");
        assert!(retention::busy(
            &Active::Recording {
                meeting_id: "m".into(),
                started_by: None,
                plan_item_id: None
            },
            false
        ));
        let (dir, db) = db().await;
        let now = Utc::now();
        recording(&db, "a1", Some(STARTED_BY), 100).await;
        recording(&db, "a2", Some(STARTED_BY), 100).await;
        let out = retention::sweep(db.pool(), "90", now, false, Some("a1"), |id| {
            let db = &db;
            async move { crate::commands::delete_recording(db, &id).await }
        })
        .await
        .unwrap();
        assert_eq!((out.deleted, out.failed, out.skipped), (1, 0, false));
        assert!(
            db.get_meeting("a1").await.unwrap().is_some(),
            "the open conversation is kept"
        );
        assert!(db.get_meeting("a2").await.unwrap().is_none());
        let _ = std::fs::remove_dir_all(dir);
    }
}
