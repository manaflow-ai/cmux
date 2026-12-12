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

/// Which probe a retry runs again. Each kind keeps its own streak: one kind's answer never ends
/// another's, and a retry of one kind runs that kind's probe alone.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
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

/// Every harness's probe state behind the hub's one `probe_state` lock. `errors` is the base's
/// `probe_errors`, written exactly as the base writes it: every probe failure and chat-start refusal
/// records its reason, an answer removes it. Harness Health, warm-spare admission and the views read
/// it. The rest is a pure overlay for the picker: the run of failed probes and its scheduled retry,
/// which show Checking in place of the reason while a transient failure's retry is pending, and
/// whether a chat start's refusal confirmed it (not transient: no retry). Each transition is one
/// method under that lock, so no other transition lands between a decision and its write.
#[derive(Debug, Default)]
pub(crate) struct ProbeState {
    /// Each (harness, probe kind)'s run of failed probes: its episode, which only that kind's
    /// answer (or a chat start) ends.
    failures: HashMap<(String, ProbeKind), usize>,
    /// Each harness's latest scheduled retry: an answer or a newer retry supersedes a waiting one,
    /// so a timer from an ended streak never spends a try of the next.
    tokens: HashMap<(String, ProbeKind), u64>,
    /// The base's `probe_errors`: each harness's latest failure or refusal, until an answer.
    errors: HashMap<String, String>,
    /// Harnesses whose chat start was refused (sign-in, auth) since their last answer.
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
    /// A background probe of `harness` failed with `reason`: recorded as the base records it; a
    /// transient failure with tries left schedules a retry (the picker shows Checking meanwhile).
    /// `announce`/`changed`: whether the picker's view of it changed.
    pub(crate) fn failed(&mut self, harness: &str, kind: ProbeKind, reason: &str) -> AfterFailure {
        let before = self.view(harness);
        let mut retry = None;
        if self.transient(harness) {
            let count = self.failures.entry((harness.to_owned(), kind)).or_insert(0);
            *count = count.saturating_add(1);
            let n = *count - 1;
            if n < PROBE_RETRY_DELAYS.len() {
                retry = Some(n);
            } else {
                // Past the tries: the next failure (a picker open's reprobe) stands at once too.
                *count = PROBE_RETRY_DELAYS.len() + 1;
            }
        }
        self.between_decide_and_write();
        self.errors.insert(harness.to_owned(), reason.to_owned());
        let changed = before != self.view(harness);
        match retry {
            Some(n) => {
                AfterFailure::Retry { n, token: self.supersede(harness, kind), announce: changed }
            }
            None => AfterFailure::Stands { changed },
        }
    }

    /// `harness` answered (a probe listed, a chat started): its reason goes, as on the base, and
    /// its streak, any scheduled retry and its confirmation end. Whether the view changed.
    /// `kind`: the probe that answered, which ends only its own episode; None: a chat started,
    /// which ends every kind's.
    pub(crate) fn answered(&mut self, harness: &str, kind: Option<ProbeKind>) -> bool {
        let before = self.view(harness);
        for k in kind.map_or(vec![ProbeKind::Acp, ProbeKind::Live], |k| vec![k]) {
            self.failures.remove(&(harness.to_owned(), k));
            self.supersede(harness, k);
        }
        self.confirmed.remove(harness);
        self.errors.remove(harness);
        before != self.view(harness)
    }

    /// A chat start of `harness` was refused (sign-in, auth): recorded as the base records it, and
    /// confirmed, so no retry follows until an answer. Whether the view changed.
    pub(crate) fn refused(&mut self, harness: &str, error: &str) -> bool {
        let before = self.view(harness);
        self.confirmed.insert(harness.to_owned());
        for k in [ProbeKind::Acp, ProbeKind::Live] {
            self.failures.remove(&(harness.to_owned(), k));
            self.supersede(harness, k);
        }
        self.errors.insert(harness.to_owned(), error.to_owned());
        before != self.view(harness)
    }

    /// `harness`'s reason is `error`, as the base records it. Whether the view changed.
    pub(crate) fn record(&mut self, harness: &str, error: &str) -> bool {
        let before = self.view(harness);
        self.errors.insert(harness.to_owned(), error.to_owned());
        before != self.view(harness)
    }

    /// Whether the retry holding `token` is still `harness`'s latest (no answer, no newer retry).
    pub(crate) fn current(&self, harness: &str, kind: ProbeKind, token: u64) -> bool {
        self.tokens.get(&(harness.to_owned(), kind)) == Some(&token)
    }

    /// The picker's view of `harness`: its reason (the base's, but none while a retry is pending),
    /// whether a chat-start refusal confirmed it, and whether a retry is pending (Checking).
    pub(crate) fn view(&self, harness: &str) -> (Option<String>, bool, bool) {
        let checking = self.checking(harness);
        let reason = if checking { None } else { self.errors.get(harness).cloned() };
        (reason, self.confirmed.contains(harness), checking)
    }

    /// The picker's reasons: the base's, but a harness whose retry is pending.
    pub(crate) fn shown_errors(&self) -> HashMap<String, String> {
        self.errors
            .iter()
            .filter(|(h, _)| !self.checking(h))
            .map(|(h, e)| (h.clone(), e.clone()))
            .collect()
    }

    /// The transient failures with no retry pending: a read probes them again after
    /// [`FAILED_REPROBE_AGE`]. Any other keeps the base's `LIVE_MAX_AGE`.
    pub(crate) fn reprobe_soon(&self) -> HashMap<String, String> {
        self.errors
            .iter()
            .filter(|(h, _)| self.transient(h) && !self.checking(h))
            .map(|(h, e)| (h.clone(), e.clone()))
            .collect()
    }

    /// The base's `probe_errors`, as written.
    pub(crate) fn base_errors(&self) -> HashMap<String, String> {
        self.errors.clone()
    }

    /// The one predicate every retry path asks (the 10 s/30 s retries, the 60 s re-probe on read,
    /// the checking state): whether `harness`'s failure may be transient. A confirmed chat-start
    /// refusal (sign-in) is not: it keeps the base's handling until an answer.
    pub(crate) fn transient(&self, harness: &str) -> bool {
        !self.confirmed.contains(harness)
    }

    /// A retry is pending and the latest answer of any kind was a failure: the budget is per
    /// kind, the display is the base's (the latest answer), so a live success shows available
    /// while an ACP episode keeps its count.
    fn checking(&self, harness: &str) -> bool {
        self.transient(harness)
            && self.errors.contains_key(harness)
            && [ProbeKind::Acp, ProbeKind::Live].into_iter().any(|k| {
                self.failures
                    .get(&(harness.to_owned(), k))
                    .is_some_and(|n| *n >= 1 && *n <= PROBE_RETRY_DELAYS.len())
            })
    }

    /// Test only: the tries `kind` has spent in `harness`'s current episode.
    #[cfg(all(test, acpmux_tests_hub))]
    pub(crate) fn attempts(&self, harness: &str, kind: ProbeKind) -> usize {
        self.failures.get(&(harness.to_owned(), kind)).copied().unwrap_or(0)
    }

    fn between_decide_and_write(&mut self) {
        #[cfg(all(test, acpmux_tests_hub))]
        if let Some(TestHook(hook)) = self.hook.take() {
            hook();
        }
    }

    fn supersede(&mut self, harness: &str, kind: ProbeKind) -> u64 {
        let token = self.tokens.entry((harness.to_owned(), kind)).or_insert(0);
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
            // That kind's probe alone: an ACP retry starts no live probe, so no other kind's
            // answer lands in this episode.
            ProbeKind::Acp => hub.probe_acp_models(true, false, only).await,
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
        let after = self.probe_state().failed(harness, kind, &reason);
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
                    let current = hub.probe_state().current(&name, kind, token);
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
    /// `kind`: the probe that answered (its episode ends); None: a chat started (every episode).
    pub(crate) fn probe_answered(&self, harness: &str, kind: Option<ProbeKind>) -> bool {
        self.probe_state().answered(harness, kind)
    }

    /// `harness`'s reason, whether it is a confirmed refusal, and whether it is checking.
    pub(crate) fn probe_view(&self, harness: &str) -> (Option<String>, bool, bool) {
        self.probe_state().view(harness)
    }

    /// Whether no background spare of `harness` starts: the base's `probe_errors` has it.
    pub(crate) fn probe_bars_a_spare(&self, harness: &str) -> bool {
        self.probe_state().errors.contains_key(harness)
    }

    /// Every harness's latest raw probe failure or refusal, as the base recorded it: Harness
    /// Health's sign-in evidence, which a pending picker retry does not hide.
    pub(crate) fn probe_failures_raw(&self) -> HashMap<String, String> {
        self.probe_state().base_errors()
    }

    /// The failed probes a read probes again after [`FAILED_REPROBE_AGE`]: not a confirmed
    /// sign-in refusal, which waits the base's `LIVE_MAX_AGE` like any other answer.
    pub(crate) fn probe_failures_to_reprobe(&self) -> HashMap<String, String> {
        self.probe_state().reprobe_soon()
    }

    /// Every harness's reason as the picker shows it (`probeError`): none while a retry is pending.
    pub(crate) fn probe_errors(&self) -> HashMap<String, String> {
        self.probe_state().shown_errors()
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
        match state.failed("codex", ProbeKind::Acp, "timed out") {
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
        assert_eq!(
            state.failed("codex", ProbeKind::Acp, "timed out"),
            AfterFailure::Stands { changed: true }
        );
        assert_eq!(state.view("codex"), (Some("timed out".into()), false, false));
        // A picker open's reprobe that fails again stands at once: no new retry loop.
        assert_eq!(
            state.failed("codex", ProbeKind::Acp, "timed out"),
            AfterFailure::Stands { changed: false }
        );
        assert!(state.answered("codex", None), "its reason went");
        assert_eq!(state.view("codex"), (None, false, false));
        assert_eq!(retry(&mut state), 0);
        assert!(state.answered("codex", None), "it was checking");
        assert!(!state.answered("codex", None), "nothing left to change");
    }

    /// A confirmed refusal stands through retries and their exhaustion; only an answer clears it.
    #[test]
    fn a_refusal_outlasts_failures_until_an_answer() {
        let mut state = ProbeState::default();
        assert!(state.refused("codex", "Authentication required"));
        // Not transient: no failure schedules a retry or reads as checking; the newest reason shows,
        // as the base publishes it.
        assert_eq!(
            state.failed("codex", ProbeKind::Acp, "timed out"),
            AfterFailure::Stands { changed: true }
        );
        for _ in 0..=PROBE_RETRY_DELAYS.len() + 1 {
            assert_eq!(
                state.failed("codex", ProbeKind::Acp, "timed out"),
                AfterFailure::Stands { changed: false }
            );
            assert_eq!(state.view("codex"), (Some("timed out".into()), true, false));
        }
        assert!(state.answered("codex", None));
        assert_eq!(state.view("codex"), (None, false, false));
    }

    /// A retry timer from a streak that an answer ended never runs in the next streak, and a
    /// newer retry supersedes an older one still waiting.
    #[test]
    fn a_retry_from_an_ended_streak_is_stale() {
        let mut state = ProbeState::default();
        let token =
            |state: &mut ProbeState| match state.failed("codex", ProbeKind::Acp, "timed out") {
                AfterFailure::Retry { token, .. } => token,
                other => panic!("{other:?}"),
            };
        let old = token(&mut state);
        assert!(state.current("codex", ProbeKind::Acp, old));
        state.answered("codex", None);
        assert!(!state.current("codex", ProbeKind::Acp, old), "the answer ended its streak");
        let new = token(&mut state);
        assert!(
            !state.current("codex", ProbeKind::Acp, old),
            "the old timer spends no try of the new streak"
        );
        assert!(state.current("codex", ProbeKind::Acp, new));
        let newer = token(&mut state);
        assert!(
            !state.current("codex", ProbeKind::Acp, new)
                && state.current("codex", ProbeKind::Acp, newer)
        );
        assert!(!state.current("gemini", ProbeKind::Acp, newer), "each harness has its own");
    }

    /// Every event sequence (sign-in refusals, failures with changing reasons, answers): the base's
    /// store is exactly the base's `probe_errors`, and the view equals the base's view whenever no
    /// transient retry is pending.
    #[test]
    fn the_view_is_the_base_s_unless_a_retry_is_pending() {
        #[derive(Clone, Copy, Debug)]
        enum Event {
            Fail(&'static str),
            Refuse(&'static str),
            Answer(Option<ProbeKind>),
        }
        let events = [
            Event::Fail("timed out"),
            Event::Fail("spawn failed"),
            Event::Refuse("Authentication required"),
            Event::Answer(None),
            Event::Answer(Some(ProbeKind::Acp)),
            Event::Answer(Some(ProbeKind::Live)),
        ];
        // Every sequence of up to five events over the six kinds.
        let mut sequences: Vec<Vec<Event>> = vec![vec![]];
        for _ in 0..5 {
            let longer: Vec<Vec<Event>> = sequences
                .iter()
                .filter(|s| s.len() == sequences.last().map_or(0, Vec::len))
                .flat_map(|s| events.iter().map(move |e| [s.clone(), vec![*e]].concat()))
                .collect();
            sequences.extend(longer);
        }
        for seq in &sequences {
            let mut state = ProbeState::default();
            let mut base: HashMap<String, String> = HashMap::new();
            for event in seq {
                match *event {
                    Event::Fail(r) => {
                        state.failed("h", ProbeKind::Acp, r);
                        base.insert("h".into(), r.into());
                    }
                    Event::Refuse(r) => {
                        state.refused("h", r);
                        base.insert("h".into(), r.into());
                    }
                    Event::Answer(kind) => {
                        state.answered("h", kind);
                        base.remove("h");
                    }
                }
                assert_eq!(state.base_errors(), base, "{seq:?}");
                let (reason, _, checking) = state.view("h");
                if checking {
                    assert!(state.transient("h") && reason.is_none(), "{seq:?}");
                } else {
                    assert_eq!(reason.as_ref(), base.get("h"), "{seq:?}");
                }
            }
        }
    }

    /// ACP failures alternating with live successes: the ACP episode takes its tries and no more,
    /// Checking while they run, then Unavailable at the bound; a live answer ends only its own.
    #[test]
    fn acp_failures_between_live_answers_stop_at_the_bound() {
        let mut state = ProbeState::default();
        let mut retries = 0;
        loop {
            let after = state.failed("codex", ProbeKind::Acp, "timed out");
            let pending = matches!(after, AfterFailure::Retry { .. });
            assert_eq!(state.view("codex").2, pending, "Checking only while a retry is pending");
            state.answered("codex", Some(ProbeKind::Live));
            assert_eq!(state.view("codex"), (None, false, false), "a live answer shows available");
            match after {
                AfterFailure::Retry { .. } => retries += 1,
                AfterFailure::Stands { .. } => break,
            }
            assert!(retries <= PROBE_RETRY_DELAYS.len(), "past the bound");
        }
        assert_eq!(retries, PROBE_RETRY_DELAYS.len());
        assert!(!state.view("codex").2, "no Checking past the bound");
        // At the bound the reason stands (Unavailable) until the next answer.
        assert!(matches!(
            state.failed("codex", ProbeKind::Acp, "timed out"),
            AfterFailure::Stands { .. }
        ));
        assert_eq!(state.view("codex"), (Some("timed out".into()), false, false));
        // Only an ACP answer (or a chat start) begins a new ACP episode.
        state.answered("codex", Some(ProbeKind::Acp));
        assert!(matches!(
            state.failed("codex", ProbeKind::Acp, "timed out"),
            AfterFailure::Retry { n: 0, .. }
        ));
    }

    /// A live success after ACP failures shows available (the base's latest answer) and leaves
    /// the ACP episode's count as it was; the next ACP failure shows Checking again.
    #[test]
    fn a_live_answer_shows_available_and_keeps_the_acp_count() {
        let mut state = ProbeState::default();
        state.failed("codex", ProbeKind::Acp, "timed out");
        assert_eq!(state.view("codex"), (None, false, true));
        assert_eq!(state.attempts("codex", ProbeKind::Acp), 1);
        assert!(state.answered("codex", Some(ProbeKind::Live)), "open pickers re-read");
        assert_eq!(state.view("codex"), (None, false, false));
        assert_eq!(state.attempts("codex", ProbeKind::Acp), 1, "the ACP count is unchanged");
        assert!(state.base_errors().is_empty());
        assert!(matches!(
            state.failed("codex", ProbeKind::Acp, "timed out"),
            AfterFailure::Retry { n: 1, .. }
        ));
        assert_eq!(state.view("codex"), (None, false, true));
    }

    #[test]
    fn harnesses_keep_their_own_streaks() {
        let mut state = ProbeState::default();
        state.failed("opencode", ProbeKind::Acp, "timed out");
        assert!(state.view("opencode").2);
        assert!(!state.view("gemini").2);
        assert!(matches!(
            state.failed("gemini", ProbeKind::Acp, "timed out"),
            AfterFailure::Retry { n: 0, .. }
        ));
    }
}
