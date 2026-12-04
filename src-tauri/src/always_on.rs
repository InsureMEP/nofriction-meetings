//! Always on (docs/AUTO_RECORDING.md §5.5, §6.7): the microphone stays on,
//! everything said is transcribed, and each conversation becomes an
//! ordinary Personal recording in the **Always on** notebook.
//!
//! This file holds the pure part shared with the iPhone and the watch
//! (`ConversationClock`, `in_quiet_hours`; Swift twin
//! `ios/NoFriction/Today/ConversationClock.swift`, golden fixtures in
//! `ios/NoFrictionTests/TodayFixtures/`) and the hooks the recording paths
//! call. The runtime behind the hooks comes with FEAT-002.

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

/// Hooks the recording paths call (§6.5). Always on itself runs in FEAT-002;
/// until then it is never on, so these do nothing.
pub mod live {
    use super::*;

    /// A recording is starting while Always on listens: finish the
    /// conversation and give the microphone up.
    pub async fn yield_now(_app: &tauri::AppHandle) {}

    /// A recording stopped: listen again if Always on yielded to it.
    pub async fn resume_after_recording() {}

    /// The conversation a kept segment starting at `segment_start` belongs
    /// to (the Whisper writer's `MeetingResolver::AlwaysOn`). None: don't
    /// store it.
    pub fn conversation_for(_segment_start: DateTime<Utc>) -> Option<String> {
        None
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
}
