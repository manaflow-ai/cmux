//! One resume start per chat at a time (Leo, 2026-12-05: "dont hold dont stop"; handbook
//! `resume-id-in-use`).
//!
//! A task end whose subagent ended comes to the chat as a prompt (`bg_notify.rs`
//! `bg_end_to_chat`). In an idle chat that prompt starts Claude Code's turn, which resumes the
//! chat's session id. A subagent of that chat still running (a fork that took on more work, or
//! another one's end arriving in the same moment) holds that id in its own resume, so the API
//! answered "409 resume id in use" and the turn retried for minutes or ended (daemon log:
//! `a task's end: API Error: 409 resume id in use`).
//!
//! So such a prompt takes the chat's gate before it is sent, and while the chat is idle and a
//! subagent still runs it waits for that subagent to end (at most [`ORPHAN_WAIT`]: past it the
//! prompt goes anyway, as the 409 is waited out by `turn_errors::is_resume_id_in_use`). The gate
//! is let go once the chat took the prompt (`on_accepted`), so a second end queues behind the
//! first one's start and then steers into its turn.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use tokio::sync::{Mutex as AsyncMutex, OwnedMutexGuard};

/// The longest an orphan end waits for the chat's subagents before it goes anyway.
const ORPHAN_WAIT: Duration = Duration::from_secs(45);
/// How often the wait looks at the chat again.
const TICK: Duration = Duration::from_millis(250); // timeout: orphan-resume polling stays responsive between checks

static GATES: OnceLock<Mutex<HashMap<String, Arc<AsyncMutex<()>>>>> = OnceLock::new();

/// The gate of session `id`: held from before a resuming prompt is sent until the chat took it.
pub(super) struct ResumeGate(#[allow(dead_code)] OwnedMutexGuard<()>); // held for its drop, never read

impl ResumeGate {
    /// The gate for a prompt that wakes idle chat `session` for an ended subagent's task
    /// (`orphan`), held while one of the chat's subagents runs; none for any other prompt.
    pub(super) async fn for_end(session: &Arc<super::Session>, orphan: bool) -> Option<Self> {
        if !orphan || session.turn().is_some() {
            return None;
        }
        let watched = session.clone();
        let busy =
            move || watched.subagents.lock().unwrap_or_else(|e| e.into_inner()).running_count() > 0;
        Some(Self::take(&session.id, busy, ORPHAN_WAIT).await)
    }

    /// Waits for `id`'s gate, then (while `busy()` holds, at most `limit`) for the chat to be
    /// free of what would collide with the resume. `busy` is read again every [`TICK`].
    pub(super) async fn take(id: &str, busy: impl Fn() -> bool, limit: Duration) -> Self {
        let gate = {
            let mut gates = GATES
                .get_or_init(|| Mutex::new(HashMap::new()))
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            // A gate nobody holds or waits on is dropped here, so the map never grows past
            // the chats resuming now.
            gates.retain(|key, g| key == id || Arc::strong_count(g) > 1);
            gates.entry(id.to_owned()).or_default().clone()
        };
        let guard = gate.lock_owned().await;
        let started = tokio::time::Instant::now();
        while busy() && started.elapsed() < limit {
            tokio::time::sleep(TICK).await;
        }
        Self(guard)
    }
}

#[cfg(all(test, acpmux_tests_hub))]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, Ordering};

    /// Two resumes of one id never start together: the second waits for the first's gate.
    #[tokio::test]
    async fn a_second_resume_of_one_id_queues_behind_the_first() {
        let first = ResumeGate::take("gate-same", || false, Duration::from_secs(1)).await;
        let second = tokio::spawn(ResumeGate::take("gate-same", || false, Duration::from_secs(1)));
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert!(!second.is_finished(), "the second started while the first held the id");
        drop(first);
        tokio::time::timeout(Duration::from_secs(2), second)
            .await
            .expect("the second goes on once the first is let go")
            .unwrap();
    }

    /// Another chat's resume is not held up.
    #[tokio::test]
    async fn another_ids_resume_goes_at_once() {
        let _held = ResumeGate::take("gate-a", || false, Duration::from_secs(1)).await;
        tokio::time::timeout(
            Duration::from_millis(500),
            ResumeGate::take("gate-b", || false, Duration::from_secs(1)),
        )
        .await
        .expect("a different id has its own gate");
    }

    /// With a subagent still running the resume waits for it, and goes on when it ends.
    #[tokio::test]
    async fn a_resume_waits_while_a_subagent_runs() {
        let running = Arc::new(AtomicBool::new(true));
        let seen = running.clone();
        let take = tokio::spawn(async move {
            ResumeGate::take(
                "gate-busy",
                move || seen.load(Ordering::SeqCst),
                Duration::from_secs(10),
            )
            .await
        });
        tokio::time::sleep(Duration::from_millis(600)).await;
        assert!(!take.is_finished(), "it started with a subagent running");
        running.store(false, Ordering::SeqCst);
        tokio::time::timeout(Duration::from_secs(2), take)
            .await
            .expect("it goes on once the subagent ended")
            .unwrap();
    }

    /// A subagent that never ends holds it back only so long.
    #[tokio::test]
    async fn the_wait_is_bounded() {
        tokio::time::timeout(
            Duration::from_secs(3),
            ResumeGate::take("gate-bounded", || true, Duration::from_millis(500)),
        )
        .await
        .expect("past the limit it goes anyway");
    }
}
