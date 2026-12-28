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
//! A probe that fails for a sign-in or a missing provider key (`recovery::probe_needs_person`:
//! Kiro's and Grok's "Authentication required", "Connect OpenRouter in Models") is no transient
//! failure either: the agent answers every try the same way at once. It stands at once, so the
//! picker offers Sign In instead of Checking…, and a picker read probes it again after
//! [`FAILED_REPROBE_AGE`] without reading Checking meanwhile.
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

/// Exponential backoff ages for re-probing a harness after an exhausted transient failure on
/// `_acpmux/models` background revalidation: 1 m -> 2 m -> 10 m -> 30 m (capped).
pub(crate) const FAILED_REPROBE_BACKOFF: [Duration; 4] = [
    FAILED_REPROBE_AGE,
    Duration::from_secs(2 * 60),
    Duration::from_secs(10 * 60),
    Duration::from_secs(30 * 60),
];

/// Backoff ages for re-probing a harness whose latest failure is non-transient (`needs_person`:
/// signed out, deprecated client, missing provider connection; or `missing_executable`: binary not
/// installed): 15 m -> 30 m (capped). On-disk auth-file/binary changes, OpenRouter route changes,
/// Harness Health checks, config reloads, and explicit `refresh_models` still probe immediately.
pub(crate) const STANDING_REPROBE_BACKOFF: [Duration; 2] =
    [super::live_ages::LIVE_MAX_AGE, Duration::from_secs(30 * 60)];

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
    /// Harnesses whose latest probe failure needs the person (`recovery::probe_needs_person`: a
    /// sign-in, a provider key): no retry and never Checking, like a confirmed refusal, but a
    /// picker read still probes them again with exponential backoff starting at
    /// [`FAILED_REPROBE_AGE`], so a sign-in in the terminal shows within a minute.
    needs_person: std::collections::HashSet<String>,
    /// Harnesses whose latest probe failed because the executable is missing or not installed
    /// (`recovery::probe_missing_executable`): stands at once without 10 s / 30 s retries or
    /// Checking, and backs off exponentially across reads.
    missing_executable: std::collections::HashSet<String>,
    /// Consecutive standing failures per harness, cleared on any successful answer: drives
    /// [`FAILED_REPROBE_BACKOFF`].
    consecutive_stands: HashMap<String, u32>,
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
        // Kiro, Grok, UniiChat and OpenRouter answer every probe this way until the person acts:
        // retried, they read Checking with no Sign In (2026-12-13). Missing executables stand at
        // once too instead of looping every 10 s / 30 s forever. Any other failure is transient.
        if crate::recovery::probe_needs_person(reason) {
            self.needs_person.insert(harness.to_owned());
            self.missing_executable.remove(harness);
        } else if crate::recovery::probe_missing_executable(reason) {
            self.needs_person.remove(harness);
            self.missing_executable.insert(harness.to_owned());
        } else {
            self.needs_person.remove(harness);
            self.missing_executable.remove(harness);
        }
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
                let streak = self.consecutive_stands.entry(harness.to_owned()).or_default();
                *streak = streak.saturating_add(1);
                AfterFailure::Stands { changed: before != self.view(harness) }
            }
            Next::Stand => {
                // A retry still waiting from an earlier transient failure would only repeat it.
                if let Some(episode) = self.episodes.get_mut(&key) {
                    episode.pending = None;
                    episode.fired = false;
                }
                let streak = self.consecutive_stands.entry(harness.to_owned()).or_default();
                *streak = streak.saturating_add(1);
                AfterFailure::Stands { changed: before != self.view(harness) }
            }
        }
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
        self.needs_person.remove(harness);
        self.missing_executable.remove(harness);
        self.consecutive_stands.remove(harness);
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
        let settled = self.confirmed.contains(harness)
            || self.needs_person.contains(harness)
            || self.missing_executable.contains(harness);
        (reason, settled, checking)
    }

    /// Per-harness re-probe max age for failed probes that are not currently checking: exhausted
    /// transient failures back off along [`FAILED_REPROBE_BACKOFF`] (1 m -> 2 m -> 10 m -> 30 m);
    /// non-transient failures (`needs_person`, `missing_executable`) back off along
    /// [`STANDING_REPROBE_BACKOFF`] (15 m -> 30 m) since sign-in/install hooks already trigger
    /// immediate re-probes. Confirmed chat-start refusals keep `LIVE_MAX_AGE`.
    pub(crate) fn reprobe_ages(&self) -> HashMap<String, Duration> {
        self.errors
            .keys()
            .filter(|h| {
                (self.transient(h)
                    || self.needs_person.contains(*h)
                    || self.missing_executable.contains(*h))
                    && !self.checking(h)
            })
            .map(|h| {
                let schedule: &[Duration] =
                    if self.needs_person.contains(h) || self.missing_executable.contains(h) {
                        &STANDING_REPROBE_BACKOFF
                    } else {
                        &FAILED_REPROBE_BACKOFF
                    };
                let streak = self.consecutive_stands.get(h).copied().unwrap_or(1);
                let idx = usize::try_from(streak.saturating_sub(1)).unwrap_or(usize::MAX);
                let age = schedule
                    .get(idx)
                    .or_else(|| schedule.last())
                    .copied()
                    .unwrap_or(FAILED_REPROBE_AGE);
                (h.clone(), age)
            })
            .collect()
    }

    /// Test helper: the failed probes eligible for age-based re-probing (not confirmed, not
    /// currently checking).
    #[cfg(all(test, acpmux_tests_hub))]
    pub(crate) fn reprobe_soon(&self) -> HashMap<String, String> {
        let ages = self.reprobe_ages();
        self.errors
            .iter()
            .filter(|(h, _)| ages.contains_key(*h))
            .map(|(h, e)| (h.clone(), e.clone()))
            .collect()
    }

    /// The base's `probe_errors`, as written.
    pub(crate) fn base_errors(&self) -> HashMap<String, String> {
        self.errors.clone()
    }

    /// The one predicate every retry path asks (the 10 s/30 s retries, the checking state):
    /// whether `harness`'s failure may be transient. Confirmed chat-start refusals, sign-in /
    /// provider-key refusals (`needs_person`), and missing executables (`missing_executable`) are
    /// not retried on the 10 s / 30 s transient loop.
    pub(crate) fn transient(&self, harness: &str) -> bool {
        !self.confirmed.contains(harness)
            && !self.needs_person.contains(harness)
            && !self.missing_executable.contains(harness)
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
        [ProbeKind::Acp, ProbeKind::Live].into_iter().any(|k| self.is_active(harness, k))
    }

    /// Whether `kind` of `harness` has a probe currently running or a retry pending.
    pub(crate) fn is_active(&self, harness: &str, kind: ProbeKind) -> bool {
        let episode = self.episode(harness, kind);
        episode.pending.is_some() || episode.running > 0
    }

    /// Whether `kind` of `harness` has a probe task currently in flight.
    pub(crate) fn is_running(&self, harness: &str, kind: ProbeKind) -> bool {
        self.episode(harness, kind).running > 0
    }

    /// Whether `harness`'s latest failure was a missing/uninstalled executable.
    pub(crate) fn is_missing_executable(&self, harness: &str) -> bool {
        self.missing_executable.contains(harness)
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
/// one uses its backed-off age from `ages` ([`FAILED_REPROBE_BACKOFF`]), any other uses
/// `LIVE_MAX_AGE`.
pub(crate) fn reprobe_age(ages: &HashMap<String, Duration>) -> impl Fn(&str) -> Duration + '_ {
    move |name| ages.get(name).copied().unwrap_or(super::live_ages::LIVE_MAX_AGE)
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
                let wait =
                    delays.get(n).or_else(|| delays.last()).copied().unwrap_or(Duration::ZERO);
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

    /// Per-harness backed-off re-probe ages for failed probes (not confirmed chat-start refusals,
    /// which keep `LIVE_MAX_AGE`).
    pub(crate) fn probe_reprobe_ages(&self) -> HashMap<String, Duration> {
        self.probe_state().reprobe_ages()
    }

    /// Whether `kind` of `harness` already has a probe running or a retry pending.
    pub(crate) fn probe_is_active(&self, harness: &str, kind: ProbeKind) -> bool {
        self.probe_state().is_active(harness, kind)
    }

    /// Whether `kind` of `harness` already has a probe task running.
    pub(crate) fn probe_is_running(&self, harness: &str, kind: ProbeKind) -> bool {
        self.probe_state().is_running(harness, kind)
    }

    /// Whether `harness`'s latest probe failure was a missing executable.
    pub(crate) fn probe_is_missing_executable(&self, harness: &str) -> bool {
        self.probe_state().is_missing_executable(harness)
    }

    /// Records `error` as `harness`'s probe reason without an announcement (tests seed state).
    #[doc(hidden)]
    pub fn seed_probe_error(&self, harness: &str, error: &str) {
        self.probe_state().record(harness, error);
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "probe_retry_tests.rs"]
mod tests;
