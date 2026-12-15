//! Model picker load: a harness's model probes and their retries, as one pure reducer
//! ([`ProbeState`]). acpmux's `hub/probe_retry.rs` holds it behind the hub's lock, runs the probes
//! and the retry timers, and announces each change; the picker reads the [`ProbeState::view`] it
//! yields (`probeChecking`, `probeError`, `probeErrorConfirmed` on `_acpmux/models` and
//! `_acpmux/harnesses`).
//!
//! A failure takes up to [`PROBE_RETRY_DELAYS`] more tries before it stands, and reads as
//! Checking meanwhile, never Unavailable (Leo 2026-12-12: "eliminate the sometimes a harness
//! showing as unavailable bug"). A failure only the person can clear (a sign-in, a provider key:
//! the rule [`ProbeState::new`] takes) stands at once, so the picker offers Sign In instead of
//! Checking. Any answer ends the streak. `tests/picker_load.rs` plays each probe answer through it
//! on a virtual clock.

use std::collections::HashMap;
use std::time::Duration;

/// The waits before each retry of a failed background probe; one more failure past them stands.
pub const PROBE_RETRY_DELAYS: [Duration; 2] = [Duration::from_secs(10), Duration::from_secs(30)];

/// How old a failed probe may be before a read of the lists (a picker open) probes it again.
pub const FAILED_REPROBE_AGE: Duration = Duration::from_secs(60);

/// Which probe a retry runs again. Each kind keeps its own streak: one kind's answer never ends
/// another's, and a retry of one kind runs that kind's probe alone.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ProbeKind {
    /// An ACP harness's `session/new` model list (`probe_models_with`).
    Acp,
    /// Claude Code's or Codex's own list (`probe_live_models`).
    Live,
}

/// What a failed probe did, decided and written in the same step.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AfterFailure {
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
pub enum ProbeOrigin {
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
#[derive(Debug)]
pub struct ProbeState {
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
    /// picker read still probes them again after [`FAILED_REPROBE_AGE`], so a sign-in in the
    /// terminal shows within a minute.
    needs_person: std::collections::HashSet<String>,
    /// Whether a probe failure's words need the person (acpmux: `recovery::probe_needs_person`).
    needs_person_rule: fn(&str) -> bool,
}

impl ProbeState {
    /// An empty state whose probe failures need the person when `needs_person` says so (acpmux:
    /// `recovery::probe_needs_person`): those stand at once instead of being retried.
    pub fn new(needs_person: fn(&str) -> bool) -> Self {
        Self {
            episodes: HashMap::new(),
            last_token: 0,
            last_generation: 0,
            errors: HashMap::new(),
            confirmed: std::collections::HashSet::new(),
            needs_person: std::collections::HashSet::new(),
            needs_person_rule: needs_person,
        }
    }

    /// Whether `harness` has a recorded reason (the base's `probe_errors` has it).
    pub fn has_reason(&self, harness: &str) -> bool {
        self.errors.contains_key(harness)
    }

    /// The latest probe run of `kind` of `harness` (a result from an older run is stale).
    pub fn generation(&self, harness: &str, kind: ProbeKind) -> u64 {
        self.episode(harness, kind).generation
    }

    /// A background probe of `harness` failed with `reason`: recorded as the base records it. A
    /// transient failure schedules a retry while tries remain (the picker shows Checking), joins
    /// a retry still waiting to run, or exhausts the episode, which ends its pending retry.
    pub fn failed(&mut self, harness: &str, kind: ProbeKind, reason: &str) -> AfterFailure {
        enum Next {
            Retry(usize),
            Join,
            Exhaust,
            Stand,
        }
        let before = self.view(harness);
        // Kiro, Grok and OpenRouter answer every probe this way until the person acts: retried,
        // they read Checking with no Sign In (2026-12-13). Any other failure is transient again.
        if (self.needs_person_rule)(reason) {
            self.needs_person.insert(harness.to_owned());
        } else {
            self.needs_person.remove(harness);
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
            Next::Stand => {
                // A retry still waiting from an earlier transient failure would only repeat it.
                if let Some(episode) = self.episodes.get_mut(&key) {
                    episode.pending = None;
                    episode.fired = false;
                }
                AfterFailure::Stands { changed: before != self.view(harness) }
            }
        }
    }

    /// Starts a probe and returns its generation so its result can be fenced against a newer
    /// overlapping fresh probe of the same harness and kind.
    pub fn started_with_generation(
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
    pub fn ended(&mut self, harness: &str, kind: ProbeKind) -> bool {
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
    pub fn failed_for_generation(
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
    pub fn fire(&mut self, harness: &str, kind: ProbeKind, token: u64) -> bool {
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
    pub fn cancel_retry(&mut self, harness: &str, kind: ProbeKind, token: u64) -> bool {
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
    pub fn answered(&mut self, harness: &str, kind: Option<ProbeKind>) -> bool {
        let before = self.view(harness);
        for k in kind.map_or(vec![ProbeKind::Acp, ProbeKind::Live], |k| vec![k]) {
            self.reset(harness, k);
        }
        self.confirmed.remove(harness);
        self.needs_person.remove(harness);
        self.errors.remove(harness);
        before != self.view(harness)
    }

    /// Applies an answer only if it belongs to the latest run of this episode.
    pub fn answered_for_generation(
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
    pub fn refused(&mut self, harness: &str, error: &str) -> bool {
        let before = self.view(harness);
        self.confirmed.insert(harness.to_owned());
        for k in [ProbeKind::Acp, ProbeKind::Live] {
            self.reset(harness, k);
        }
        self.errors.insert(harness.to_owned(), error.to_owned());
        before != self.view(harness)
    }

    /// `harness`'s reason is `error`, as the base records it. Whether the view changed.
    pub fn record(&mut self, harness: &str, error: &str) -> bool {
        let before = self.view(harness);
        self.errors.insert(harness.to_owned(), error.to_owned());
        before != self.view(harness)
    }

    /// Test only: whether `token` is still `kind`'s pending retry for `harness` (no answer, no
    /// exhaustion).
    #[doc(hidden)]
    pub fn current(&self, harness: &str, kind: ProbeKind, token: u64) -> bool {
        self.episode(harness, kind).pending == Some(token)
    }

    /// The picker's view of `harness`: its reason (the base's, but none while a retry is pending),
    /// whether a chat-start refusal confirmed it, and whether a retry is pending (Checking).
    pub fn view(&self, harness: &str) -> (Option<String>, bool, bool) {
        let checking = self.checking(harness);
        let reason = if checking { None } else { self.errors.get(harness).cloned() };
        let settled = self.confirmed.contains(harness) || self.needs_person.contains(harness);
        (reason, settled, checking)
    }

    /// The transient failures with no retry pending: a read probes them again after
    /// [`FAILED_REPROBE_AGE`]. Any other keeps the base's `LIVE_MAX_AGE`.
    pub fn reprobe_soon(&self) -> HashMap<String, String> {
        self.errors
            .iter()
            .filter(|(h, _)| {
                (self.transient(h) || self.needs_person.contains(*h)) && !self.checking(h)
            })
            .map(|(h, e)| (h.clone(), e.clone()))
            .collect()
    }

    /// The base's `probe_errors`, as written.
    pub fn base_errors(&self) -> HashMap<String, String> {
        self.errors.clone()
    }

    /// The one predicate every retry path asks (the 10 s/30 s retries, the 60 s re-probe on read,
    /// the checking state): whether `harness`'s failure may be transient. A confirmed chat-start
    /// refusal (sign-in) is not: it keeps the base's handling until an answer. Nor is a probe's
    /// own sign-in or provider-key refusal (`needs_person`), which a picker read re-probes sooner.
    pub fn transient(&self, harness: &str) -> bool {
        !self.confirmed.contains(harness) && !self.needs_person.contains(harness)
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

    /// Test only: `kind`'s pending retry token of `harness`, if any.
    #[doc(hidden)]
    pub fn pending_retry(&self, harness: &str, kind: ProbeKind) -> Option<u64> {
        self.episode(harness, kind).pending
    }

    /// Test only: the failures `kind` has counted in `harness`'s current episode.
    #[doc(hidden)]
    pub fn attempts(&self, harness: &str, kind: ProbeKind) -> usize {
        self.episode(harness, kind).count
    }

    /// Test only: `kind`'s pending retry of `harness` starts, as its timer would.
    #[doc(hidden)]
    pub fn fire_pending(&mut self, harness: &str, kind: ProbeKind) -> bool {
        match self.episode(harness, kind).pending {
            Some(token) => self.fire(harness, kind, token),
            None => false,
        }
    }
}
