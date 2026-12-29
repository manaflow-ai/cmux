//! Part of `Hub`; see `hub/mod.rs`. The idle period bounded by a chat's next known event (RFD
//! 0177, "Suspend, hibernate, and cpuidle states and governors").
//!
//! A fixed idle period (`idle.rs`, 2 min) hibernated chats that were woken again minutes later: on
//! one lane VM 68 of 190 wakes came within 5 min of the hibernation. A replay of 797 idle gaps from
//! that VM's chat logs (2026-11-22 to 11-25) found that a chat's earlier gaps do not predict its
//! next one (a governor on that history, as Linux's teo does, left churn at 50%), but its next
//! known event does, as Linux's menu governor bounds an idle period by the next timer. Of the
//! wakes after gaps over 2 min, 149 were the chat's own background task ending, 55 a scheduled
//! continuation and 10 a person. So:
//!
//! - A chat with a daemon-owned background task that will bring its end to the chat
//!   (`bg_notify.rs`) stays up at least [`BG_TASK_IDLE`]: the task's notice is likely to come
//!   before a new harness would have paid off.
//! - A chat whose cut turn's continuation (`auto_resume.rs`) waits longer than [`FAR_RESUME`]
//!   sleeps after [`FAR_RESUME_IDLE`]: the continuation's prompt starts it again when due, and
//!   the harness would idle until then. One due sooner keeps it awake, as before.
//! - Anything else keeps the configured period. Pool pressure and host moves still win
//!   (`host_level.rs` `idle_period`).
//!
//! In the replay, against a fixed 2 min this cut wakes 41% (276 to 163) and wakes within 5 min of
//! hibernating 64% (135 to 48), for about 7 more idle harness-hours over 2.5 days on one VM.
//!
//! Each wake also logs what woke it ([`prompt_wake_cause`]): the `woke` line's `cause` names the
//! prompt's sender kind instead of a bare `prompt`, so production can check the replay.

use super::*;

/// The least idle period of a chat whose background task will bring its end to the chat.
pub(super) const BG_TASK_IDLE: std::time::Duration = std::time::Duration::from_secs(420);

/// A resume/wake duration (ms) at or above which 2-minute hibernation causes noticeable cold-start
/// stalls on every follow-up turn (e.g. large ACP sessions reloading 5–23 s on `session/resume`).
pub(super) const SLOW_RESUME_THRESHOLD_MS: u64 = 2_000;

/// The least idle period of a chat whose last resume/wake took at least
/// [`SLOW_RESUME_THRESHOLD_MS`] (or whose harness family is a known slow cold-starter like
/// `antigravity` or `codex`): 10 minutes warm before hibernating again.
pub(super) const SLOW_RESUME_IDLE: std::time::Duration = std::time::Duration::from_secs(10 * 60);

/// The least idle period of a chat holding a warm prompt cache (`cacheExpiresAt > now`): 5 minutes,
/// matching the 5-minute ephemeral KV-cache floor so short idle gaps do not tear down a warm
/// harness and trigger cold cache rewrites on wake.
pub(super) const WARM_CACHE_IDLE: std::time::Duration = std::time::Duration::from_secs(5 * 60);

/// A continuation due further away than this lets its chat sleep (`Hub::continuation_waits_far`).
pub(super) const FAR_RESUME: std::time::Duration = std::time::Duration::from_secs(420);

/// The idle period of a chat whose continuation is due further away than [`FAR_RESUME`].
pub(super) const FAR_RESUME_IDLE: std::time::Duration = std::time::Duration::from_secs(30);

/// A chat's next known event, as far as its idle period cares.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum NextEvent {
    /// A background task runs that will bring its end to the chat.
    BgTask,
    /// Its latest resume/wake took at least [`SLOW_RESUME_THRESHOLD_MS`], or its harness is a
    /// known slow cold-starter (`antigravity`, `codex`) with completed turns.
    SlowResume,
    /// Its prompt cache is still warm (`cacheExpiresAt > now`), so keep it up at least through
    /// [`WARM_CACHE_IDLE`].
    WarmCache,
    /// Its continuation waits until further away than [`FAR_RESUME`].
    FarResume,
    /// Nothing known.
    Unknown,
}

/// The idle period for `next`, from the configured `idle`.
pub(super) fn period_for(next: NextEvent, idle: std::time::Duration) -> std::time::Duration {
    match next {
        NextEvent::BgTask => idle.max(BG_TASK_IDLE),
        NextEvent::SlowResume => {
            if idle < FAR_RESUME_IDLE {
                idle
            } else {
                idle.max(SLOW_RESUME_IDLE)
            }
        }
        NextEvent::WarmCache => {
            if idle < FAR_RESUME_IDLE {
                idle
            } else {
                idle.max(WARM_CACHE_IDLE)
            }
        }
        NextEvent::FarResume => idle.min(FAR_RESUME_IDLE),
        NextEvent::Unknown => idle,
    }
}

/// Whether `meta` belongs to a harness family with multi-second cold-start/resume latencies
/// (`antigravity` p50 ~2.0s / p90 ~5.8s; `codex` p50 ~1.3s / p90 ~3.1s) and has already run at
/// least one turn (so untouched blank drafts still hibernate at the normal period).
pub(super) fn is_slow_cold_start_harness(meta: &crate::store::SessionMeta) -> bool {
    if meta.turn_count == 0 {
        return false;
    }
    let family = meta.family.as_deref().unwrap_or("");
    let harness = meta.harness.as_str();
    let matches_slow = |s: &str| {
        let low = s.to_ascii_lowercase();
        low == "antigravity"
            || low.starts_with("antigravity-")
            || low == "codex"
            || low.starts_with("codex-")
    };
    matches_slow(family) || matches_slow(harness)
}

/// Whether `meta` explicitly reports an active prompt cache (`usage._meta.acpmux.cacheExpiresAt`)
/// whose expiry is still in the future at `now_ms`. Intentionally avoids the
/// `lastTurn.endedAt + 5m` fallback in `cold_wake::cache_expires_at` so harnesses without
/// prompt-cache telemetry hibernate normally.
pub(super) fn has_warm_cache(meta: &crate::store::SessionMeta, now_ms: u64) -> bool {
    meta.usage
        .as_ref()
        .filter(|u| u.as_str().contains("cacheExpiresAt"))
        .and_then(|u| {
            u.to_value().pointer("/_meta/acpmux/cacheExpiresAt").and_then(serde_json::Value::as_u64)
        })
        .is_some_and(|expires| expires > now_ms)
}

/// What a prompt's start wakes its chat for, logged as the `woke` line's `cause`: `person` for the
/// person's own turn, else its provenance's kind (`prompt_provenance.rs`), `prompt` when it names
/// none this knows. A resent peer message (`waited`) is `outbox`.
pub(super) fn prompt_wake_cause(person: bool, provenance: Option<&Value>) -> &'static str {
    if person {
        return "person";
    }
    let Some(p) = provenance else { return "prompt" };
    if p.get("bgTaskId").is_some() {
        return "bg-notice";
    }
    // A peer's message the outbox held and sent again once the link came back.
    if crate::prompt_provenance::waited(provenance) {
        return "outbox";
    }
    match p.get("kind").and_then(Value::as_str) {
        Some("auto_resume") => "auto_resume",
        Some("rate_limit_parked") => "rate-hold",
        Some("notice") => "notice",
        Some("trigger") => "trigger",
        Some(
            "agent_message" | "session_message" | "subsession_message" | "task_result"
            | "offer_result" | "lane_report" | "agent_digest",
        ) => "agent-msg",
        Some("unverified") => "unverified",
        _ => "prompt",
    }
}

impl Hub {
    /// `session`'s next known event ([`NextEvent`]).
    pub(super) fn next_event(&self, session: &Session) -> NextEvent {
        if self.continuation_waits_far(session, FAR_RESUME) {
            return NextEvent::FarResume;
        }
        let slow_measured =
            session.idle_rhythm.lock().unwrap_or_else(|e| e.into_inner()).last_resume_ms()
                >= SLOW_RESUME_THRESHOLD_MS;
        let (slow_harness, warm_cache) = session.read_meta(|m| {
            (is_slow_cold_start_harness(m), has_warm_cache(m, crate::store::now_ms()))
        });
        if slow_measured || slow_harness {
            NextEvent::SlowResume
        } else if self.bg_notifying_count(session) > 0 {
            NextEvent::BgTask
        } else if warm_cache {
            NextEvent::WarmCache
        } else {
            NextEvent::Unknown
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "idle_governor_tests.rs"]
mod tests;
