//! Part of `Hub` (under `hub/idle.rs`). Lossless RSS-triggered hibernation and turn-boundary
//! recycling for bloated Antigravity (`agy acp`) harness processes (`antigravity_memory.rs`).
//!
//! `GOMEMLIMIT` is a soft cap, so retained heap or native memory in a long-lived `agy acp`
//! process can still grow across turns. When a session's `agy acp` process exceeds the RSS recycle
//! threshold at turn end and has a saved `agent_session_id` (so ACP `session/load` resumes the
//! conversation losslessly), that session is armed for RSS recycle:
//!
//! - The idle reaper shortens its quiet window to `QUIET_RESPAWN` (30 s) instead of keeping a
//!   bloated process warm for 10 min (`SLOW_RESUME_IDLE`) or 30 min (`adaptive-v1 LONG`), while
//!   enforcing every idle safety gate (no running turn, no queued prompt, no pending permission or
//!   question, no active subagents or background tasks, and a clear process census).
//! - If back-to-back prompts keep arriving before the 30 s idle window expires, `turns.rs`
//!   recycles the bloated process right before the next prompt via `end_quiet_stale` (again under
//!   every quietness gate and census) so the next turn starts on a fresh `agy acp` process.
//! - If Go's background scavenger already reclaimed the process back below threshold by the time
//!   the recycle runs, the mark clears and the warm process is kept.

use super::super::*;
use std::collections::{HashMap, HashSet};
use std::sync::{OnceLock, Weak};
use tokio::sync::Notify;

#[cfg(test)]
type RssProbeFn = Arc<dyn Fn(u32) -> Option<u64> + Send + Sync>;

struct HubEntry {
    owner: Weak<Notify>,
    armed: HashSet<String>,
    #[cfg(test)]
    rss_probe: Option<RssProbeFn>,
    #[cfg(test)]
    threshold_override: Option<Option<u64>>,
}

impl HubEntry {
    fn new(wake: &Arc<Notify>) -> Self {
        Self {
            owner: Arc::downgrade(wake),
            armed: HashSet::new(),
            #[cfg(test)]
            rss_probe: None,
            #[cfg(test)]
            threshold_override: None,
        }
    }

    fn matches(&self, wake: &Arc<Notify>) -> bool {
        self.owner.strong_count() > 0 && Weak::ptr_eq(&self.owner, &Arc::downgrade(wake))
    }
}

fn registry() -> &'static StdMutex<HashMap<usize, HubEntry>> {
    static STATE: OnceLock<StdMutex<HashMap<usize, HubEntry>>> = OnceLock::new();
    STATE.get_or_init(|| StdMutex::new(HashMap::new()))
}

fn hub_key(hub: &Hub) -> usize {
    Arc::as_ptr(&hub.idle_wake) as usize
}

fn with_entry<R>(hub: &Hub, f: impl FnOnce(Option<&HubEntry>) -> R) -> R {
    let map = registry().lock().unwrap_or_else(|e| e.into_inner());
    let entry = map.get(&hub_key(hub)).filter(|e| e.matches(&hub.idle_wake));
    f(entry)
}

fn with_entry_mut<R>(hub: &Hub, f: impl FnOnce(&mut HubEntry) -> R) -> R {
    let mut map = registry().lock().unwrap_or_else(|e| e.into_inner());
    map.retain(|_, e| e.owner.strong_count() > 0);
    let key = hub_key(hub);
    let entry = match map.entry(key) {
        std::collections::hash_map::Entry::Occupied(mut o) => {
            if !o.get().matches(&hub.idle_wake) {
                o.insert(HubEntry::new(&hub.idle_wake));
            }
            o.into_mut()
        }
        std::collections::hash_map::Entry::Vacant(v) => v.insert(HubEntry::new(&hub.idle_wake)),
    };
    f(entry)
}

/// Log cause for a hibernation in `hub/idle.rs`.
pub(in crate::hub) fn idle_exit_cause(
    pressed: bool,
    moving: bool,
    quiet: bool,
    rss_recycle: bool,
) -> &'static str {
    if pressed {
        "pool-pressure"
    } else if rss_recycle && !moving {
        "rss-recycle"
    } else if !moving {
        "idle"
    } else if quiet {
        "restart-when-quiet"
    } else {
        "host-level"
    }
}

impl Hub {
    /// Whether `session` is currently armed for lossless Antigravity RSS recycling.
    pub(in crate::hub) fn rss_recycle_armed(&self, session: &Session) -> bool {
        with_entry(self, |entry| entry.is_some_and(|e| e.armed.contains(&session.id)))
    }

    /// Clears any pending Antigravity RSS recycle mark on `session` (called on child exit/start).
    pub(in crate::hub) fn clear_rss_recycle(&self, session: &Session) -> bool {
        let mut map = registry().lock().unwrap_or_else(|e| e.into_inner());
        let Some(entry) = map.get_mut(&hub_key(self)).filter(|e| e.matches(&self.idle_wake)) else {
            return false;
        };
        entry.armed.remove(&session.id)
    }

    /// Active Antigravity RSS recycle threshold in bytes, or `None` when disabled.
    pub(in crate::hub) fn antigravity_rss_recycle_bytes(&self) -> Option<u64> {
        #[cfg(test)]
        if let Some(over) = with_entry(self, |entry| entry.and_then(|e| e.threshold_override)) {
            return over;
        }
        crate::antigravity_memory::current_rss_recycle_threshold_bytes()
    }

    /// Current RSS in bytes of `child`'s harness process (`agy acp`), without spawning `ps`.
    pub(in crate::hub) fn harness_rss_bytes(&self, child: &ChildAgent) -> Option<u64> {
        let pid = child.host_record().and_then(|r| r.harness_pid).or(child.pid)?;
        #[cfg(test)]
        if let Some(probe) = with_entry(self, |entry| entry.and_then(|e| e.rss_probe.clone())) {
            return probe(pid);
        }
        crate::antigravity_memory::process_rss_bytes(pid)
    }

    /// Returns `(pid, rss_bytes, threshold_bytes)` when `session` is a resumable Antigravity chat
    /// whose live harness process RSS is at or above the recycle threshold.
    pub(in crate::hub) fn antigravity_rss_over_threshold(
        &self,
        session: &Session,
        child: &ChildAgent,
    ) -> Option<(u32, u64, u64)> {
        let threshold = self.antigravity_rss_recycle_bytes()?;
        let eligible_meta = session.read_meta(|m| {
            m.agent_session_id.is_some()
                && crate::antigravity_memory::is_antigravity_session_meta(m)
        });
        if !eligible_meta {
            return None;
        }
        let pid = child.host_record().and_then(|r| r.harness_pid).or(child.pid)?;
        let rss = self.harness_rss_bytes(child)?;
        (rss >= threshold).then_some((pid, rss, threshold))
    }

    /// Turn-end check (`hub/turns/finish.rs`): arms RSS recycle and wakes the idle reaper when an
    /// Antigravity harness exceeds the RSS threshold, or clears it if Go's GC already reclaimed
    /// memory back below threshold.
    pub(in crate::hub) fn check_antigravity_rss_recycle(
        self: &Arc<Self>,
        session: &Session,
        child: &ChildAgent,
    ) {
        if !session.read_meta(crate::antigravity_memory::is_antigravity_session_meta) {
            return;
        }
        if let Some((pid, rss, threshold)) = self.antigravity_rss_over_threshold(session, child) {
            let newly_armed = with_entry_mut(self, |e| e.armed.insert(session.id.clone()));
            if newly_armed {
                tracing::info!(
                    session = %session.id,
                    pid,
                    rss_mb = rss >> 20,
                    threshold_mb = threshold >> 20,
                    "antigravity harness RSS over recycle threshold; will hibernate when quiet to resume fresh"
                );
            }
            self.wake_idle_reaper();
        } else if self.clear_rss_recycle(session) {
            tracing::debug!(
                session = %session.id,
                "antigravity harness RSS returned below recycle threshold; cleared pending recycle"
            );
        }
    }

    /// Re-verifies an armed RSS recycle inside `idle_exit`. Returns:
    /// - `Some(true)` if still over threshold and should hibernate as `rss-recycle`.
    /// - `Some(false)` if not an RSS recycle (or RSS dropped, yet the normal idle period is due).
    /// - `None` if RSS dropped below threshold before the normal idle period elapsed (stay warm).
    pub(in crate::hub) fn check_idle_rss_recycle(
        &self,
        session: &Session,
        child: &ChildAgent,
        moving: bool,
        now: u64,
    ) -> Option<bool> {
        if moving || !self.rss_recycle_armed(session) {
            return Some(false);
        }
        if self.antigravity_rss_over_threshold(session, child).is_some() {
            return Some(true);
        }
        self.clear_rss_recycle(session);
        let base_idle = (*self.idle_child.lock().unwrap_or_else(|e| e.into_inner()))?;
        let normal = self.idle_period_for(session, base_idle).as_nanos() as u64;
        if session.last_active.load(Ordering::Relaxed).saturating_add(normal) > now {
            return None;
        }
        Some(false)
    }

    /// Returns the quiet-restart cause (`"prompt-restart"` or `"rss-recycle-prompt"`) if a prompt
    /// arriving while idle should recycle the harness at this turn boundary (`hub/turns.rs`).
    pub(in crate::hub) async fn quiet_prompt_restart_cause(
        &self,
        session: &Session,
        idle_turn: bool,
    ) -> Option<&'static str> {
        if !idle_turn || session.respawn_required.load(Ordering::SeqCst) {
            return None;
        }
        if session.respawn_when_quiet.load(Ordering::SeqCst) {
            return Some("prompt-restart");
        }
        if !self.rss_recycle_armed(session) {
            return None;
        }
        let child = session.child.lock().await.clone();
        let Some(child) = child else {
            self.clear_rss_recycle(session);
            return None;
        };
        if self.antigravity_rss_over_threshold(session, &child).is_some() {
            Some("rss-recycle-prompt")
        } else {
            self.clear_rss_recycle(session);
            None
        }
    }

    #[cfg(test)]
    pub(in crate::hub) fn set_rss_probe(
        &self,
        probe: impl Fn(u32) -> Option<u64> + Send + Sync + 'static,
    ) {
        with_entry_mut(self, |e| e.rss_probe = Some(Arc::new(probe)));
    }

    #[cfg(test)]
    pub(in crate::hub) fn set_antigravity_rss_threshold(&self, threshold: Option<u64>) {
        with_entry_mut(self, |e| e.threshold_override = Some(threshold));
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "antigravity_rss_tests.rs"]
mod tests;
