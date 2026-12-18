//! Part of `Hub` (under `steer_end.rs`). Buffers mid-turn person steers in acpmux for steering
//! ACP agents that lack native `_acpmux/steer_withdraw` (`Antigravity ACP Server`, `OpenCode`)
//! while the running turn is in an active step (tool call in flight, model thinking, or awaiting
//! its first reply).
//!
//! While a steer waits here (before `session/prompt` is written to the agent):
//! - `_acpmux/queue_edit { op: "withdraw" }` (the X cancel-and-edit button) removes it cleanly,
//!   appends `steer_withdrawn`, and returns `ok: true` so the prompt never reaches the agent and
//!   returns to the composer.
//! - `_acpmux/queue_edit { op: "send_now" }` releases this steer (and any earlier held steers)
//!   immediately into the running turn.
//! - When the current step yields (all open tools finish, or assistant text arrives with no tool
//!   in flight) or the turn ends, held steers flush automatically in FIFO order.

use super::super::*;
use std::collections::HashMap;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{LazyLock, Mutex as StdMutex};
use tokio::sync::oneshot;

/// Outcome delivered to a steer parked in [`HELD`].
pub(in crate::hub) enum HeldAction {
    /// Withdrawn before reaching the agent (`_acpmux/queue_edit` `withdraw`). The sender is
    /// signaled once `steer_now` cleanup and `steer_withdrawn` are recorded.
    Withdraw(oneshot::Sender<()>),
    /// Promoted via `Send now` (`_acpmux/queue_edit` `send_now`): write to the agent now.
    SendNow,
    /// The running step yielded (tool finished or text began): write to the agent now.
    Flush,
    /// The running turn ended normally: fall back to running the prompt as the next turn.
    TurnEnded,
    /// The running turn was stopped: settle cancelled without writing to the agent.
    Stopped,
}

/// Non-withdraw wake reasons broadcast to all held steers of a session or turn.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(in crate::hub) enum FlushReason {
    Flush,
    TurnEnded,
    Stopped,
}

impl FlushReason {
    fn into_action(self) -> HeldAction {
        match self {
            Self::Flush => HeldAction::Flush,
            Self::TurnEnded => HeldAction::TurnEnded,
            Self::Stopped => HeldAction::Stopped,
        }
    }
}

struct HeldEntry {
    turn_id: String,
    prompt_id: String,
    wake: oneshot::Sender<HeldAction>,
}

/// Parked steers per session id, in FIFO arrival order. Kept beside `Session` so `session.rs`
/// stays within its size budget (same pattern as `HANDOFFS` in `steer_end.rs`).
static HELD: LazyLock<StdMutex<HashMap<String, Vec<HeldEntry>>>> = LazyLock::new(Default::default);

/// Total parked steers across all sessions: a single relaxed atomic load keeps the inbound
/// hot path (`activity.rs`, `turns/finish.rs`, `cancel.rs`) lock-free when nothing is held.
static HELD_COUNT: AtomicUsize = AtomicUsize::new(0);

/// Removes a parked steer on drop if its task exits without being woken through [`HELD`].
pub(in crate::hub) struct HeldGuard {
    session_id: String,
    prompt_id: String,
    armed: bool,
}

impl HeldGuard {
    pub(in crate::hub) fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for HeldGuard {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        let mut all = HELD.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut removed = false;
        if let Some(entries) = all.get_mut(&self.session_id) {
            if let Some(pos) = entries.iter().position(|e| e.prompt_id == self.prompt_id) {
                entries.remove(pos);
                removed = true;
            }
            if entries.is_empty() {
                all.remove(&self.session_id);
            }
        }
        if removed {
            HELD_COUNT.fetch_sub(1, Ordering::Relaxed);
        }
    }
}

/// Fast lock-free check for whether any steer is currently parked.
pub(in crate::hub) fn has_held_steers() -> bool {
    HELD_COUNT.load(Ordering::Relaxed) > 0
}

/// Whether unread mid-turn steers on `session` can be withdrawn back into the composer
/// (`SessionSummary::steer_withdraw`): Claude Code via its adapter (`cancel_async_message`),
/// and steering ACP agents whose steers acpmux buffers during an active step
/// (`Antigravity ACP Server`, `OpenCode`).
pub(super) fn supports_steer_withdraw_for(
    steering: bool,
    backgrounds_work: bool,
    agent_info: Option<&Value>,
) -> bool {
    backgrounds_work || (steering && super::steers_unadvertised(agent_info))
}

pub(in crate::hub) fn supports_steer_withdraw(session: &Session) -> bool {
    let steering = session.steering.load(Ordering::SeqCst);
    let backgrounds_work = session.backgrounds_work.load(Ordering::SeqCst);
    session.read_meta(|m| {
        supports_steer_withdraw_for(steering, backgrounds_work, m.agent_info.as_ref())
    })
}

/// Whether turn `turn_id` is in an active step where an unadvertised steering agent cannot act on
/// a new steer yet (or the model has not started its answer yet), so holding it in acpmux keeps
/// X cancel-and-edit and Send now genuinely operable.
pub(in crate::hub) fn turn_step_busy(session: &Session, turn_id: &str) -> bool {
    session.turn.lock().unwrap_or_else(|e| e.into_inner()).as_ref().is_some_and(|t| {
        t.turn_id == turn_id && (t.doing.tool_in_flight() || t.doing.thinking || !t.doing.answered)
    })
}

/// Whether `Hub::steer_turn` should park this steer in acpmux before writing `session/prompt`.
pub(in crate::hub) fn should_hold(
    session: &Session,
    child: &ChildAgent,
    turn_id: &str,
    step_now: bool,
    persons_words: bool,
) -> bool {
    !step_now
        && persons_words
        && child.translator.is_none()
        && session.read_meta(|m| super::steers_unadvertised(m.agent_info.as_ref()))
        && turn_step_busy(session, turn_id)
}

/// Parks steer `prompt_id` on `session_id`/`turn_id`. Caller must re-check `turn_step_busy`
/// and `session.cancels` immediately after parking to close any race with a concurrent update.
pub(in crate::hub) fn park(
    session_id: &str,
    turn_id: &str,
    prompt_id: &str,
) -> (oneshot::Receiver<HeldAction>, HeldGuard) {
    let (tx, rx) = oneshot::channel();
    {
        let mut all = HELD.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        all.entry(session_id.to_owned()).or_default().push(HeldEntry {
            turn_id: turn_id.to_owned(),
            prompt_id: prompt_id.to_owned(),
            wake: tx,
        });
        HELD_COUNT.fetch_add(1, Ordering::Relaxed);
    }
    (
        rx,
        HeldGuard {
            session_id: session_id.to_owned(),
            prompt_id: prompt_id.to_owned(),
            armed: true,
        },
    )
}

/// Withdraws a parked steer before it reaches the agent and waits for its `steer_withdrawn`
/// record to land. Returns `false` when the steer is not parked here (already written or unknown).
pub(in crate::hub) async fn withdraw_held_steer(session_id: &str, prompt_id: &str) -> bool {
    if !has_held_steers() {
        return false;
    }
    let entry = {
        let mut all = HELD.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let entry = all.get_mut(session_id).and_then(|entries| {
            let pos = entries.iter().position(|e| e.prompt_id == prompt_id)?;
            Some(entries.remove(pos))
        });
        if all.get(session_id).is_some_and(Vec::is_empty) {
            all.remove(session_id);
        }
        if entry.is_some() {
            HELD_COUNT.fetch_sub(1, Ordering::Relaxed);
        }
        entry
    };
    let Some(entry) = entry else {
        return false;
    };
    let (done_tx, done_rx) = oneshot::channel();
    if entry.wake.send(HeldAction::Withdraw(done_tx)).is_err() {
        return false;
    }
    let _ = done_rx.await;
    true
}

/// Releases `prompt_id` and every earlier parked steer of `session_id` in FIFO order for
/// `Send now`. Returns `true` if `prompt_id` was parked and woken.
pub(in crate::hub) fn release_held_steers_through(session_id: &str, prompt_id: &str) -> bool {
    if !has_held_steers() {
        return false;
    }
    let drained = {
        let mut all = HELD.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some(entries) = all.get_mut(session_id) else {
            return false;
        };
        let Some(pos) = entries.iter().position(|e| e.prompt_id == prompt_id) else {
            return false;
        };
        let drained: Vec<HeldEntry> = entries.drain(..=pos).collect();
        if entries.is_empty() {
            all.remove(session_id);
        }
        HELD_COUNT.fetch_sub(drained.len(), Ordering::Relaxed);
        drained
    };
    let mut woken_target = false;
    for entry in drained {
        let is_target = entry.prompt_id == prompt_id;
        if entry.wake.send(HeldAction::SendNow).is_ok() && is_target {
            woken_target = true;
        }
    }
    woken_target
}

/// Wakes every parked steer of `session_id` with `reason` in FIFO order.
pub(in crate::hub) fn flush_held_steers(session_id: &str, reason: FlushReason) {
    if !has_held_steers() {
        return;
    }
    let drained = {
        let mut all = HELD.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some(entries) = all.remove(session_id) else {
            return;
        };
        HELD_COUNT.fetch_sub(entries.len(), Ordering::Relaxed);
        entries
    };
    for entry in drained {
        let _ = entry.wake.send(reason.into_action());
    }
}

/// Wakes every parked steer of `session_id` bound to `turn_id` with `reason` in FIFO order.
pub(in crate::hub) fn flush_held_steers_for_turn(
    session_id: &str,
    turn_id: &str,
    reason: FlushReason,
) {
    if !has_held_steers() {
        return;
    }
    let drained = {
        let mut all = HELD.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some(entries) = all.get_mut(session_id) else {
            return;
        };
        let mut matching = Vec::new();
        let mut keep = Vec::new();
        for entry in entries.drain(..) {
            if entry.turn_id == turn_id {
                matching.push(entry);
            } else {
                keep.push(entry);
            }
        }
        if keep.is_empty() {
            all.remove(session_id);
        } else {
            *entries = keep;
        }
        HELD_COUNT.fetch_sub(matching.len(), Ordering::Relaxed);
        matching
    };
    for entry in drained {
        let _ = entry.wake.send(reason.into_action());
    }
}
