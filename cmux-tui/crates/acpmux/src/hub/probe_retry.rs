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

/// What a failed probe did, decided and written in the same step.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum AfterFailure {
    /// Try again after `PROBE_RETRY_DELAYS[n]`, while `token` is still the harness's latest; the
    /// harness reads as checking meanwhile. `announce`: open pickers re-read (the first try, or an
    /// older reason was removed).
    Retry { n: usize, token: u64, announce: bool },
    /// Every try failed: the reason stands as `probeError` (`changed`: it is new). A confirmed
    /// chat-start refusal keeps its own reason.
    Stands { changed: bool },
}

/// Every harness's probe state behind the hub's one `probe_state` lock: the run of failed probes,
/// the scheduled retry, the published reason and whether a chat start's refusal confirmed it. Each
/// transition is one method that reads and writes under that lock, so no other transition lands
/// between a decision and its write (three review findings of #81136 were such splits).
#[derive(Debug, Default)]
pub(crate) struct ProbeState {
    failures: HashMap<String, usize>,
    /// Each harness's latest scheduled retry: an answer or a newer retry supersedes a waiting one,
    /// so a timer from an ended streak never spends a try of the next.
    tokens: HashMap<String, u64>,
    /// Each harness's published reason (`probeError`): a probe failure that outlasted its tries,
    /// or a chat start's refusal.
    errors: HashMap<String, String>,
    /// Each harness's latest failure, recorded raw as the base recorded every probe failure and
    /// refusal: what Harness Health (sign-in evidence) and warm-spare admission read, unchanged
    /// by the picker's retries. Only the picker's view (`errors`, checking) waits for a retry.
    raw: HashMap<String, String>,
    /// Harnesses whose reason is a chat start's refusal (sign-in, auth): stands until an answer.
    confirmed: std::collections::HashSet<String>,
    /// Test only: runs inside `failed`, between its decision and its write, lock held.
    #[cfg(all(test, acpmux_tests_hub))]
    pub(crate) hook: Option<TestHook>,
}

/// A closure a test runs inside a probe failure's decide-and-write step.
#[cfg(all(test, acpmux_tests_hub))]
pub(crate) struct TestHook(pub(crate) Box<dyn FnOnce() + Send>);

#[cfg(all(test, acpmux_tests_hub))]
impl std::fmt::Debug for TestHook {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("TestHook")
    }
}

impl ProbeState {
    /// A background probe of `harness` failed with `reason`: a retry is scheduled while tries
    /// remain (an unconfirmed older reason removed), else the reason stands unless a refusal is
    /// confirmed.
    pub(crate) fn failed(&mut self, harness: &str, reason: &str) -> AfterFailure {
        self.raw.insert(harness.to_owned(), reason.to_owned());
        if !self.transient(harness) {
            // A confirmed refusal: no retry, no checking, no new reason, as on the base.
            self.between_decide_and_write();
            return AfterFailure::Stands { changed: false };
        }
        let count = self.failures.entry(harness.to_owned()).or_insert(0);
        *count = count.saturating_add(1);
        let n = *count - 1;
        let retry = n < PROBE_RETRY_DELAYS.len();
        if !retry {
            // Past the tries: the next failure (a picker open's reprobe) stands at once too.
            *count = PROBE_RETRY_DELAYS.len() + 1;
        }
        self.between_decide_and_write();
        // A refusal may have landed while the hook ran (tests): decided again under the lock.
        let confirmed = !self.transient(harness);
        if confirmed {
            self.failures.remove(harness);
        }
        if retry && !confirmed {
            let stale = !confirmed && self.errors.remove(harness).is_some();
            let token = self.supersede(harness);
            AfterFailure::Retry { n, token, announce: !confirmed && (stale || n == 0) }
        } else {
            let changed = !confirmed
                && self.errors.insert(harness.to_owned(), reason.to_owned()).as_deref()
                    != Some(reason);
            AfterFailure::Stands { changed }
        }
    }

    /// `harness` answered (a probe listed, a chat started): its streak, any scheduled retry, its
    /// reason and its confirmation end. Whether the views change (it was checking or had a reason).
    pub(crate) fn answered(&mut self, harness: &str) -> bool {
        let checking = self.checking(harness);
        self.failures.remove(harness);
        self.confirmed.remove(harness);
        self.supersede(harness);
        self.raw.remove(harness);
        let removed = self.errors.remove(harness).is_some();
        checking || removed
    }

    /// A chat start of `harness` was refused (sign-in, auth): its reason stands, confirmed, until an
    /// answer. Whether the reason changed.
    pub(crate) fn refused(&mut self, harness: &str, error: &str) -> bool {
        self.confirmed.insert(harness.to_owned());
        // No retry of any kind follows a refusal: its streak and any waiting retry end.
        self.failures.remove(harness);
        self.supersede(harness);
        self.record(harness, error)
    }

    /// `harness`'s reason is `error` (unconfirmed). Whether it changed.
    pub(crate) fn record(&mut self, harness: &str, error: &str) -> bool {
        self.raw.insert(harness.to_owned(), error.to_owned());
        self.errors.insert(harness.to_owned(), error.to_owned()).as_deref() != Some(error)
    }

    /// Whether the retry holding `token` is still `harness`'s latest (no answer, no newer retry).
    pub(crate) fn current(&self, harness: &str, token: u64) -> bool {
        self.tokens.get(harness) == Some(&token)
    }

    /// `harness`'s reason, whether a chat-start refusal confirmed it, and whether a retry is
    /// pending (unknown, not unavailable): one consistent read.
    pub(crate) fn view(&self, harness: &str) -> (Option<String>, bool, bool) {
        let reason = self.errors.get(harness).cloned();
        (reason, self.confirmed.contains(harness), self.checking(harness))
    }

    /// Every published reason but a confirmed chat-start refusal's (sign-in): the probe failures
    /// a read probes again after [`FAILED_REPROBE_AGE`]. A refusal keeps the base's `LIVE_MAX_AGE`.
    pub(crate) fn unconfirmed_errors(&self) -> HashMap<String, String> {
        self.errors
            .iter()
            .filter(|(h, _)| self.transient(h))
            .map(|(h, e)| (h.clone(), e.clone()))
            .collect()
    }

    /// Every harness's latest raw failure, as the base's `probe_errors` held it.
    pub(crate) fn raw(&self) -> HashMap<String, String> {
        self.raw.clone()
    }

    /// Every published reason.
    pub(crate) fn errors(&self) -> HashMap<String, String> {
        self.errors.clone()
    }

    /// The one predicate every retry path asks (the 10 s/30 s retries, the 60 s re-probe on read,
    /// the checking state): whether `harness`'s failure may be transient. A confirmed chat-start
    /// refusal (sign-in, launcher) is not: it keeps the base's handling until an answer.
    pub(crate) fn transient(&self, harness: &str) -> bool {
        !self.confirmed.contains(harness)
    }

    fn checking(&self, harness: &str) -> bool {
        self.transient(harness)
            && self.failures.get(harness).is_some_and(|n| *n >= 1 && *n <= PROBE_RETRY_DELAYS.len())
    }

    fn between_decide_and_write(&mut self) {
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
}

/// How old each harness's last probe may be before a read of the lists probes it again: a failed
/// one (a published reason, `Hub::probe_errors`) after [`FAILED_REPROBE_AGE`], any other after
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
    /// The probe state's one lock; every transition is one `ProbeState` call under it.
    pub(crate) fn probe_state(&self) -> std::sync::MutexGuard<'_, ProbeState> {
        self.probe_state.lock().unwrap_or_else(PoisonError::into_inner)
    }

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
        // Decided and written in one step (the guard drops at the end of this statement).
        let after = self.probe_state().failed(harness, &reason);
        match after {
            AfterFailure::Stands { changed } => {
                if changed {
                    self.announce_harnesses().await;
                }
            }
            AfterFailure::Retry { n, token, announce } => {
                let wait = delays[n];
                tracing::info!(agent = %harness, error = %reason, ?wait, "model probe failed; trying again");
                // Unconfirmed, the harness reads as checking now: open pickers re-read and stop
                // showing any older reason for it. A confirmed refusal stays unavailable.
                if announce {
                    self.announce_harnesses().await;
                }
                let hub = self.clone();
                let name = harness.to_owned();
                // Owned by the hub's scope: its close ends a retry still waiting (check-spawn-owner).
                self.scope.spawn_named("model-probe-retry", async move {
                    tokio::time::sleep(wait).await;
                    // An answer or a newer retry since: this one is stale and spends no try.
                    let current = hub.probe_state().current(&name, token);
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
        let changed = self.probe_state().refused(harness, &error);
        if changed {
            self.announce_harnesses().await;
        }
    }

    /// `harness` answered (a probe listed, a chat started). Whether the views change.
    pub(crate) fn probe_answered(&self, harness: &str) -> bool {
        self.probe_state().answered(harness)
    }

    /// `harness`'s reason, whether it is a confirmed refusal, and whether it is checking.
    pub(crate) fn probe_view(&self, harness: &str) -> (Option<String>, bool, bool) {
        self.probe_state().view(harness)
    }

    /// Whether no background spare of `harness` starts: its probe failed here (a published
    /// reason) or is being retried (checking), as the base skipped it from its first failure.
    pub(crate) fn probe_bars_a_spare(&self, harness: &str) -> bool {
        self.probe_state().raw.contains_key(harness)
    }

    /// Every harness's latest raw probe failure or refusal, as the base recorded it: Harness
    /// Health's sign-in evidence, which a pending picker retry does not hide.
    pub(crate) fn probe_failures_raw(&self) -> HashMap<String, String> {
        self.probe_state().raw()
    }

    /// The failed probes a read probes again after [`FAILED_REPROBE_AGE`]: not a confirmed
    /// sign-in refusal, which waits the base's `LIVE_MAX_AGE` like any other answer.
    pub(crate) fn probe_failures_to_reprobe(&self) -> HashMap<String, String> {
        self.probe_state().unconfirmed_errors()
    }

    /// Every harness's published reason (`probeError`).
    pub(crate) fn probe_errors(&self) -> HashMap<String, String> {
        self.probe_state().errors()
    }

    /// Records `error` as `harness`'s probe reason without an announcement (tests seed state).
    #[doc(hidden)]
    pub fn seed_probe_error(&self, harness: &str, error: &str) {
        self.probe_state().record(harness, error);
    }

    #[cfg(all(test, acpmux_tests_hub))]
    /// Whether `harness`'s `probeError` is a confirmed chat-start refusal (`probeErrorConfirmed`).
    pub(crate) fn probe_error_confirmed(&self, harness: &str) -> bool {
        self.probe_view(harness).1
    }

    #[cfg(all(test, acpmux_tests_hub))]
    /// Whether `harness` is between a failed probe and its retry (`probeChecking`).
    pub(crate) fn probe_checking(&self, harness: &str) -> bool {
        self.probe_view(harness).2
    }
}

#[cfg(all(test, acpmux_tests_hub))]
mod tests {
    use super::*;

    fn retry(state: &mut ProbeState) -> usize {
        match state.failed("codex", "timed out") {
            AfterFailure::Retry { n, .. } => n,
            other => panic!("{other:?}"),
        }
    }

    #[test]
    fn a_failure_is_retried_twice_then_stands_and_an_answer_ends_the_streak() {
        let mut state = ProbeState::default();
        assert!(!state.view("codex").2);
        assert_eq!(retry(&mut state), 0);
        assert!(state.view("codex").2, "unknown while a retry is pending, never unavailable");
        assert_eq!(retry(&mut state), 1);
        assert!(state.view("codex").2);
        assert_eq!(state.failed("codex", "timed out"), AfterFailure::Stands { changed: true });
        assert_eq!(state.view("codex"), (Some("timed out".into()), false, false));
        // A picker open's reprobe that fails again stands at once: no new retry loop.
        assert_eq!(state.failed("codex", "timed out"), AfterFailure::Stands { changed: false });
        assert!(state.answered("codex"), "its reason went");
        assert_eq!(state.view("codex"), (None, false, false));
        assert_eq!(retry(&mut state), 0);
        assert!(state.answered("codex"), "it was checking");
        assert!(!state.answered("codex"), "nothing left to change");
    }

    /// A confirmed refusal stands through retries and their exhaustion; only an answer clears it.
    #[test]
    fn a_refusal_outlasts_failures_until_an_answer() {
        let mut state = ProbeState::default();
        assert!(state.refused("codex", "Authentication required"));
        // Not transient: no failure schedules a retry or reads as checking, as on the base.
        for _ in 0..=PROBE_RETRY_DELAYS.len() + 1 {
            assert_eq!(state.failed("codex", "timed out"), AfterFailure::Stands { changed: false });
            assert_eq!(state.view("codex"), (Some("Authentication required".into()), true, false));
        }
        assert_eq!(state.view("codex"), (Some("Authentication required".into()), true, false));
        assert!(state.answered("codex"));
        assert_eq!(state.view("codex"), (None, false, false));
    }

    /// A retry timer from a streak that an answer ended never runs in the next streak, and a
    /// newer retry supersedes an older one still waiting.
    #[test]
    fn a_retry_from_an_ended_streak_is_stale() {
        let mut state = ProbeState::default();
        let token = |state: &mut ProbeState| match state.failed("codex", "timed out") {
            AfterFailure::Retry { token, .. } => token,
            other => panic!("{other:?}"),
        };
        let old = token(&mut state);
        assert!(state.current("codex", old));
        state.answered("codex");
        assert!(!state.current("codex", old), "the answer ended its streak");
        let new = token(&mut state);
        assert!(!state.current("codex", old), "the old timer spends no try of the new streak");
        assert!(state.current("codex", new));
        let newer = token(&mut state);
        assert!(!state.current("codex", new) && state.current("codex", newer));
        assert!(!state.current("gemini", newer), "each harness has its own");
    }

    #[test]
    fn harnesses_keep_their_own_streaks() {
        let mut state = ProbeState::default();
        state.failed("opencode", "timed out");
        assert!(state.view("opencode").2);
        assert!(!state.view("gemini").2);
        assert!(matches!(state.failed("gemini", "timed out"), AfterFailure::Retry { n: 0, .. }));
    }
}
