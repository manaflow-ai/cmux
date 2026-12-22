//! Waiting for an active turn to finish before freezing a move (`afterTurn`).

use super::*;

/// The longest a move that waits for the running turn (`afterTurn`) waits for it to end. The
/// turn lock is fair, so a prompt queued before the move runs first; the queue's later prompts
/// move with the chat.
pub(crate) const AFTER_TURN_WAIT: std::time::Duration = std::time::Duration::from_secs(15 * 60);

/// Fast-ramp poll schedule for a move waiting (`afterTurn`) on a turn that holds no lock:
/// checks quickly at first (10ms -> 25ms -> 50ms -> 100ms) then settles at 250ms.
const AFTER_TURN_POLL_RAMP: &[std::time::Duration] = &[
    // timeout: afterTurn unlocked-turn poll ramp step
    std::time::Duration::from_millis(10),
    // timeout: afterTurn unlocked-turn poll ramp step
    std::time::Duration::from_millis(25),
    // timeout: afterTurn unlocked-turn poll ramp step
    std::time::Duration::from_millis(50),
    // timeout: afterTurn unlocked-turn poll ramp step
    std::time::Duration::from_millis(100),
    // timeout: steady-state afterTurn unlocked-turn poll interval
    std::time::Duration::from_millis(250),
];

pub(crate) fn after_turn_poll_step(attempt: usize) -> std::time::Duration {
    AFTER_TURN_POLL_RAMP
        .get(attempt)
        .or_else(|| AFTER_TURN_POLL_RAMP.last())
        .copied()
        // timeout: fallback afterTurn poll interval
        .unwrap_or(std::time::Duration::from_millis(250))
}

/// How long a `transfer_begin` with `afterTurn` waits for the running turn: its
/// `afterTurnTimeoutMs` (the mover's `--timeout`), at most [`AFTER_TURN_WAIT`]; that when absent.
pub(crate) fn after_turn_wait(params: &Value) -> std::time::Duration {
    params
        .get("afterTurnTimeoutMs")
        .and_then(Value::as_u64)
        .map(std::time::Duration::from_millis)
        .map_or(AFTER_TURN_WAIT, |d| d.min(AFTER_TURN_WAIT))
}

/// Waits up to `wait` for both `session.turn_lock` and any unlocked active turn to finish,
/// returning the held turn-lock guard.
pub(super) async fn wait_for_turn_end<'a>(
    session: &'a Session,
    wait: std::time::Duration,
) -> Result<tokio::sync::MutexGuard<'a, ()>, RpcError> {
    let deadline = tokio::time::Instant::now() + wait;
    let busy = || {
        let why = format!(
            "the running turn did not end within {}s, so nothing moved; --interrupt stops it and moves the chat now",
            wait.as_secs()
        );
        transfer_error("busy", why)
    };
    let mut poll_attempt = 0usize;
    loop {
        let left = deadline.saturating_duration_since(tokio::time::Instant::now());
        let Ok(guard) = tokio::time::timeout(left, session.turn_lock.lock()).await else {
            return Err(busy());
        };
        if session.turn().is_none() {
            return Ok(guard);
        }
        drop(guard);
        let left = deadline.saturating_duration_since(tokio::time::Instant::now());
        if left.is_zero() {
            return Err(busy());
        }
        let step = after_turn_poll_step(poll_attempt);
        poll_attempt = poll_attempt.saturating_add(1);
        tokio::time::sleep(step.min(left)).await;
    }
}
