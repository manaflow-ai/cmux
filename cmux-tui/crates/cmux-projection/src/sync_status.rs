//! How much of a chat's projected folders this machine holds: the `cmux.sync-status.v1` status
//! (RFD 0007, "Sync status per chat").
//!
//! Leo, 2026-11-29: "we have like... currently no indication of how flushly sync'd at least your
//! selected files and folders per chat are in our thing." He named two states and no more:
//!
//! - **ready**: the chat's working set is held on this machine, so the Mac can go away and the
//!   agent keeps working. The working set is the files the chat named or touched: pins, the Mac's
//!   warm set (`projection.warm`), the last start's access list and every file the agents opened
//!   this mount (the replay `start` list), and any path the caller selects. A tree whose whole
//!   sync is done is ready too. Otherwise the state is **syncing**; transient states (a batch in
//!   flight, a retry) are never shown.
//! - **full sync progress**: of every file of the tree, how many and how many bytes are held,
//!   the bulk copy's rate and an ETA, whether it is done, and why it stopped when it did
//!   ([`Paused`]). A tree bigger than the copy's budget (the free disk above the content store's
//!   floor and a reserve, or the cache's share without a store) never completes:
//!   [`Full::online_only_past_bytes`] says so, with the byte budget, instead of a progress bar
//!   that never ends.
//!
//! **Held** means this machine can serve a file's bytes with the Mac gone: in the cache (pinned or
//! not), in the content store, copied up into the upper layer, or deleted (a whiteout: nothing
//! left to serve). The fleet store (a file the Mac's uploader put by id) is not counted yet: the
//! machine learns those ids only on a fault, so it is not cheaply knowable here.
//!
//! Rebuildable folders ([`REBUILDABLE`]: `target/`, `node_modules/`, `.build/`, `.next/`,
//! `DerivedData/`) are left out of both totals and reported as [`TreeStatus::rebuildable_bytes`]:
//! they are rebuilt on the machine, never waited for. Files the Mac keeps to itself (secrets,
//! `kept` in the listing) are left out too: they never come.
//!
//! Files a `.gitignore` of the tree leaves out are counted apart the same way, as
//! [`TreeStatus::ignored_bytes`]: a checkout's ignored files are build output, caches and local
//! env the machine makes or never needs, so they are not what "fully synced" waits for. Only a
//! `.gitignore` this machine already holds is read (never a fetch for the status); one not here
//! yet counts its folder in full until it arrives.
//!
//! This module is the pure part (the counts, the rate, the state rule, the per-chat sum);
//! [`crate::overlay::Overlay::sync_status`] walks a mounted overlay into it.

use serde::{Deserialize, Serialize};
use std::sync::{Mutex, PoisonError};
use std::time::{Duration, Instant};

/// The status's schema name.
pub const SCHEMA: &str = "cmux.sync-status.v1";

/// Folder names whose whole subtree is rebuildable (RFD 0007, "Classes of bytes").
pub const REBUILDABLE: &[&str] = &["target", "node_modules", ".build", ".next", "DerivedData"];

/// The bulk copy rate's time constant: a sample counts for about this long.
pub const RATE_TAU: Duration = Duration::from_secs(10);

/// Whether a folder named `name` holds rebuildable bytes only.
#[must_use]
pub fn is_rebuildable(name: &str) -> bool {
    REBUILDABLE.contains(&name)
}

/// Files and bytes, and how many of them this machine holds.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Counts {
    pub files: u64,
    pub bytes: u64,
    pub held_files: u64,
    pub held_bytes: u64,
}

impl Counts {
    /// Counts one file of `size` bytes.
    pub fn add(&mut self, size: u64, held: bool) {
        self.files = self.files.saturating_add(1);
        self.bytes = self.bytes.saturating_add(size);
        if held {
            self.held_files = self.held_files.saturating_add(1);
            self.held_bytes = self.held_bytes.saturating_add(size);
        }
    }

    /// Adds `other` in.
    pub fn merge(&mut self, other: &Self) {
        self.files = self.files.saturating_add(other.files);
        self.bytes = self.bytes.saturating_add(other.bytes);
        self.held_files = self.held_files.saturating_add(other.held_files);
        self.held_bytes = self.held_bytes.saturating_add(other.held_bytes);
    }

    /// Every file is held.
    #[must_use]
    pub fn all_held(&self) -> bool {
        self.held_files >= self.files
    }

    /// Bytes not held yet.
    #[must_use]
    pub fn missing_bytes(&self) -> u64 {
        self.bytes.saturating_sub(self.held_bytes)
    }
}

/// The two states a chat or a tree shows.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum State {
    /// The working set is held: safe to disconnect.
    Ready,
    /// It is not yet.
    Syncing,
}

/// Why a full sync that is not done is not moving.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Paused {
    /// The copy stopped because the Mac was away; it goes on when the Mac dials again.
    Away,
    /// The copy is not running: stopped, or off (`CMUX_PROJECTION_BULK_COPY=0`).
    Stopped,
}

/// The whole tree's sync.
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Full {
    pub files: u64,
    pub bytes: u64,
    pub held_files: u64,
    pub held_bytes: u64,
    /// `held_bytes` of `bytes`, out of 100 (100 for an empty tree).
    pub percent_bytes: f64,
    /// `held_files` of `files`, out of 100.
    pub percent_files: f64,
    /// The bulk copy's rate while it runs, a moving average over [`RATE_TAU`]; 0 when it is not.
    pub rate_bytes_per_s: u64,
    /// Seconds to done at that rate (0 when done; none when not moving or never completing).
    pub eta_s: Option<u64>,
    /// Every file is held.
    pub done: bool,
    /// Why it is not moving, when it is not done and not running (none otherwise).
    pub paused: Option<Paused>,
    /// The copy's byte budget, when the tree does not fit it: past this many bytes held on the
    /// machine (the content store's, or the cache's without one) the rest stays online-only
    /// (fetched on read), and `done` never comes.
    pub online_only_past_bytes: Option<u64>,
}

impl Full {
    /// The full sync of `counts`, given the copy's state.
    #[must_use]
    pub fn of(counts: Counts, copy: &CopyState) -> Self {
        let done = counts.all_held();
        let percent = |part: u64, whole: u64| {
            if whole == 0 { 100.0 } else { (part as f64 * 1000.0 / whole as f64).floor() / 10.0 }
        };
        let rate = if copy.running && !done { copy.rate_bytes_per_s } else { 0 };
        let eta_s = if done {
            Some(0)
        } else if rate > 0 && copy.online_only_past_bytes.is_none() {
            Some(copy.remaining_bytes.max(counts.missing_bytes()).div_ceil(rate))
        } else {
            None
        };
        let paused = if done || copy.running || copy.online_only_past_bytes.is_some() {
            None
        } else if copy.away {
            Some(Paused::Away)
        } else {
            Some(Paused::Stopped)
        };
        Self {
            files: counts.files,
            bytes: counts.bytes,
            held_files: counts.held_files,
            held_bytes: counts.held_bytes,
            percent_bytes: percent(counts.held_bytes, counts.bytes),
            percent_files: percent(counts.held_files, counts.files),
            rate_bytes_per_s: rate,
            eta_s,
            done,
            paused,
            online_only_past_bytes: if done { None } else { copy.online_only_past_bytes },
        }
    }

    fn counts(&self) -> Counts {
        Counts {
            files: self.files,
            bytes: self.bytes,
            held_files: self.held_files,
            held_bytes: self.held_bytes,
        }
    }
}

/// What the bulk copy is doing, as the status reads it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct CopyState {
    pub running: bool,
    /// Its last run stopped because the Mac was away.
    pub away: bool,
    pub rate_bytes_per_s: u64,
    /// Bytes the copy still has to move, rebuildable ones included (the rate counts them too).
    pub remaining_bytes: u64,
    /// See [`Full::online_only_past_bytes`].
    pub online_only_past_bytes: Option<u64>,
}

/// One projected folder's status.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct TreeStatus {
    /// The projection's name, and where it is mounted (filled in by the daemon).
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub at: String,
    pub state: State,
    pub working_set: Counts,
    pub full: Full,
    pub rebuildable_bytes: u64,
    /// Bytes of files the tree's `.gitignore`s leave out (build output, caches, local env):
    /// counted apart from the full sync, like [`TreeStatus::rebuildable_bytes`].
    #[serde(default)]
    pub ignored_bytes: u64,
}

/// The state rule: ready when the working set is all held and not empty, or when everything is.
#[must_use]
pub fn state_of(working_set: &Counts, full: &Full) -> State {
    if full.done || (working_set.files > 0 && working_set.all_held()) {
        State::Ready
    } else {
        State::Syncing
    }
}

impl TreeStatus {
    /// A tree's status from its counts.
    #[must_use]
    pub fn of(working_set: Counts, full: Counts, rebuildable_bytes: u64, copy: &CopyState) -> Self {
        let full = Full::of(full, copy);
        Self {
            name: String::new(),
            at: String::new(),
            state: state_of(&working_set, &full),
            working_set,
            full,
            rebuildable_bytes,
            ignored_bytes: 0,
        }
    }
}

/// A chat's status: its trees, summed.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct SyncStatus {
    pub schema: String,
    pub state: State,
    pub working_set: Counts,
    pub full: Full,
    pub rebuildable_bytes: u64,
    /// See [`TreeStatus::ignored_bytes`].
    #[serde(default)]
    pub ignored_bytes: u64,
    pub trees: Vec<TreeStatus>,
}

impl SyncStatus {
    /// The sum of `trees`: ready only when every tree is; the full sync's rate the sum of theirs,
    /// its ETA the longest, paused when any tree is, online-only when any tree is.
    #[must_use]
    pub fn of(trees: Vec<TreeStatus>) -> Self {
        let mut working_set = Counts::default();
        let mut counts = Counts::default();
        let mut rebuildable_bytes = 0u64;
        let mut ignored_bytes = 0u64;
        let mut full = Full::default();
        let mut eta: Option<u64> = Some(0);
        for tree in &trees {
            working_set.merge(&tree.working_set);
            counts.merge(&tree.full.counts());
            rebuildable_bytes = rebuildable_bytes.saturating_add(tree.rebuildable_bytes);
            ignored_bytes = ignored_bytes.saturating_add(tree.ignored_bytes);
            full.rate_bytes_per_s =
                full.rate_bytes_per_s.saturating_add(tree.full.rate_bytes_per_s);
            eta = match (eta, tree.full.eta_s) {
                (Some(a), Some(b)) => Some(a.max(b)),
                _ => None,
            };
            // Away says more than stopped: the Mac coming back moves it again.
            full.paused = match (full.paused, tree.full.paused) {
                (Some(Paused::Away), _) | (_, Some(Paused::Away)) => Some(Paused::Away),
                (a, b) => a.or(b),
            };
            if let Some(budget) = tree.full.online_only_past_bytes {
                full.online_only_past_bytes =
                    Some(full.online_only_past_bytes.unwrap_or(0).saturating_add(budget));
            }
        }
        let summed = Full::of(counts, &CopyState::default());
        let done = summed.done;
        let full = Full {
            eta_s: if done { Some(0) } else { eta },
            paused: if done { None } else { full.paused },
            online_only_past_bytes: if done { None } else { full.online_only_past_bytes },
            rate_bytes_per_s: if done { 0 } else { full.rate_bytes_per_s },
            ..summed
        };
        let ready = !trees.is_empty() && trees.iter().all(|tree| tree.state == State::Ready);
        Self {
            schema: SCHEMA.to_owned(),
            state: if ready { State::Ready } else { State::Syncing },
            working_set,
            full,
            rebuildable_bytes,
            ignored_bytes,
            trees,
        }
    }
}

/// A moving average of bytes per second over [`RATE_TAU`].
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Rate {
    bytes_per_s: f64,
    primed: bool,
}

impl Rate {
    /// Takes `bytes` moved over `elapsed`.
    pub fn sample(&mut self, bytes: u64, elapsed: Duration) {
        let dt = elapsed.as_secs_f64();
        if dt <= 0.0 {
            return;
        }
        let now = bytes as f64 / dt;
        if !self.primed {
            self.bytes_per_s = now;
            self.primed = true;
            return;
        }
        let weight = 1.0 - (-dt / RATE_TAU.as_secs_f64()).exp();
        self.bytes_per_s += weight * (now - self.bytes_per_s);
    }

    #[must_use]
    pub fn bytes_per_s(&self) -> u64 {
        let v = self.bytes_per_s;
        if v.is_nan() || v <= 0.0 {
            return 0;
        }
        if v.is_infinite() {
            return u64::MAX;
        }
        let bits = v.to_bits();
        let exp = i32::try_from((bits >> 52) & 0x7ff).unwrap_or(0).saturating_sub(1023);
        if exp < 0 {
            return 0;
        }
        if exp >= 64 {
            return u64::MAX;
        }
        let mantissa = (bits & ((1u64 << 52).saturating_sub(1))) | (1u64 << 52);
        let shift = u32::try_from(exp).unwrap_or(0);
        if shift >= 52 {
            mantissa.checked_shl(shift.saturating_sub(52)).unwrap_or(u64::MAX)
        } else {
            mantissa >> 52u32.saturating_sub(shift)
        }
    }
}

/// How a bulk copy ended.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct CopyEnd {
    pub complete: bool,
    pub away: bool,
    /// The rest did not fit the copy's byte budget.
    pub full: bool,
}

#[derive(Default)]
struct ProgressInner {
    running: bool,
    last: Option<Instant>,
    /// Bytes since `last` too few to sample on their own.
    pending: u64,
    rate: Rate,
    moved: u64,
    end: Option<CopyEnd>,
    budget: u64,
}

/// An overlay's sync-status state: the files the Mac warmed (part of the working set) and the
/// bulk copy's [`Progress`].
#[derive(Default)]
pub struct Tracker {
    pub(crate) warmed: Mutex<std::collections::HashSet<u32>>,
    pub(crate) bulk: Progress,
}

/// The bulk copy's live progress, updated after every batch and chunk, read by the status.
#[derive(Default)]
pub struct Progress {
    inner: Mutex<ProgressInner>,
}

/// The shortest span sampled on its own: shorter ones wait for the next batch.
const MIN_SAMPLE: Duration = Duration::from_millis(100);

impl Progress {
    fn lock(&self) -> std::sync::MutexGuard<'_, ProgressInner> {
        self.inner.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// A copy with byte budget `budget` starts at `now`.
    pub fn start(&self, budget: u64, now: Instant) {
        let mut inner = self.lock();
        inner.running = true;
        inner.last = Some(now);
        inner.pending = 0;
        inner.end = None;
        inner.budget = budget;
    }

    /// It moved `bytes` by `now`.
    pub fn moved(&self, bytes: u64, now: Instant) {
        let mut inner = self.lock();
        inner.moved = inner.moved.saturating_add(bytes);
        inner.pending = inner.pending.saturating_add(bytes);
        let Some(last) = inner.last else {
            inner.last = Some(now);
            return;
        };
        let elapsed = now.saturating_duration_since(last);
        if elapsed >= MIN_SAMPLE {
            let pending = inner.pending;
            inner.rate.sample(pending, elapsed);
            inner.pending = 0;
            inner.last = Some(now);
        }
    }

    /// It ended so.
    pub fn end(&self, end: CopyEnd) {
        let mut inner = self.lock();
        inner.running = false;
        inner.end = Some(end);
    }

    /// Claims the next run of a copy that stopped because the Mac was away: true once per stop,
    /// and from then on the copy counts as running, so two dials of a Mac that came back start
    /// one copy between them. False for a copy that runs, never ran, finished or stopped for
    /// another reason (the disk is full, it was told to stop).
    #[must_use]
    pub fn resume_after_away(&self) -> bool {
        let mut inner = self.lock();
        if inner.running || !inner.end.is_some_and(|end| end.away) {
            return false;
        }
        inner.running = true;
        inner.end = None;
        true
    }

    /// Bytes moved since the overlay opened.
    #[must_use]
    pub fn moved_bytes(&self) -> u64 {
        self.lock().moved
    }

    /// The state the status reads, with `remaining_bytes` the copy still has to move and
    /// `predicted_over` whether those bytes would pass its budget.
    #[must_use]
    pub fn state(&self, remaining_bytes: u64, predicted_over: bool) -> CopyState {
        let inner = self.lock();
        let ended_full = inner.end.is_some_and(|end| end.full);
        CopyState {
            running: inner.running,
            away: !inner.running && inner.end.is_some_and(|end| end.away),
            rate_bytes_per_s: inner.rate.bytes_per_s(),
            remaining_bytes,
            online_only_past_bytes: (ended_full || predicted_over).then_some(inner.budget),
        }
    }

    /// The copy's measured rate, in bytes a second (0 before its first sample).
    #[must_use]
    pub fn rate_bytes_per_s(&self) -> u64 {
        self.lock().rate.bytes_per_s()
    }

    /// The byte budget of the last start (0 before one).
    #[must_use]
    pub fn budget(&self) -> u64 {
        self.lock().budget
    }
}

#[cfg(test)]
#[path = "sync_status_tests.rs"]
mod tests;
