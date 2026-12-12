//! Part of `Hub`; see `hub/mod.rs`. One state per chat plus its wait channel: what it waits on,
//! who stopped it and until when (RFD 0177 section 13, "Process states and `wchan`").
//!
//! `ps` shows a process's state and `wchan`, the kernel function it sleeps in. acpmux statuses
//! (ready, idle, working, hibernated) say what a chat does but not why: "idle" hides "held by
//! the person", "continues at 14:00Z" and "waits on its background task". [`derive`] reads the
//! facts acpmux already holds, first match wins, and names the one that holds the chat now:
//!
//! | `state` | `on` | from |
//! |---|---|---|
//! | `running` | `turn` | a turn runs |
//! | `waiting` | `permission` | it asks the person |
//! | `held` | `person-hold`, `taken-over`, `rate-limit`, `rate-parked` | `protected_hold.rs`, `agent_hold.rs`, `rate_hold.rs` |
//! | `sleeping` | `continuation` (`until`) | `auto_resume.rs` |
//! | `waiting` | `run-slot` | `subsession_runs.rs` |
//! | `waiting` | `bg-task` (`count`) | `bg_tasks.rs` |
//! | `hibernated` | `prompt` (`since`) | `idle.rs` |
//! | `idle` / `ready` | `prompt` | nothing known |
//!
//! Read-only and off by default: a session row carries `waitChannel` only when the daemon runs
//! with `ACPMUX_WAIT_CHANNEL=1`. The GUI's rendering comes after, as a gallery PR, default-off.

use super::*;

/// The environment switch that adds `waitChannel` to session rows.
pub(crate) const ENV: &str = "ACPMUX_WAIT_CHANNEL";

/// Whether session rows carry `waitChannel` (read once per daemon).
pub(super) fn enabled() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| super::cold_wake::env_flag(std::env::var(ENV).ok().as_deref()) == Some(true))
}

/// What [`derive`] reads: the facts acpmux holds about one chat.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(super) struct Facts {
    pub status: Option<SessionStatus>,
    pub person_hold: bool,
    pub taken_over: bool,
    pub rate_limited_until: Option<u64>,
    pub rate_parked_since: Option<u64>,
    /// When its cut turn's continuation is due (Unix ms).
    pub continuation_at: Option<u64>,
    pub waits_for_slot: bool,
    /// Its running background tasks that bring their end to the chat.
    pub bg_tasks: usize,
    /// Since when it is hibernated (Unix ms).
    pub hibernated_since: Option<u64>,
}

/// One state and what it waits on.
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct WaitChannel {
    pub state: &'static str,
    pub on: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub until: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub since: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub count: Option<usize>,
}

fn wc(state: &'static str, on: &'static str) -> WaitChannel {
    WaitChannel { state, on, until: None, since: None, count: None }
}

/// The chat's state and wait channel from `f` (module docs: first match wins).
pub(super) fn derive(f: &Facts) -> WaitChannel {
    match f.status {
        Some(SessionStatus::Closed) => return wc("closed", "none"),
        Some(SessionStatus::Running) => return wc("running", "turn"),
        Some(SessionStatus::Waiting) => return wc("waiting", "permission"),
        _ => {}
    }
    if f.person_hold {
        return wc("held", "person-hold");
    }
    if f.taken_over {
        return wc("held", "taken-over");
    }
    if let Some(since) = f.rate_parked_since {
        return WaitChannel { since: Some(since), ..wc("held", "rate-parked") };
    }
    if let Some(until) = f.rate_limited_until {
        return WaitChannel { until: Some(until), ..wc("held", "rate-limit") };
    }
    if let Some(until) = f.continuation_at {
        return WaitChannel { until: Some(until), ..wc("sleeping", "continuation") };
    }
    if f.waits_for_slot {
        return wc("waiting", "run-slot");
    }
    if f.bg_tasks > 0 {
        return WaitChannel { count: Some(f.bg_tasks), ..wc("waiting", "bg-task") };
    }
    if let Some(since) = f.hibernated_since {
        return WaitChannel { since: Some(since), ..wc("hibernated", "prompt") };
    }
    match f.status {
        Some(SessionStatus::Ready) => wc("ready", "prompt"),
        Some(SessionStatus::Disconnected) => wc("disconnected", "prompt"),
        _ => wc("idle", "prompt"),
    }
}

impl Hub {
    /// `session`'s `waitChannel` for its row, `None` unless [`enabled`].
    pub(super) fn wait_channel_row(&self, session: &Session, m: &SessionMeta) -> Option<Value> {
        if !enabled() {
            return None;
        }
        let hibernated = session.hibernated_at.load(Ordering::Relaxed) != 0;
        let facts = Facts {
            status: Some(m.status),
            person_hold: self.person_hold(session).is_some(),
            taken_over: Self::agent_held(session),
            rate_limited_until: session.rate_hold.until(),
            rate_parked_since: session.rate_hold.parked(),
            continuation_at: self.continuation_due_at(session),
            waits_for_slot: self.waits_for_slot(m),
            bg_tasks: self.bg_notifying_count(session),
            hibernated_since: hibernated.then_some(m.hibernated_ms).filter(|ms| *ms != 0),
        };
        serde_json::to_value(derive(&facts)).ok()
    }
}

#[cfg(test)]
#[path = "wait_channel_tests.rs"]
mod tests;
