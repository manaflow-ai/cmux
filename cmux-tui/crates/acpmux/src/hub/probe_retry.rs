//! Part of `Hub`; see `hub/mod.rs`. A background model probe that fails is retried before the
//! failure stands, so a working harness never reads "Unavailable" in the model picker because one
//! probe lost a race (Leo 2026-12-12: "eliminate the sometimes a harness showing as unavailable
//! bug").
//!
//! A probe runs the harness's CLI: on a loaded Mac, right after login or while its update runs, a
//! single try can time out (60 s, `model_probe.rs`), find its program mid-replace or lose its
//! network. Before this, that one failure went straight to `probe_errors`, the picker marked the
//! harness unavailable and hid its models, and nothing tried again until a read 15 min later
//! (`LIVE_MAX_AGE`) or a daemon restart.
//!
//! Now a failure takes up to [`PROBE_RETRY_DELAYS`] more tries first. While one is pending the
//! harness reads as checking (`probeChecking` on `_acpmux/models` and `_acpmux/harnesses`), its
//! kept list still served: never unavailable. Only a failure that outlasts every try is recorded
//! as `probeError`, and a read of the lists (a picker open) probes such a harness again once its
//! last try is [`FAILED_REPROBE_AGE`] old, not 15 min. Any answer, from a probe or a chat that
//! started on it, ends the streak.
//!
//! A sign-in failure of a chat's start (`lifecycle_cold_start.rs`) is no probe: it is recorded at
//! once, as before, so new chats stop routing to a signed-out harness. It is confirmed, not
//! transient: a later probe that fails or times out leaves it standing (no checking), and only an
//! answer (a probe that lists, a chat that starts) clears it. The views mark it
//! `probeErrorConfirmed`, so a pane's stored catalog keeps it unavailable too.

use std::collections::HashMap;
use std::sync::{Arc, PoisonError};
use std::time::Duration;

use super::Hub;

/// The waits before each retry of a failed background probe; one more failure past them stands.
pub(crate) const PROBE_RETRY_DELAYS: [Duration; 2] =
    [Duration::from_secs(10), Duration::from_secs(30)];

/// How old a failed probe may be before a read of the lists (a picker open) probes it again.
pub(crate) const FAILED_REPROBE_AGE: Duration = Duration::from_secs(60);

/// Which probe a retry runs again.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ProbeKind {
    /// An ACP harness's `session/new` model list (`probe_models_with`).
    Acp,
    /// Claude Code's or Codex's own list (`probe_live_models`).
    Live,
}

/// What a failed probe leads to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum AfterFailure {
    /// Try again after the wait `PROBE_RETRY_DELAYS[n]`; the harness reads as checking meanwhile.
    Retry(usize),
    /// Every try failed: the failure stands as `probeError`.
    Stands,
}

/// Each harness's current run of failed background probes.
#[derive(Debug, Default)]
pub(crate) struct ProbeRetries {
    failures: HashMap<String, usize>,
    /// Each harness's latest scheduled retry: an answer or a newer retry supersedes a waiting one,
    /// so a timer from an ended streak never spends a try of the next.
    tokens: HashMap<String, u64>,
    /// Harnesses whose chat start was refused (sign-in, auth): stands until an answer.
    confirmed: std::collections::HashSet<String>,
    /// Test only: runs inside a probe failure's check-and-write step, retry lock held.
    #[cfg(all(test, acpmux_tests_hub))]
    pub(crate) hook: Option<TestHook>,
}

/// A closure a test runs between a probe failure's read of `confirmed` and its write.
#[cfg(all(test, acpmux_tests_hub))]
pub(crate) struct TestHook(pub(crate) Box<dyn FnOnce() + Send>);

#[cfg(all(test, acpmux_tests_hub))]
impl std::fmt::Debug for TestHook {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("TestHook")
    }
}

impl ProbeRetries {
    /// A background probe of `harness` failed.
    pub(crate) fn failed(&mut self, harness: &str) -> AfterFailure {
        let count = self.failures.entry(harness.to_owned()).or_insert(0);
        *count = count.saturating_add(1);
        match *count - 1 {
            n if n < PROBE_RETRY_DELAYS.len() => AfterFailure::Retry(n),
            _ => {
                // Past the tries: the next failure (a picker open's reprobe) stands at once too.
                *count = PROBE_RETRY_DELAYS.len() + 1;
                AfterFailure::Stands
            }
        }
    }

    /// `harness` answered (a probe listed, a chat started): its streak ends. Whether it was checking.
    pub(crate) fn answered(&mut self, harness: &str) -> bool {
        self.confirmed.remove(harness);
        self.supersede(harness);
        self.failures.remove(harness).is_some_and(|n| n <= PROBE_RETRY_DELAYS.len())
    }

    /// A retry of `harness` is scheduled: it runs only while this token is still the latest.
    pub(crate) fn schedule(&mut self, harness: &str) -> u64 {
        self.supersede(harness)
    }

    /// Whether the retry holding `token` is still `harness`'s latest (no answer, no newer retry).
    pub(crate) fn current(&self, harness: &str, token: u64) -> bool {
        self.tokens.get(harness) == Some(&token)
    }

    /// The point between a probe failure's check and its write (a test's interleaving hook).
    fn between_check_and_write(&mut self) {
        #[cfg(all(test, acpmux_tests_hub))]
        if let Some(TestHook(hook)) = self.hook.take() {
            hook();
        }
    }

    fn supersede(&mut self, harness: &str) -> u64 {
        let token = self.tokens.entry(harness.to_owned()).or_insert(0);
        *token = token.wrapping_add(1);
        *token
    }

    /// A chat start of `harness` was refused (sign-in, auth): no probe failure clears it.
    pub(crate) fn confirm(&mut self, harness: &str) {
        self.confirmed.insert(harness.to_owned());
    }

    /// Whether `harness`'s recorded reason is a confirmed chat-start refusal.
    pub(crate) fn confirmed(&self, harness: &str) -> bool {
        self.confirmed.contains(harness)
    }

    /// A retry of `harness` is pending: unknown, not unavailable.
    pub(crate) fn checking(&self, harness: &str) -> bool {
        self.failures.get(harness).is_some_and(|n| *n >= 1 && *n <= PROBE_RETRY_DELAYS.len())
    }
}

/// How old each harness's last probe may be before a read of the lists probes it again: a failed
/// one (`failed`, the hub's `probe_errors`) after [`FAILED_REPROBE_AGE`], any other after
/// `LIVE_MAX_AGE`.
pub(crate) fn reprobe_age(failed: &HashMap<String, String>) -> impl Fn(&str) -> Duration + '_ {
    move |name| {
        if failed.contains_key(name) { FAILED_REPROBE_AGE } else { super::live_ages::LIVE_MAX_AGE }
    }
}

/// The retry's probe as a boxed `Send` future: the probes call `probe_failed`, which starts this, so
/// a plain `async` call here would make each probe's future type contain itself.
fn retry_probe(
    hub: Arc<Hub>,
    name: String,
    kind: ProbeKind,
) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send>> {
    Box::pin(async move {
        let only = Some(std::collections::BTreeSet::from([name]));
        match kind {
            ProbeKind::Acp => hub.probe_models_with(true, false, only).await,
            ProbeKind::Live => hub.probe_live_models(false, only).await,
        }
    })
}

impl Hub {
    /// A background probe of `harness` failed with `reason`: retried after a wait while tries
    /// remain (the harness reads as checking, its last good list still served), else recorded.
    pub(super) async fn probe_failed(
        self: &Arc<Self>,
        harness: &str,
        reason: String,
        kind: ProbeKind,
    ) {
        self.probe_failed_after(harness, reason, kind, PROBE_RETRY_DELAYS).await;
    }

    pub(super) async fn probe_failed_after(
        self: &Arc<Self>,
        harness: &str,
        reason: String,
        kind: ProbeKind,
        delays: [Duration; 2],
    ) {
        let next =
            self.probe_retries.lock().unwrap_or_else(PoisonError::into_inner).failed(harness);
        match next {
            // A confirmed chat-start refusal keeps its own reason: a probe that ran out of tries
            // never replaces "Authentication required" with a timeout. Every read and write of
            // `confirmed` and `probe_errors` together holds the retry lock (lock order:
            // `probe_retries`, then `probe_errors`), so no refusal lands between check and write.
            AfterFailure::Stands => {
                let changed = {
                    let mut retries =
                        self.probe_retries.lock().unwrap_or_else(PoisonError::into_inner);
                    let confirmed = retries.confirmed(harness);
                    retries.between_check_and_write();
                    !confirmed
                        && self
                            .probe_errors
                            .lock()
                            .unwrap_or_else(PoisonError::into_inner)
                            .insert(harness.to_owned(), reason.clone())
                            .as_deref()
                            != Some(reason.as_str())
                };
                if changed {
                    self.announce_harnesses().await;
                }
            }
            AfterFailure::Retry(tries) => {
                let wait = delays[tries];
                tracing::info!(agent = %harness, error = %reason, ?wait, "model probe failed; trying again");
                // A confirmed chat-start refusal (sign-in, auth) is no transient failure: it stays
                // unavailable while the retry runs, and only an answer clears it. Otherwise the
                // harness reads as checking now: open pickers re-read and stop showing any older
                // reason (a stale probeError) for it.
                // Checked and removed in one step under the retry lock: a refusal confirmed between
                // the two would otherwise be erased and published as checking.
                let (confirmed, stale) = {
                    let mut retries =
                        self.probe_retries.lock().unwrap_or_else(PoisonError::into_inner);
                    let confirmed = retries.confirmed(harness);
                    retries.between_check_and_write();
                    let stale = !confirmed
                        && self
                            .probe_errors
                            .lock()
                            .unwrap_or_else(PoisonError::into_inner)
                            .remove(harness)
                            .is_some();
                    (confirmed, stale)
                };
                if !confirmed && (stale || tries == 0) {
                    self.announce_harnesses().await;
                }
                let token = self
                    .probe_retries
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .schedule(harness);
                let hub = self.clone();
                let name = harness.to_owned();
                // Owned by the hub's scope: its close ends a retry still waiting (check-spawn-owner).
                self.scope.spawn_named("model-probe-retry", async move {
                    tokio::time::sleep(wait).await;
                    // An answer or a newer retry since: this one is stale and spends no try.
                    let current = hub
                        .probe_retries
                        .lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .current(&name, token);
                    if current {
                        retry_probe(hub, name, kind).await;
                    }
                });
            }
        }
    }

    /// A chat start of `harness` was refused (sign-in, auth): recorded at once and confirmed, so no
    /// later probe failure or timeout turns it into checking; only an answer clears it.
    pub(super) async fn record_start_refusal(&self, harness: &str, error: String) {
        // Confirmed and written under the retry lock, so a probe failure deciding at the same
        // moment sees both or neither (lock order: `probe_retries`, then `probe_errors`).
        if self.confirm_refusal(harness, error) {
            self.announce_harnesses().await;
        }
    }

    /// The refusal's one locked step: confirmed and its reason written together. Whether the
    /// reason changed.
    pub(crate) fn confirm_refusal(&self, harness: &str, error: String) -> bool {
        let mut retries = self.probe_retries.lock().unwrap_or_else(PoisonError::into_inner);
        retries.confirm(harness);
        self.probe_errors
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(harness.to_owned(), error.clone())
            .as_deref()
            != Some(error.as_str())
    }

    /// `harness` answered (a probe listed, a chat started): its streak, confirmation and reason end
    /// in one locked step. Whether it was checking, and whether a reason was removed.
    pub(crate) fn probe_answered(&self, harness: &str) -> (bool, bool) {
        let mut retries = self.probe_retries.lock().unwrap_or_else(PoisonError::into_inner);
        let checking = retries.answered(harness);
        let removed = self
            .probe_errors
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(harness)
            .is_some();
        (checking, removed)
    }

    /// `harness`'s probe state as one consistent read: its reason, whether a chat-start refusal
    /// confirmed it, and whether a retry is in flight.
    pub(crate) fn probe_view(&self, harness: &str) -> (Option<String>, bool, bool) {
        let retries = self.probe_retries.lock().unwrap_or_else(PoisonError::into_inner);
        let reason =
            self.probe_errors.lock().unwrap_or_else(PoisonError::into_inner).get(harness).cloned();
        (reason, retries.confirmed(harness), retries.checking(harness))
    }

    #[cfg(all(test, acpmux_tests_hub))]
    /// Whether `harness`'s `probeError` is a confirmed chat-start refusal (`probeErrorConfirmed`).
    pub(crate) fn probe_error_confirmed(&self, harness: &str) -> bool {
        self.probe_retries.lock().unwrap_or_else(PoisonError::into_inner).confirmed(harness)
    }

    #[cfg(all(test, acpmux_tests_hub))]
    /// Whether `harness` is between a failed probe and its retry (`probeChecking`).
    pub(crate) fn probe_checking(&self, harness: &str) -> bool {
        self.probe_retries.lock().unwrap_or_else(PoisonError::into_inner).checking(harness)
    }
}

#[cfg(all(test, acpmux_tests_hub))]
mod tests {
    use super::*;

    #[test]
    fn a_failure_is_retried_twice_then_stands_and_an_answer_ends_the_streak() {
        let mut retries = ProbeRetries::default();
        assert!(!retries.checking("codex"));
        assert_eq!(retries.failed("codex"), AfterFailure::Retry(0));
        assert!(retries.checking("codex"), "unknown while a retry is pending, never unavailable");
        assert_eq!(retries.failed("codex"), AfterFailure::Retry(1));
        assert!(retries.checking("codex"));
        assert_eq!(retries.failed("codex"), AfterFailure::Stands);
        assert!(!retries.checking("codex"), "a standing failure is no longer checking");
        // A picker open's reprobe that fails again stands at once: no new retry loop.
        assert_eq!(retries.failed("codex"), AfterFailure::Stands);
        assert!(!retries.answered("codex"), "it was not checking when it answered");
        assert_eq!(retries.failed("codex"), AfterFailure::Retry(0));
        assert!(retries.answered("codex"));
        assert!(!retries.checking("codex"));
    }

    /// A retry timer from a streak that an answer ended never runs in the next streak, and a
    /// newer retry supersedes an older one still waiting.
    #[test]
    fn a_retry_from_an_ended_streak_is_stale() {
        let mut retries = ProbeRetries::default();
        retries.failed("codex");
        let old = retries.schedule("codex");
        assert!(retries.current("codex", old));
        retries.answered("codex");
        assert!(!retries.current("codex", old), "the answer ended its streak");
        retries.failed("codex");
        let new = retries.schedule("codex");
        assert!(!retries.current("codex", old), "the old timer spends no try of the new streak");
        assert!(retries.current("codex", new));
        let newer = retries.schedule("codex");
        assert!(!retries.current("codex", new) && retries.current("codex", newer));
        assert!(!retries.current("gemini", newer), "each harness has its own");
    }

    #[test]
    fn harnesses_keep_their_own_streaks() {
        let mut retries = ProbeRetries::default();
        retries.failed("opencode");
        assert!(retries.checking("opencode"));
        assert!(!retries.checking("gemini"));
        assert_eq!(retries.failed("gemini"), AfterFailure::Retry(0));
    }
}
