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
    /// Try again after `PROBE_RETRY_DELAYS[n]`, while `token` is still that kind's one pending
    /// retry; the harness reads as checking meanwhile. `announce`: open pickers re-read (the first
    /// try, or an older reason was removed).
    Retry { n: usize, token: u64, announce: bool },
    /// The failure overlapped this kind's pending retry before it ran (a model refresh, a picker
    /// open's probe): it joined that retry, spent no try and scheduled none. `changed`: the view
    /// changed (its reason was recorded).
    Joined { changed: bool },
    /// Every try failed: the reason stands as `probeError` (`changed`: it is new), and this kind's
    /// pending retry, if any, was invalidated in the same step. A confirmed chat-start refusal
    /// keeps its own reason.
    Stands { changed: bool },
}

/// Where a probe run began: [`ProbeState::started`]'s one argument. Every entry point (daemon
/// start, a model refresh, the 60 s re-probe on read, a catalog change, a fingerprint revalidation,
/// a live-list read, Harness Health's check) is `Fresh`; only a retry's own timer is `Retry`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ProbeOrigin {
    /// A new probe: it starts a new episode with the full retry budget.
    Fresh,
    /// The retry holding this token, after [`ProbeState::fire`] let it run: it stays in its episode.
    Retry(u64),
}

/// One (harness, probe kind)'s retry episode: the only place its retry state lives.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
struct Episode {
    /// The latest probe run in this episode. A late result from an older overlapping run is stale.
    generation: u64,
    /// The failures this episode counted: its first, then each retry's (capped one past the tries).
    count: usize,
    /// The episode's one pending retry, while it may still run.
    pending: Option<u64>,
    /// Whether that retry's probe has started: its failure counts. Before it starts, a failure
    /// of the same kind overlaps it and joins it.
    fired: bool,
    /// The probe runs of this kind started and not yet ended ([`ProbeRun`]): Checking while any
    /// runs, until its own result.
    running: usize,
}

/// Every harness's probe state behind the hub's one `probe_state` lock. `errors` is the base's
/// `probe_errors`, written exactly as the base writes it: every probe failure and chat-start refusal
/// records its reason, an answer removes it. Harness Health, warm-spare admission and the views read
/// it. The rest is a pure overlay for the picker.
///
/// One reducer per (harness, probe kind), [`Episode`], owns all retry state: the budget count, the
/// single pending-retry token and, with `errors`, the shown status. Every event is one method under
/// that lock: ProbeStarted (`started`, at every probe's start, whatever began it: a fresh probe
/// resets the episode and reads as Checking), its end (`ended`), a failure (`failed`: retry, join
/// or exhaust), a retry timer going off (`fire`), an answer
/// (`answered`), a chat-start refusal (`refused`). Exhaustion clears the pending token in the
/// same transition; a failure that overlaps a pending retry joins it and counts nothing; a retry
/// whose token is no longer pending does nothing. So, for every order of events
/// (`random_interleavings_keep_the_retry_invariants`): Unavailable never shows while a retry is
/// pending, no retry runs after exhaustion, no kind runs more than [`PROBE_RETRY_DELAYS`] retries
/// per episode, a fresh probe always gets the full budget and reads as Checking until its own
/// result, and the view is the base's whenever no retry is pending and no probe runs. The fields
/// are private to this module: no caller writes probe state but through these events.
#[derive(Debug, Default)]
pub(crate) struct ProbeState {
    episodes: HashMap<(String, ProbeKind), Episode>,
    /// The last token handed out: tokens never repeat, so no ended episode's timer matches a newer.
    last_token: u64,
    /// The latest probe run id. Unlike retry tokens, this advances for every fresh or retry run.
    last_generation: u64,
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
    /// A background probe of `harness` failed with `reason`: recorded as the base records it. A
    /// transient failure schedules a retry while tries remain (the picker shows Checking), joins
    /// a retry still waiting to run, or exhausts the episode, which ends its pending retry.
    pub(crate) fn failed(&mut self, harness: &str, kind: ProbeKind, reason: &str) -> AfterFailure {
        enum Next {
            Retry(usize),
            Join,
            Exhaust,
            Stand,
        }
        let before = self.view(harness);
        let key = (harness.to_owned(), kind);
        let episode = self.episodes.get(&key).copied().unwrap_or_default();
        let running = episode.running;
        let next = if !self.transient(harness) {
            Next::Stand
        } else if episode.pending.is_some() && !episode.fired {
            Next::Join
        } else if episode.count < PROBE_RETRY_DELAYS.len() {
            Next::Retry(episode.count)
        } else {
            Next::Exhaust
        };
        self.between_decide_and_write();
        self.errors.insert(harness.to_owned(), reason.to_owned());
        match next {
            Next::Retry(n) => {
                self.last_token = self.last_token.wrapping_add(1);
                let token = self.last_token;
                self.episodes.insert(
                    key,
                    Episode {
                        generation: episode.generation,
                        count: n + 1,
                        pending: Some(token),
                        fired: false,
                        running,
                    },
                );
                AfterFailure::Retry { n, token, announce: before != self.view(harness) }
            }
            Next::Join => AfterFailure::Joined { changed: before != self.view(harness) },
            Next::Exhaust => {
                // The token goes in this same step: a timer still waiting finds it gone.
                let spent = PROBE_RETRY_DELAYS.len() + 1;
                self.episodes.insert(
                    key,
                    Episode {
                        generation: episode.generation,
                        count: spent,
                        pending: None,
                        fired: false,
                        running,
                    },
                );
                AfterFailure::Stands { changed: before != self.view(harness) }
            }
            Next::Stand => AfterFailure::Stands { changed: before != self.view(harness) },
        }
    }

    /// ProbeStarted: a probe of `harness`'s `kind` begins. A fresh one (every entry point but a
    /// retry's own timer) resets the episode: no count, no pending retry, so it gets the full
    /// budget, and any older retry still waiting is stale. Either way the harness reads as
    /// Checking (unless a sign-in refusal confirmed it) until this run ends. Whether the view
    /// changed.
    pub(crate) fn started(&mut self, harness: &str, kind: ProbeKind, origin: ProbeOrigin) -> bool {
        self.started_with_generation(harness, kind, origin).0
    }

    /// Starts a probe and returns its generation so its result can be fenced against a newer
    /// overlapping fresh probe of the same harness and kind.
    pub(crate) fn started_with_generation(
        &mut self,
        harness: &str,
        kind: ProbeKind,
        origin: ProbeOrigin,
    ) -> (bool, u64) {
        let before = self.view(harness);
        let episode = self.episodes.entry((harness.to_owned(), kind)).or_default();
        let own = matches!(origin, ProbeOrigin::Retry(token)
            if episode.pending == Some(token) && episode.fired);
        self.last_generation = self.last_generation.wrapping_add(1);
        let generation = self.last_generation;
        let running = episode.running;
        if !own {
            *episode = Episode { generation, running, ..Episode::default() };
        } else {
            episode.generation = generation;
        }
        episode.running += 1;
        (before != self.view(harness), generation)
    }

    /// A probe run that [`Self::started`] ended, after its result (or cancelled). Whether the view
    /// changed: an exhausted episode shows Unavailable once its last run ends.
    pub(crate) fn ended(&mut self, harness: &str, kind: ProbeKind) -> bool {
        let before = self.view(harness);
        if let Some(episode) = self.episodes.get_mut(&(harness.to_owned(), kind)) {
            episode.running = episode.running.saturating_sub(1);
        }
        before != self.view(harness)
    }

    /// Ends `kind`'s episode of `harness`: no count, no pending retry; its running probes stay.
    fn reset(&mut self, harness: &str, kind: ProbeKind) {
        if let Some(episode) = self.episodes.get_mut(&(harness.to_owned(), kind)) {
            *episode = Episode {
                generation: episode.generation,
                running: episode.running,
                ..Episode::default()
            };
        }
    }

    /// Applies a failure only if it belongs to the latest run of this episode.
    pub(crate) fn failed_for_generation(
        &mut self,
        harness: &str,
        kind: ProbeKind,
        generation: u64,
        reason: &str,
    ) -> Option<AfterFailure> {
        (self.episode(harness, kind).generation == generation)
            .then(|| self.failed(harness, kind, reason))
    }

    /// The retry holding `token` is due: it runs (true) only while it is still its kind's pending
    /// retry and has not run, and from then on its failure counts. Stale: it does nothing.
    pub(crate) fn fire(&mut self, harness: &str, kind: ProbeKind, token: u64) -> bool {
        match self.episodes.get_mut(&(harness.to_owned(), kind)) {
            Some(episode) if episode.pending == Some(token) && !episode.fired => {
                episode.fired = true;
                true
            }
            _ => false,
        }
    }

    /// A retry was selected but its probe could not be scheduled (for example launches are
    /// disabled or the harness disappeared). Clear only that token so it cannot leave the picker
    /// in Checking forever; a later fresh read may start a new episode.
    pub(crate) fn cancel_retry(&mut self, harness: &str, kind: ProbeKind, token: u64) -> bool {
        let before = self.view(harness);
        if let Some(episode) = self.episodes.get_mut(&(harness.to_owned(), kind))
            && episode.pending == Some(token)
        {
            episode.pending = None;
            episode.fired = false;
        }
        before != self.view(harness)
    }

    /// `harness` answered (a probe listed, a chat started): its reason goes, as on the base, and
    /// its episode, any pending retry and its confirmation end. Whether the view changed.
    /// `kind`: the probe that answered, which ends only its own episode; None: a chat started,
    /// which ends every kind's.
    pub(crate) fn answered(&mut self, harness: &str, kind: Option<ProbeKind>) -> bool {
        let before = self.view(harness);
        for k in kind.map_or(vec![ProbeKind::Acp, ProbeKind::Live], |k| vec![k]) {
            self.reset(harness, k);
        }
        self.confirmed.remove(harness);
        self.errors.remove(harness);
        before != self.view(harness)
    }

    /// Applies an answer only if it belongs to the latest run of this episode.
    pub(crate) fn answered_for_generation(
        &mut self,
        harness: &str,
        kind: ProbeKind,
        generation: u64,
    ) -> bool {
        if self.episode(harness, kind).generation != generation {
            return false;
        }
        self.answered(harness, Some(kind))
    }

    /// A chat start of `harness` was refused (sign-in, auth): recorded as the base records it, and
    /// confirmed, so no retry follows until an answer. Whether the view changed.
    pub(crate) fn refused(&mut self, harness: &str, error: &str) -> bool {
        let before = self.view(harness);
        self.confirmed.insert(harness.to_owned());
        for k in [ProbeKind::Acp, ProbeKind::Live] {
            self.reset(harness, k);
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

    /// Test only: whether `token` is still `kind`'s pending retry for `harness` (no answer, no
    /// exhaustion).
    #[cfg(all(test, acpmux_tests_hub))]
    pub(crate) fn current(&self, harness: &str, kind: ProbeKind, token: u64) -> bool {
        self.episode(harness, kind).pending == Some(token)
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

    /// A retry of some kind is pending or a probe runs, and the latest answer of any kind was a
    /// failure: the
    /// budget is per kind, the display is the base's (the latest answer), so a live success shows
    /// available while an ACP episode keeps its count.
    fn checking(&self, harness: &str) -> bool {
        self.transient(harness) && self.errors.contains_key(harness) && self.active(harness)
    }

    /// Whether any kind of `harness` has a retry pending or a probe running.
    fn active(&self, harness: &str) -> bool {
        [ProbeKind::Acp, ProbeKind::Live].into_iter().any(|k| {
            let episode = self.episode(harness, k);
            episode.pending.is_some() || episode.running > 0
        })
    }

    fn episode(&self, harness: &str, kind: ProbeKind) -> Episode {
        self.episodes.get(&(harness.to_owned(), kind)).copied().unwrap_or_default()
    }

    /// Test only: the failures `kind` has counted in `harness`'s current episode.
    #[cfg(all(test, acpmux_tests_hub))]
    pub(crate) fn attempts(&self, harness: &str, kind: ProbeKind) -> usize {
        self.episode(harness, kind).count
    }

    /// Test only: `kind`'s pending retry of `harness` starts, as its timer would.
    #[cfg(all(test, acpmux_tests_hub))]
    pub(crate) fn fire_pending(&mut self, harness: &str, kind: ProbeKind) -> bool {
        match self.episode(harness, kind).pending {
            Some(token) => self.fire(harness, kind, token),
            None => false,
        }
    }

    fn between_decide_and_write(&mut self) {
        #[cfg(all(test, acpmux_tests_hub))]
        if let Some(TestHook(hook)) = self.hook.take() {
            hook();
        }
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
    token: u64,
) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send>> {
    Box::pin(async move {
        let only = Some(std::collections::BTreeSet::from([name]));
        match kind {
            // That kind's probe alone: an ACP retry starts no live probe, so no other kind's
            // answer lands in this episode. Its token makes its start its episode's own.
            ProbeKind::Acp => hub.probe_acp_models(true, false, only, Some(token)).await,
            ProbeKind::Live => hub.probe_live_models_from(false, only, Some(token)).await,
        }
    })
}

/// One probe run, from its ProbeStarted to its end: dropped when the probe's task ends (result,
/// error, timeout or cancellation), it ends the run, so no path leaves a harness Checking.
pub(crate) struct ProbeRun {
    hub: Arc<Hub>,
    harness: String,
    kind: ProbeKind,
    generation: u64,
}

impl ProbeRun {
    pub(crate) fn generation(&self) -> u64 {
        self.generation
    }
}

impl Drop for ProbeRun {
    fn drop(&mut self) {
        let changed = self.hub.probe_state().ended(&self.harness, self.kind);
        // Open pickers re-read (an exhausted episode now shows Unavailable). Not at runtime end.
        if changed && tokio::runtime::Handle::try_current().is_ok() {
            let hub = self.hub.clone();
            self.hub.scope.spawn_named("model-probe-ended", async move {
                hub.announce_harnesses().await;
            });
        }
    }
}

impl Hub {
    /// ProbeStarted: every probe task's first step (`probe_models_kinds`, `probe_live_models_from`),
    /// whatever began it. Hold the returned run until the probe's result is recorded.
    pub(super) async fn probe_started(
        self: &Arc<Self>,
        harness: &str,
        kind: ProbeKind,
        origin: ProbeOrigin,
    ) -> ProbeRun {
        let (changed, generation) =
            self.probe_state().started_with_generation(harness, kind, origin);
        let run = ProbeRun { hub: self.clone(), harness: harness.to_owned(), kind, generation };
        if changed {
            self.announce_harnesses().await;
        }
        run
    }

    /// The probe state's one lock; every transition is one `ProbeState` call under it.
    pub(crate) fn probe_state(&self) -> std::sync::MutexGuard<'_, ProbeState> {
        self.probe_state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn probe_run_is_current(
        &self,
        harness: &str,
        kind: ProbeKind,
        generation: u64,
    ) -> bool {
        self.probe_state().episode(harness, kind).generation == generation
    }

    /// A background probe of `harness` failed with `reason`: retried after a wait while tries
    /// remain (the harness reads as checking, its last good list still served), else recorded.
    pub(super) async fn probe_failed(
        self: &Arc<Self>,
        harness: &str,
        reason: String,
        kind: ProbeKind,
        generation: u64,
    ) {
        self.probe_failed_after(harness, reason, kind, generation, PROBE_RETRY_DELAYS).await;
    }

    pub(super) async fn probe_failed_after(
        self: &Arc<Self>,
        harness: &str,
        reason: String,
        kind: ProbeKind,
        generation: u64,
        delays: [Duration; 2],
    ) {
        // Decided and written in one step (the guard drops at the end of this statement).
        let Some(after) =
            self.probe_state().failed_for_generation(harness, kind, generation, &reason)
        else {
            return;
        };
        match after {
            AfterFailure::Stands { changed } | AfterFailure::Joined { changed } => {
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
                    // An answer or exhaustion since: this one is stale and does nothing.
                    let fire = hub.probe_state().fire(&name, kind, token);
                    if fire {
                        retry_probe(hub, name, kind, token).await;
                    }
                });
            }
        }
    }

    /// A retry token could not be scheduled because its launch target disappeared or probing was
    /// disabled. Remove it and announce the resulting Unavailable/ready view instead of leaving
    /// a permanent Checking state.
    pub(super) async fn cancel_probe_retry(&self, harness: &str, kind: ProbeKind, token: u64) {
        if self.probe_state().cancel_retry(harness, kind, token) {
            self.announce_harnesses().await;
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

    pub(crate) fn probe_answered_for_generation(
        &self,
        harness: &str,
        kind: ProbeKind,
        generation: u64,
    ) -> bool {
        self.probe_state().answered_for_generation(harness, kind, generation)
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
    /// Test only: `kind`'s pending retry of `harness` runs (as its timer would) and fails.
    pub(crate) async fn retry_failed_after(
        self: &Arc<Self>,
        harness: &str,
        reason: String,
        kind: ProbeKind,
        delays: [Duration; 2],
    ) {
        self.probe_state().fire_pending(harness, kind);
        let generation = self.probe_state().episode(harness, kind).generation;
        self.probe_failed_after(harness, reason, kind, generation, delays).await;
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

    /// A failure of `codex`'s ACP probe after its pending retry (if any) ran, as the timer runs it.
    fn fail(state: &mut ProbeState) -> AfterFailure {
        state.fire_pending("codex", ProbeKind::Acp);
        state.failed("codex", ProbeKind::Acp, "timed out")
    }

    fn retry(state: &mut ProbeState) -> usize {
        match fail(state) {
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
        assert_eq!(fail(&mut state), AfterFailure::Stands { changed: true });
        assert_eq!(state.view("codex"), (Some("timed out".into()), false, false));
        // A picker open's reprobe that fails again stands at once: no new retry loop.
        assert_eq!(fail(&mut state), AfterFailure::Stands { changed: false });
        assert!(state.answered("codex", None), "its reason went");
        assert_eq!(state.view("codex"), (None, false, false));
        assert_eq!(retry(&mut state), 0);
        assert!(state.answered("codex", None), "it was checking");
        assert!(!state.answered("codex", None), "nothing left to change");
    }

    /// Codex on 7cd93113: a model refresh that fails while a retry waits must not spend the
    /// budget and show Unavailable with that retry still queued. It joins the waiting retry.
    #[test]
    fn a_refresh_failing_while_a_retry_waits_joins_it() {
        let mut state = ProbeState::default();
        let token = match state.failed("codex", ProbeKind::Acp, "timed out") {
            AfterFailure::Retry { n: 0, token, .. } => token,
            other => panic!("{other:?}"),
        };
        for _ in 0..5 {
            assert_eq!(
                state.failed("codex", ProbeKind::Acp, "spawn failed"),
                AfterFailure::Joined { changed: false }
            );
            assert_eq!(state.view("codex"), (None, false, true), "Checking, never Unavailable");
            assert_eq!(state.attempts("codex", ProbeKind::Acp), 1, "no try spent");
        }
        assert_eq!(state.base_errors()["codex"], "spawn failed", "recorded as the base does");
        assert!(state.fire("codex", ProbeKind::Acp, token), "the queued retry still runs");
        assert!(!state.fire("codex", ProbeKind::Acp, token), "once");
    }

    #[test]
    fn cancelling_an_unscheduled_retry_ends_checking_without_losing_the_reason() {
        let mut state = ProbeState::default();
        let token = match state.failed("codex", ProbeKind::Acp, "timed out") {
            AfterFailure::Retry { token, .. } => token,
            other => panic!("{other:?}"),
        };
        assert_eq!(state.view("codex"), (None, false, true));
        assert!(state.cancel_retry("codex", ProbeKind::Acp, token));
        assert_eq!(state.view("codex"), (Some("timed out".into()), false, false));
        assert!(!state.fire("codex", ProbeKind::Acp, token));
    }

    /// Exhaustion invalidates the pending retry in the same step: a timer from before it does
    /// nothing.
    #[test]
    fn no_retry_runs_after_exhaustion() {
        let mut state = ProbeState::default();
        let mut tokens = vec![];
        loop {
            match fail(&mut state) {
                AfterFailure::Retry { token, .. } => tokens.push(token),
                AfterFailure::Stands { .. } => break,
                other => panic!("{other:?}"),
            }
        }
        // The last retry ran and failed, then a refresh's failure (or this one) exhausted it.
        assert_eq!(tokens.len(), PROBE_RETRY_DELAYS.len());
        for token in tokens {
            assert!(!state.current("codex", ProbeKind::Acp, token));
            assert!(!state.fire("codex", ProbeKind::Acp, token), "no retry after exhaustion");
        }
        assert_eq!(state.view("codex"), (Some("timed out".into()), false, false));
    }

    /// A confirmed refusal stands through retries and their exhaustion; only an answer clears it.
    #[test]
    fn a_refusal_outlasts_failures_until_an_answer() {
        let mut state = ProbeState::default();
        assert!(state.refused("codex", "Authentication required"));
        // Not transient: no failure schedules a retry or reads as checking; the newest reason shows,
        // as the base publishes it.
        assert_eq!(fail(&mut state), AfterFailure::Stands { changed: true });
        for _ in 0..=PROBE_RETRY_DELAYS.len() + 1 {
            assert_eq!(fail(&mut state), AfterFailure::Stands { changed: false });
            assert_eq!(state.view("codex"), (Some("timed out".into()), true, false));
        }
        assert!(state.answered("codex", None));
        assert_eq!(state.view("codex"), (None, false, false));
    }

    /// A retry timer from an episode that an answer ended never runs in the next episode, and a
    /// newer retry supersedes an older one.
    #[test]
    fn a_retry_from_an_ended_streak_is_stale() {
        let mut state = ProbeState::default();
        let token = |state: &mut ProbeState| match fail(state) {
            AfterFailure::Retry { token, .. } => token,
            other => panic!("{other:?}"),
        };
        let old = token(&mut state);
        assert!(state.current("codex", ProbeKind::Acp, old));
        state.answered("codex", None);
        assert!(!state.current("codex", ProbeKind::Acp, old), "the answer ended its streak");
        let new = token(&mut state);
        assert!(!state.fire("codex", ProbeKind::Acp, old), "the old timer spends no try");
        assert!(state.current("codex", ProbeKind::Acp, new));
        let newer = token(&mut state);
        assert!(
            !state.current("codex", ProbeKind::Acp, new)
                && state.current("codex", ProbeKind::Acp, newer)
        );
        assert!(!state.current("gemini", ProbeKind::Acp, newer), "each harness has its own");
    }

    /// The events of one harness's probes, in any order.
    #[derive(Clone, Copy, Debug)]
    enum Event {
        /// A probe of that kind failed: a retry's, a model refresh's or a picker open's.
        Fail(ProbeKind, &'static str),
        /// A chat start was refused (sign-in).
        Refuse,
        /// A probe of that kind listed (Some), or a chat started (None).
        Answer(Option<ProbeKind>),
        /// A retry timer of that kind went off: its latest token (true) or an older one.
        Fire(ProbeKind, bool),
        /// ProbeStarted of that kind: a fresh probe (true: any entry point, also after
        /// exhaustion) or the retry holding the latest token.
        Start(ProbeKind, bool),
        /// A run of that kind ended (only while one runs).
        End(ProbeKind),
    }

    /// Steps `events` through a state and checks the invariants after every step.
    fn check_interleaving(events: &[Event], pick: &mut dyn FnMut(usize) -> usize) {
        let len = PROBE_RETRY_DELAYS.len();
        let kinds = [ProbeKind::Acp, ProbeKind::Live];
        let mut state = ProbeState::default();
        let mut base: Option<String> = None;
        let mut confirmed = false;
        // Per kind: every token handed out, the ones that may never run again (exhausted or
        // ended), and the retries run in the current episode.
        let mut issued: HashMap<ProbeKind, Vec<u64>> = HashMap::new();
        let mut dead: std::collections::HashSet<u64> = Default::default();
        let mut runs: HashMap<ProbeKind, usize> = HashMap::new();
        // Per kind: probe runs started and not ended, and whether a fresh start's episode has
        // seen no failure yet (its next transient failure must get the full budget).
        let mut open: HashMap<ProbeKind, usize> = HashMap::new();
        let mut fresh: HashMap<ProbeKind, bool> = HashMap::new();
        let end = |kind: ProbeKind,
                   issued: &HashMap<ProbeKind, Vec<u64>>,
                   dead: &mut std::collections::HashSet<u64>,
                   runs: &mut HashMap<ProbeKind, usize>,
                   reset: bool| {
            dead.extend(issued.get(&kind).into_iter().flatten().copied());
            if reset {
                runs.insert(kind, 0);
            }
        };
        for (step, event) in events.iter().enumerate() {
            let at = || format!("step {step} of {events:?}");
            match *event {
                Event::Fail(kind, reason) => {
                    let after = state.failed("h", kind, reason);
                    if fresh.insert(kind, false) == Some(true) && !confirmed {
                        assert!(
                            matches!(after, AfterFailure::Retry { n: 0, .. }),
                            "a fresh episode without its full budget: {after:?} {}",
                            at()
                        );
                    }
                    base = Some(reason.into());
                    match after {
                        AfterFailure::Retry { token, .. } => {
                            assert!(!dead.contains(&token), "a reused token: {}", at());
                            issued.entry(kind).or_default().push(token);
                        }
                        AfterFailure::Stands { .. } => {
                            end(kind, &issued, &mut dead, &mut runs, false);
                        }
                        AfterFailure::Joined { .. } => {}
                    }
                }
                Event::Refuse => {
                    state.refused("h", "Authentication required");
                    base = Some("Authentication required".into());
                    confirmed = true;
                    for k in kinds {
                        end(k, &issued, &mut dead, &mut runs, true);
                    }
                }
                Event::Answer(kind) => {
                    state.answered("h", kind);
                    base = None;
                    confirmed = false;
                    for k in kind.map_or(kinds.to_vec(), |k| vec![k]) {
                        end(k, &issued, &mut dead, &mut runs, true);
                    }
                }
                Event::Fire(kind, latest) => {
                    let tokens = issued.get(&kind).cloned().unwrap_or_default();
                    if tokens.is_empty() {
                        continue;
                    }
                    let token =
                        if latest { tokens[tokens.len() - 1] } else { tokens[pick(tokens.len())] };
                    let ran = state.fire("h", kind, token);
                    if ran {
                        assert!(!dead.contains(&token), "a retry ran after exhaustion: {}", at());
                        let n = runs.entry(kind).or_default();
                        *n += 1;
                        assert!(*n <= len, "{n} retries of {kind:?} past the bound: {}", at());
                    }
                }
                Event::Start(kind, is_fresh) => {
                    let latest = issued.get(&kind).and_then(|t| t.last().copied());
                    let origin = match (is_fresh, latest) {
                        (false, Some(token)) => ProbeOrigin::Retry(token),
                        _ => ProbeOrigin::Fresh,
                    };
                    let own = matches!(origin, ProbeOrigin::Retry(token)
                        if state.episode("h", kind).pending == Some(token)
                            && state.episode("h", kind).fired);
                    state.started("h", kind, origin);
                    *open.entry(kind).or_default() += 1;
                    if !own {
                        end(kind, &issued, &mut dead, &mut runs, true);
                        fresh.insert(kind, true);
                        assert_eq!(state.attempts("h", kind), 0, "not a fresh episode: {}", at());
                        assert_eq!(state.episode("h", kind).pending, None, "{}", at());
                    }
                    if !confirmed && base.is_some() {
                        assert_eq!(state.view("h"), (None, false, true), "not Checking: {}", at());
                    }
                }
                Event::End(kind) => {
                    let n = open.entry(kind).or_default();
                    if *n == 0 {
                        continue;
                    }
                    *n -= 1;
                    state.ended("h", kind);
                }
            }
            for kind in kinds {
                assert!(state.attempts("h", kind) <= len + 1, "{}", at());
            }
            assert_eq!(state.base_errors().get("h"), base.as_ref(), "{}", at());
            let pending = kinds.into_iter().any(|k| state.episode("h", k).pending.is_some());
            let running = open.values().any(|n| *n > 0);
            let view = state.view("h");
            if (pending || running) && !confirmed {
                assert!(view.0.is_none(), "Unavailable while probing: {}", at());
                assert_eq!(
                    view.2,
                    base.is_some(),
                    "a failed harness probing reads Checking: {}",
                    at()
                );
            } else if confirmed {
                assert_eq!(view, (base.clone(), true, false), "a refusal stands: {}", at());
            } else {
                assert_eq!(view, (base.clone(), confirmed, false), "not the base's: {}", at());
            }
        }
    }

    /// Every order of failures, retry starts (current or stale tokens), answers of either kind and
    /// chat-start refusals, 20,000 seeded random interleavings of up to 40 events: after every
    /// step, Unavailable never shows while a retry is pending, no retry runs after exhaustion, no
    /// kind runs more than `PROBE_RETRY_DELAYS.len()` retries per episode, and the view equals the
    /// base's whenever no retry is pending.
    #[test]
    fn random_interleavings_keep_the_retry_invariants() {
        // xorshift64*, fixed seed: every run checks the same cases; a failure names its sequence.
        let mut seed: u64 = 0x8113_6C0D_E5EE_D001;
        let mut next = move |bound: usize| -> usize {
            seed ^= seed >> 12;
            seed ^= seed << 25;
            seed ^= seed >> 27;
            (seed.wrapping_mul(0x2545_F491_4F6C_DD1D) >> 33) as usize % bound
        };
        let kind = |n: usize| if n % 2 == 0 { ProbeKind::Acp } else { ProbeKind::Live };
        for _ in 0..20_000 {
            let steps = 1 + next(40);
            let events: Vec<Event> = (0..steps)
                .map(|_| match next(14) {
                    0..=2 => Event::Fail(kind(next(2)), ["timed out", "spawn failed"][next(2)]),
                    3..=5 => Event::Fire(kind(next(2)), next(4) != 0),
                    6 => Event::Refuse,
                    7 => Event::Answer(None),
                    8..=9 => Event::Answer(Some(kind(next(2)))),
                    10..=11 => Event::Start(kind(next(2)), next(2) == 0),
                    _ => Event::End(kind(next(2))),
                })
                .collect();
            check_interleaving(&events, &mut next);
        }
    }

    /// Every event sequence (sign-in refusals, failures with changing reasons, answers): the base's
    /// store is exactly the base's `probe_errors`, and the view equals the base's view whenever no
    /// transient retry is pending.
    #[test]
    fn the_view_is_the_base_s_unless_a_retry_is_pending() {
        let events = [
            Event::Fail(ProbeKind::Acp, "timed out"),
            Event::Fail(ProbeKind::Acp, "spawn failed"),
            Event::Fire(ProbeKind::Acp, true),
            Event::Refuse,
            Event::Answer(None),
            Event::Answer(Some(ProbeKind::Acp)),
            Event::Answer(Some(ProbeKind::Live)),
            Event::Start(ProbeKind::Acp, true),
            Event::Start(ProbeKind::Acp, false),
            Event::End(ProbeKind::Acp),
        ];
        // Every sequence of up to five events over the ten kinds.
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
            check_interleaving(seq, &mut |n| n - 1);
        }
    }

    /// ACP failures alternating with live successes: the ACP episode takes its tries and no more,
    /// Checking while they run, then Unavailable at the bound; a live answer ends only its own.
    #[test]
    fn acp_failures_between_live_answers_stop_at_the_bound() {
        let mut state = ProbeState::default();
        let mut retries = 0;
        loop {
            let after = fail(&mut state);
            let pending = matches!(after, AfterFailure::Retry { .. });
            assert_eq!(state.view("codex").2, pending, "Checking only while a retry is pending");
            state.answered("codex", Some(ProbeKind::Live));
            assert_eq!(state.view("codex"), (None, false, false), "a live answer shows available");
            match after {
                AfterFailure::Retry { .. } => retries += 1,
                AfterFailure::Stands { .. } => break,
                other => panic!("{other:?}"),
            }
            assert!(retries <= PROBE_RETRY_DELAYS.len(), "past the bound");
        }
        assert_eq!(retries, PROBE_RETRY_DELAYS.len());
        assert!(!state.view("codex").2, "no Checking past the bound");
        // At the bound the reason stands (Unavailable) until the next answer.
        assert!(matches!(fail(&mut state), AfterFailure::Stands { .. }));
        assert_eq!(state.view("codex"), (Some("timed out".into()), false, false));
        // Only an ACP answer (or a chat start) begins a new ACP episode.
        state.answered("codex", Some(ProbeKind::Acp));
        assert!(matches!(fail(&mut state), AfterFailure::Retry { n: 0, .. }));
    }

    /// A live success after ACP failures shows available (the base's latest answer) and leaves
    /// the ACP episode's count as it was; the next ACP failure shows Checking again.
    #[test]
    fn a_live_answer_shows_available_and_keeps_the_acp_count() {
        let mut state = ProbeState::default();
        fail(&mut state);
        assert_eq!(state.view("codex"), (None, false, true));
        assert_eq!(state.attempts("codex", ProbeKind::Acp), 1);
        assert!(state.answered("codex", Some(ProbeKind::Live)), "open pickers re-read");
        assert_eq!(state.view("codex"), (None, false, false));
        assert_eq!(state.attempts("codex", ProbeKind::Acp), 1, "the ACP count is unchanged");
        assert!(state.base_errors().is_empty());
        assert!(matches!(fail(&mut state), AfterFailure::Retry { n: 1, .. }));
        assert_eq!(state.view("codex"), (None, false, true));
    }

    /// Codex on bb17eb7c: after exhaustion, the 60 s re-probe on read (like every other entry
    /// point) starts with ProbeStarted: Checking at once, and a fresh episode with the full budget.
    #[test]
    fn a_fresh_probe_after_exhaustion_reads_checking_with_the_full_budget() {
        let mut state = ProbeState::default();
        while !matches!(fail(&mut state), AfterFailure::Stands { .. }) {}
        assert_eq!(state.view("codex"), (Some("timed out".into()), false, false));
        assert!(state.started("codex", ProbeKind::Acp, ProbeOrigin::Fresh), "announced");
        assert_eq!(state.view("codex"), (None, false, true), "Checking until its result");
        assert_eq!(state.attempts("codex", ProbeKind::Acp), 0);
        let token = match state.failed("codex", ProbeKind::Acp, "timed out") {
            AfterFailure::Retry { n: 0, token, .. } => token,
            other => panic!("{other:?}"),
        };
        assert!(!state.ended("codex", ProbeKind::Acp), "its retry keeps it Checking");
        assert!(state.fire("codex", ProbeKind::Acp, token));
        assert!(!state.started("codex", ProbeKind::Acp, ProbeOrigin::Retry(token)));
        assert_eq!(state.attempts("codex", ProbeKind::Acp), 1, "its own retry keeps the episode");
        assert!(matches!(
            state.failed("codex", ProbeKind::Acp, "timed out"),
            AfterFailure::Retry { n: 1, .. }
        ));
        state.ended("codex", ProbeKind::Acp);
        // The last retry runs, fails, and exhausts: Checking until that run ends.
        state.fire_pending("codex", ProbeKind::Acp);
        state.started("codex", ProbeKind::Acp, ProbeOrigin::Fresh);
        assert!(
            matches!(
                state.failed("codex", ProbeKind::Acp, "timed out"),
                AfterFailure::Retry { n: 0, .. }
            ),
            "a fresh start, not the retry's own: a new episode"
        );
        assert!(!state.ended("codex", ProbeKind::Acp));
        // A confirmed refusal stays Unavailable through a fresh probe.
        state.refused("codex", "Authentication required");
        assert!(!state.started("codex", ProbeKind::Acp, ProbeOrigin::Fresh));
        assert_eq!(state.view("codex"), (Some("Authentication required".into()), true, false));
    }

    #[test]
    fn a_late_result_from_an_overlapping_probe_is_ignored() {
        let mut state = ProbeState::default();
        let (_, old) = state.started_with_generation("codex", ProbeKind::Acp, ProbeOrigin::Fresh);
        assert!(matches!(
            state.failed_for_generation("codex", ProbeKind::Acp, old, "timed out"),
            Some(AfterFailure::Retry { n: 0, .. })
        ));
        let (_, current) =
            state.started_with_generation("codex", ProbeKind::Acp, ProbeOrigin::Fresh);
        assert_ne!(old, current);
        assert!(!state.answered_for_generation("codex", ProbeKind::Acp, old));
        assert!(
            state.failed_for_generation("codex", ProbeKind::Acp, old, "spawn failed").is_none()
        );
        assert_eq!(state.view("codex"), (None, false, true));
        assert!(state.answered_for_generation("codex", ProbeKind::Acp, current));
        assert_eq!(state.view("codex"), (None, false, false));
    }

    /// A failing run that exhausts its episode keeps Checking until it ends, then Unavailable.
    #[test]
    fn an_exhausting_run_reads_checking_until_it_ends() {
        let mut state = ProbeState::default();
        state.failed("codex", ProbeKind::Acp, "timed out");
        state.failed("codex", ProbeKind::Acp, "timed out");
        state.fire_pending("codex", ProbeKind::Acp);
        let token = state.episode("codex", ProbeKind::Acp).pending.unwrap();
        state.started("codex", ProbeKind::Acp, ProbeOrigin::Retry(token));
        retry(&mut state);
        state.ended("codex", ProbeKind::Acp);
        let token = state.episode("codex", ProbeKind::Acp).pending.unwrap();
        assert!(state.fire("codex", ProbeKind::Acp, token));
        state.started("codex", ProbeKind::Acp, ProbeOrigin::Retry(token));
        assert_eq!(
            state.failed("codex", ProbeKind::Acp, "timed out"),
            AfterFailure::Stands { changed: false }
        );
        assert_eq!(state.view("codex"), (None, false, true), "its run has not ended");
        assert!(state.ended("codex", ProbeKind::Acp), "open pickers re-read");
        assert_eq!(state.view("codex"), (Some("timed out".into()), false, false));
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
