//! A reply to a watched chat whose conversation another app still runs, held until that app lets
//! go of it instead of asking the person to choose (Leo, 2026-12-08: "we shouldnt be seeing that
//! message liek that nor encountering that situation"). RFD 0074: one session, many views; a view
//! never asks who owns it.
//!
//! `_acpmux/watch_take_over {waitWhileLive: true}` tries the take over as `ifLive: refuse` would.
//! While the refusal is `adopt.live` (another process runs the conversation), it tries again,
//! 250 ms first and doubling to 2 s, until the take over goes or [`WAIT_LIVE_MAX`] passes; then
//! the last refusal is the answer, as before. A refusal of any other kind answers at once. The
//! caller's prompt waits with it, the way a busy chat's next message waits for its turn. Nothing
//! is forked and no second process is put on the conversation. A daemon that does not know the
//! flag refuses at once, as before.

use crate::rpc::RpcError;
use std::future::Future;
use std::time::Duration;
use tokio::time::Instant;

/// The longest a reply waits for the other app to let go of the conversation.
pub(crate) const WAIT_LIVE_MAX: Duration = Duration::from_secs(15 * 60);
/// The first pause between tries; each doubles, up to [`WAIT_LIVE_PAUSE_MAX`].
const WAIT_LIVE_PAUSE_MIN: Duration = Duration::from_millis(250);
const WAIT_LIVE_PAUSE_MAX: Duration = Duration::from_secs(2);

/// Whether `error` is the `adopt.live` refusal: another process runs the conversation.
pub(crate) fn live_refusal(error: &RpcError) -> bool {
    error.data.as_ref().and_then(|d| d.get("reason")).and_then(|r| r.as_str()) == Some("adopt.live")
}

/// Runs `attempt` until it answers with anything but `adopt.live`, or `bound` passes (then its
/// last `adopt.live` refusal is the answer).
pub(crate) async fn while_live<T, F, Fut>(bound: Duration, mut attempt: F) -> Result<T, RpcError>
where
    F: FnMut() -> Fut,
    Fut: Future<Output = Result<T, RpcError>>,
{
    let deadline = Instant::now() + bound;
    let mut pause = WAIT_LIVE_PAUSE_MIN;
    loop {
        match attempt().await {
            Err(error) if live_refusal(&error) => {
                let now = Instant::now();
                if now >= deadline {
                    return Err(error);
                }
                tokio::time::sleep(pause.min(deadline - now)).await;
                pause = (pause * 2).min(WAIT_LIVE_PAUSE_MAX);
            }
            answer => return answer,
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
mod tests {
    use super::*;
    use serde_json::json;
    use std::sync::atomic::{AtomicUsize, Ordering};

    fn live() -> RpcError {
        RpcError::invalid_params("another app runs it").with_data(json!({"reason": "adopt.live"}))
    }

    #[tokio::test(start_paused = true)]
    async fn a_reply_waits_until_the_other_app_lets_go() {
        let tries = AtomicUsize::new(0);
        let answer = while_live(WAIT_LIVE_MAX, || async {
            if tries.fetch_add(1, Ordering::SeqCst) < 3 { Err(live()) } else { Ok("taken") }
        })
        .await;
        assert_eq!(answer.unwrap(), "taken");
        assert_eq!(tries.load(Ordering::SeqCst), 4, "tried again after each live refusal");
    }

    #[tokio::test(start_paused = true)]
    async fn any_other_refusal_answers_at_once() {
        let tries = AtomicUsize::new(0);
        let answer: Result<(), _> = while_live(WAIT_LIVE_MAX, || async {
            tries.fetch_add(1, Ordering::SeqCst);
            Err(RpcError::invalid_params("not watching")
                .with_data(json!({"reason": "watch.not_watching"})))
        })
        .await;
        assert!(answer.is_err());
        assert_eq!(tries.load(Ordering::SeqCst), 1);
    }

    #[tokio::test(start_paused = true)]
    async fn past_the_bound_the_live_refusal_is_the_answer() {
        let started = Instant::now();
        let answer: Result<(), _> =
            while_live(Duration::from_secs(10), || async { Err(live()) }).await;
        assert!(live_refusal(&answer.unwrap_err()));
        let waited = started.elapsed();
        assert!(
            waited >= Duration::from_secs(10) && waited < Duration::from_secs(12),
            "{waited:?}"
        );
    }
}
