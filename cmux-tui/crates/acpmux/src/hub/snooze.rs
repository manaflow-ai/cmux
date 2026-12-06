//! Part of `Hub`; see `hub/mod.rs`. Snooze a chat until a preset/custom time or until the agent
//! needs the user, then wake it back onto active lists with an unread mark.
//!
//! Stored in `SessionMeta::tags` so every client (Mac sidebar, iPhone, Web, peers, CLI) mirrors
//! one source of truth:
//! - [`SNOOZED_UNTIL_TAG`]: Unix ms timestamp string, or [`UNTIL_NEEDED`] (`"needed"`).
//! - [`SNOOZED_AT_TAG`]: Unix ms timestamp when the snooze began (distinguishes pre-existing vs
//!   new questions or failures when deciding an early wake).
//! - [`SNOOZE_WOKE_AT_TAG`]: Unix ms timestamp stamped when a snooze woke automatically (timer
//!   expired or agent needed the user); cleared when the user views or re-snoozes the chat.

use super::*;
use chrono::{DateTime, Datelike, Duration as ChronoDuration, NaiveTime, TimeZone};
use std::sync::LazyLock;

pub(crate) const SNOOZED_UNTIL_TAG: &str = "snoozedUntil";
pub(crate) const SNOOZED_AT_TAG: &str = "snoozedAt";
pub(crate) const SNOOZE_WOKE_AT_TAG: &str = "snoozeWokeAt";
pub(crate) const UNTIL_NEEDED: &str = "needed";

const ARCHIVED_TAG: &str = super::plan_build::ARCHIVED_TAG;
const ARCHIVED_BY_TAG: &str = super::inactive_archive::ARCHIVED_BY_TAG;
const SETTLED_TAG: &str = super::auto_settle::SETTLED_TAG;

/// Wakes [`Hub::snooze_wake_loop`] when any chat is snoozed or unsnoozed.
static SNOOZE_WAKE: LazyLock<tokio::sync::Notify> = LazyLock::new(tokio::sync::Notify::new);

/// When a snoozed chat wakes on its own.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum SnoozeUntil {
    /// Wake at this Unix timestamp in milliseconds.
    AtMs(u64),
    /// No timer; wakes only when the agent needs the user or the user wakes it manually.
    UntilNeeded,
}

impl SnoozeUntil {
    pub(crate) fn to_tag_value(self) -> String {
        match self {
            Self::AtMs(ms) => ms.to_string(),
            Self::UntilNeeded => UNTIL_NEEDED.to_owned(),
        }
    }

    pub(crate) fn from_tag_value(raw: &str) -> Option<Self> {
        if raw == UNTIL_NEEDED {
            return Some(Self::UntilNeeded);
        }
        raw.parse::<u64>().ok().filter(|ms| *ms > 0).map(Self::AtMs)
    }
}

/// Active snooze state read from a chat's tags.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum SnoozeState {
    None,
    Active { until: SnoozeUntil, snoozed_at: Option<u64> },
    Expired { until_ms: u64 },
}

fn local_day_at<Tz: TimeZone>(
    now: DateTime<Tz>,
    days_ahead: i64,
    hour: u32,
    minute: u32,
) -> Option<u64>
where
    Tz::Offset: Copy,
{
    let date = now.date_naive().checked_add_signed(ChronoDuration::days(days_ahead))?;
    let time = NaiveTime::from_hms_opt(hour, minute, 0)?;
    let naive = date.and_time(time);
    let tz = now.timezone();
    // During a DST spring-forward gap or fall-back ambiguity, pick the earliest valid local time.
    let resolved = tz.from_local_datetime(&naive).earliest().or_else(|| {
        let shifted = naive.checked_add_signed(ChronoDuration::hours(1))?;
        tz.from_local_datetime(&shifted).earliest()
    })?;
    u64::try_from(resolved.timestamp_millis()).ok()
}

fn parse_duration_ms(spec: &str) -> Option<u64> {
    let trimmed = spec.trim();
    if trimmed.len() < 2 {
        return None;
    }
    let split = trimmed.len().checked_sub(1)?;
    let (num_str, unit) = trimmed.split_at(split);
    let amount: u64 = num_str.parse().ok()?;
    if amount == 0 {
        return None;
    }
    let unit_ms: u64 = match unit {
        "s" => 1_000,
        "m" => 60_000,
        "h" => 3_600_000,
        "d" => 86_400_000,
        "w" => 7 * 86_400_000,
        _ => return None,
    };
    amount.checked_mul(unit_ms)
}

/// Parse a preset name (`1h`, `tonight`, `tomorrow`, `next-week`, `until-needed`), a duration
/// (`30m`, `2h`, `3d`), Unix ms, or RFC3339 timestamp relative to `now` in `tz`.
pub(crate) fn parse_snooze_target<Tz: TimeZone>(
    spec: &str,
    now: DateTime<Tz>,
) -> Result<SnoozeUntil, String>
where
    Tz::Offset: Copy,
{
    let trimmed = spec.trim();
    if trimmed.is_empty() {
        return Err("snooze time cannot be empty".to_owned());
    }
    let now_ms = u64::try_from(now.timestamp_millis()).unwrap_or(0);
    let lower = trimmed.to_ascii_lowercase();
    match lower.as_str() {
        "until-needed" | "until_needed" | "needed" | "indefinite" | "indefinitely" => {
            return Ok(SnoozeUntil::UntilNeeded);
        }
        "1h" | "1hour" | "hour" => {
            return Ok(SnoozeUntil::AtMs(now_ms.saturating_add(3_600_000)));
        }
        "tonight" | "evening" => {
            let today_evening = local_day_at(now.clone(), 0, 18, 0)
                .ok_or_else(|| "could not resolve tonight".to_owned())?;
            if today_evening > now_ms {
                return Ok(SnoozeUntil::AtMs(today_evening));
            }
            let tomorrow_evening = local_day_at(now, 1, 18, 0)
                .ok_or_else(|| "could not resolve tomorrow evening".to_owned())?;
            return Ok(SnoozeUntil::AtMs(tomorrow_evening));
        }
        "tomorrow" | "tomorrow-9am" | "tomorrow_9am" => {
            let wake = local_day_at(now, 1, 9, 0)
                .ok_or_else(|| "could not resolve tomorrow 9am".to_owned())?;
            return Ok(SnoozeUntil::AtMs(wake));
        }
        "next-week" | "next_week" | "nextweek" => {
            // Monday = 0 .. Sunday = 6; if today is Monday, advance 7 days to next Monday.
            let from_mon = i64::from(now.weekday().num_days_from_monday());
            let days_to_monday = if from_mon == 0 { 7 } else { 7 - from_mon };
            let wake = local_day_at(now, days_to_monday, 9, 0)
                .ok_or_else(|| "could not resolve next week".to_owned())?;
            return Ok(SnoozeUntil::AtMs(wake));
        }
        _ => {}
    }
    if let Some(delta_ms) = parse_duration_ms(&lower) {
        return Ok(SnoozeUntil::AtMs(now_ms.saturating_add(delta_ms)));
    }
    if let Ok(parsed) = DateTime::parse_from_rfc3339(trimmed) {
        let ms = u64::try_from(parsed.timestamp_millis())
            .map_err(|_| "snooze timestamp must be positive".to_owned())?;
        if ms <= now_ms {
            return Err("snooze time must be in the future".to_owned());
        }
        return Ok(SnoozeUntil::AtMs(ms));
    }
    if let Ok(ms) = trimmed.parse::<u64>() {
        if ms <= now_ms {
            return Err("snooze time must be in the future".to_owned());
        }
        return Ok(SnoozeUntil::AtMs(ms));
    }
    Err(format!(
        "unrecognized snooze time {spec:?} (use 1h, tonight, tomorrow, next-week, until-needed, a duration like 30m/2h/3d, or an ISO-8601 timestamp)"
    ))
}

/// Read the snooze state from `meta` at `now_ms`.
pub(crate) fn state_of(meta: &crate::store::SessionMeta, now_ms: u64) -> SnoozeState {
    let live_tag = |k: &str| {
        meta.tags
            .get(k)
            .filter(|t| t.expires_at.is_none_or(|e| e > now_ms))
            .map(|t| t.value.as_str())
    };
    let Some(until_raw) = live_tag(SNOOZED_UNTIL_TAG) else {
        return SnoozeState::None;
    };
    let Some(until) = SnoozeUntil::from_tag_value(until_raw) else {
        return SnoozeState::None;
    };
    let snoozed_at = live_tag(SNOOZED_AT_TAG).and_then(|v| v.parse::<u64>().ok());
    match until {
        SnoozeUntil::UntilNeeded => SnoozeState::Active { until, snoozed_at },
        SnoozeUntil::AtMs(ms) if ms > now_ms => SnoozeState::Active { until, snoozed_at },
        SnoozeUntil::AtMs(ms) => SnoozeState::Expired { until_ms: ms },
    }
}

/// Whether `meta` is actively snoozed at `now_ms`.
pub(crate) fn is_actively_snoozed(meta: &crate::store::SessionMeta, now_ms: u64) -> bool {
    matches!(state_of(meta, now_ms), SnoozeState::Active { .. })
}

/// Whether an actively snoozed chat should wake early because the agent needs the user.
pub(crate) fn should_wake_for_agent_need(
    snoozed_at: Option<u64>,
    has_pending_permission: bool,
    pending_question_at_ms: Option<u64>,
    latest_failure_at_ms: Option<u64>,
) -> bool {
    if has_pending_permission {
        return true;
    }
    if let Some(question_at) = pending_question_at_ms
        && snoozed_at.is_none_or(|at| question_at > at)
    {
        return true;
    }
    if let Some(failed_at) = latest_failure_at_ms
        && snoozed_at.is_none_or(|at| failed_at > at)
    {
        return true;
    }
    false
}

/// Earliest timer deadline (Unix ms) among snoozed chats, or `None` when none has a timed wake.
pub(crate) fn next_wake_deadline_ms(states: impl IntoIterator<Item = SnoozeState>) -> Option<u64> {
    states
        .into_iter()
        .filter_map(|state| match state {
            SnoozeState::Active { until: SnoozeUntil::AtMs(ms), .. } => Some(ms),
            SnoozeState::Expired { until_ms } => Some(until_ms),
            SnoozeState::None | SnoozeState::Active { until: SnoozeUntil::UntilNeeded, .. } => None,
        })
        .min()
}

impl Hub {
    /// Snooze `session` until `until`. Clears any prior woke/archived/settled markers and re-arms
    /// the daemon's one-shot wake timer.
    pub(crate) fn snooze(&self, session: &Session, until: SnoozeUntil) -> Result<bool, RpcError> {
        let now = now_ms();
        let value = until.to_tag_value();
        let changed = self.update_tags_answered(
            session,
            |m| {
                let already = m
                    .tags
                    .get(SNOOZED_UNTIL_TAG)
                    .is_some_and(|t| t.value == value && t.expires_at.is_none())
                    && !m.tags.contains_key(ARCHIVED_TAG)
                    && !m.tags.contains_key(SETTLED_TAG)
                    && !m.tags.contains_key(SNOOZE_WOKE_AT_TAG);
                if already {
                    return None;
                }
                let mut set = serde_json::Map::new();
                set.insert(SNOOZED_UNTIL_TAG.into(), Value::String(value.clone()));
                set.insert(SNOOZED_AT_TAG.into(), Value::String(now.to_string()));
                let remove = vec![
                    SNOOZE_WOKE_AT_TAG.to_owned(),
                    ARCHIVED_TAG.to_owned(),
                    ARCHIVED_BY_TAG.to_owned(),
                    SETTLED_TAG.to_owned(),
                ];
                Some((set, remove))
            },
            None,
        )?;
        if changed {
            SNOOZE_WAKE.notify_one();
            tracing::info!(session = %session.id, until = %value, "chat snoozed");
        }
        Ok(changed)
    }

    /// Wake a snoozed chat. When `mark_unread` is true (timer expiry or agent needed the user),
    /// stamps [`SNOOZE_WOKE_AT_TAG`] and marks the chat unread so it returns with an unread dot.
    pub(crate) fn unsnooze(&self, session: &Session, mark_unread: bool) -> Result<bool, RpcError> {
        let now = now_ms();
        let changed = self.update_tags_answered(
            session,
            |m| {
                let has_snooze = m.tags.contains_key(SNOOZED_UNTIL_TAG)
                    || m.tags.contains_key(SNOOZED_AT_TAG)
                    || (!mark_unread && m.tags.contains_key(SNOOZE_WOKE_AT_TAG));
                if !has_snooze {
                    return None;
                }
                let mut set = serde_json::Map::new();
                let mut remove = vec![SNOOZED_UNTIL_TAG.to_owned(), SNOOZED_AT_TAG.to_owned()];
                if mark_unread {
                    set.insert(SNOOZE_WOKE_AT_TAG.into(), Value::String(now.to_string()));
                } else {
                    remove.push(SNOOZE_WOKE_AT_TAG.to_owned());
                }
                Some((set, remove))
            },
            None,
        )?;
        if changed {
            if mark_unread {
                self.mark_unread(session);
            }
            SNOOZE_WAKE.notify_one();
            tracing::info!(session = %session.id, unread = mark_unread, "chat woke from snooze");
        }
        Ok(changed)
    }

    /// An agent asked for permission, asked a new question, or hit a fresh failure: wake if
    /// snoozed and mark unread so the chat immediately resurfaces in active lists.
    pub(crate) fn wake_snoozed_on_agent_needs_user(&self, session: &Session) {
        let now = now_ms();
        let should_wake = session.read_meta(|m| match state_of(m, now) {
            SnoozeState::Active { snoozed_at, .. } => {
                should_wake_for_agent_need(snoozed_at, true, None, None)
            }
            SnoozeState::Expired { .. } => true,
            SnoozeState::None => false,
        });
        if !should_wake {
            return;
        }
        if let Err(e) = self.unsnooze(session, true) {
            tracing::warn!(session = %session.id, error = ?e, "snooze wake-on-need not saved");
        }
    }

    /// The person sent a prompt to a snoozed chat: wake it cleanly without stamping a woke badge.
    pub(crate) fn wake_snoozed_on_person_prompt(&self, session: &Session) {
        let snoozed = session.read_meta(|m| {
            m.tags.contains_key(SNOOZED_UNTIL_TAG) || m.tags.contains_key(SNOOZE_WOKE_AT_TAG)
        });
        if !snoozed {
            return;
        }
        if let Err(e) = self.unsnooze(session, false) {
            tracing::warn!(session = %session.id, error = ?e, "snooze clear on prompt not saved");
        }
    }

    /// The person saw/read the chat: drop the `snoozeWokeAt` badge tag if present.
    pub(crate) fn clear_snooze_woke_on_seen(&self, session: &Session) {
        let has_woke = session.read_meta(|m| m.tags.contains_key(SNOOZE_WOKE_AT_TAG));
        if !has_woke {
            return;
        }
        let _ = self.update_tags_answered(
            session,
            |m| {
                m.tags
                    .contains_key(SNOOZE_WOKE_AT_TAG)
                    .then(|| (serde_json::Map::new(), vec![SNOOZE_WOKE_AT_TAG.to_owned()]))
            },
            None,
        );
    }

    /// Wakes every live chat whose snooze deadline has passed by `now_ms`, marking each unread,
    /// and returns the earliest remaining timed deadline (Unix ms) if any.
    pub(crate) fn wake_due_snoozes_pass(&self, now_ms: u64) -> Option<u64> {
        let mut active_states = Vec::new();
        for session in self.live_session_handles() {
            let state = session.read_meta(|m| state_of(m, now_ms));
            match state {
                SnoozeState::Expired { .. } => {
                    if let Err(e) = self.unsnooze(&session, true) {
                        tracing::warn!(session = %session.id, error = ?e, "snooze expiry wake failed");
                    }
                }
                other => active_states.push(other),
            }
        }
        next_wake_deadline_ms(active_states)
    }

    /// Spawns the background auto-settle and snooze-wake loops supervised under `hub.fatal`.
    pub fn spawn_triage_loops(hub: &std::sync::Arc<Self>) {
        let weak = std::sync::Arc::downgrade(hub);
        {
            let weak = weak.clone();
            crate::supervise::restarting("auto-settle", &hub.fatal, move || {
                Hub::auto_settle_loop(weak.clone())
            });
        }
        crate::supervise::restarting("snooze-wake", &hub.fatal, move || {
            Hub::snooze_wake_loop(weak.clone())
        });
    }

    /// Event-driven one-shot wake timer for timed snoozes (0% idle CPU when none is scheduled).
    pub async fn snooze_wake_loop(hub: std::sync::Weak<Hub>) {
        loop {
            let Some(h) = hub.upgrade() else { return };
            if h.shutting_down() {
                return;
            }
            let now = now_ms();
            let next = h.wake_due_snoozes_pass(now);
            drop(h);
            match next {
                None => {
                    SNOOZE_WAKE.notified().await;
                }
                Some(deadline) => {
                    let wait_ms = deadline.saturating_sub(now_ms()).max(50);
                    let wait = std::time::Duration::from_millis(wait_ms);
                    tokio::select! {
                        _ = tokio::time::sleep(wait) => {}
                        _ = SNOOZE_WAKE.notified() => {}
                    }
                }
            }
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "snooze_tests.rs"]
mod tests;
