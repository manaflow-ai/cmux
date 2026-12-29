//! What the owner's session restore is doing now (`identify` while it
//! restores).
//!
//! An owner binds its socket before it restores its session
//! (server/restoring.rs). Until the restore ends it answers `identify` and
//! `server-stats` from this record (`lifecycle_ready: false` and a `restore`
//! object) and parks every other request. A client can then tell a restore
//! that advances from one that hangs: a restore that replayed about 12M
//! journal rows took 26 minutes, every identify went unanswered for that
//! long, and the owner was taken for hung and replaced again and again.
//!
//! The restore steps report here as they run: the phase, `done`/`total` where
//! the step knows them, and when the restore last advanced. One record per
//! process; only an owner's restore reads it.

use std::sync::{Mutex, OnceLock, PoisonError};
use std::time::{Duration, Instant};

use serde_json::{Map, Value};

/// The restore step that runs now, in restore order.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RestorePhase {
    /// Session locks, an interrupted output cleanup swap, the connection.
    RegistryOpen,
    Schema,
    Migrations,
    /// The integrity check and the resource invariants.
    Integrity,
    /// The registry's saved state read into memory.
    Snapshot,
    /// The agent roster: its snapshot, then the journal tail after it
    /// (`done`/`total` journal rows; a reducer version change folds them all).
    AgentRoster,
    MuxBuild,
    Browsers,
    HostAdoption,
    Reconcile,
    /// Ephemeral workspaces, lost terminals, hooks and background workers.
    Finish,
}

impl RestorePhase {
    pub fn name(self) -> &'static str {
        match self {
            Self::RegistryOpen => "registry_open",
            Self::Schema => "schema",
            Self::Migrations => "migrations",
            Self::Integrity => "integrity",
            Self::Snapshot => "snapshot",
            Self::AgentRoster => "agent_roster",
            Self::MuxBuild => "mux_build",
            Self::Browsers => "browsers",
            Self::HostAdoption => "host_adoption",
            Self::Reconcile => "reconcile",
            Self::Finish => "finish",
        }
    }
}

#[derive(Clone, Copy)]
struct Step {
    phase: RestorePhase,
    done: Option<u64>,
    total: Option<u64>,
    last_advance: Instant,
}

/// The restore's progress: a phase change or a new `done` count advances it.
pub struct RestoreProgress {
    started: Instant,
    step: Mutex<Step>,
}

impl RestoreProgress {
    fn new() -> Self {
        let now = Instant::now();
        Self {
            started: now,
            step: Mutex::new(Step {
                phase: RestorePhase::RegistryOpen,
                done: None,
                total: None,
                last_advance: now,
            }),
        }
    }

    /// This process's record. The clock starts at the first call: the owner
    /// makes it when it binds its socket, before the restore.
    pub fn global() -> &'static Self {
        static PROGRESS: OnceLock<RestoreProgress> = OnceLock::new();
        PROGRESS.get_or_init(Self::new)
    }

    fn step(&self) -> std::sync::MutexGuard<'_, Step> {
        self.step.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// `phase` starts now; its counts are not known yet.
    pub fn enter(&self, phase: RestorePhase) {
        *self.step() = Step { phase, done: None, total: None, last_advance: Instant::now() };
    }

    /// The phase did `done` of `total` (when known). Only a new `done`
    /// advances the restore.
    pub fn advance(&self, done: u64, total: Option<u64>) {
        let mut step = self.step();
        step.total = total;
        if step.done != Some(done) {
            step.done = Some(done);
            step.last_advance = Instant::now();
        }
    }

    /// The wire form: the phase, its counts (null when unknown), the time
    /// since the restore started, and when (in that time) it last advanced.
    /// A restore that hangs keeps `last_advance_ms` while `elapsed_ms` grows.
    pub fn to_json(&self) -> Value {
        let step = *self.step();
        let ms = |took: Duration| u64::try_from(took.as_millis()).unwrap_or(u64::MAX);
        let mut out = Map::with_capacity(5);
        out.insert("phase".to_owned(), Value::String(step.phase.name().to_owned()));
        out.insert("done".to_owned(), step.done.map_or(Value::Null, Value::from));
        out.insert("total".to_owned(), step.total.map_or(Value::Null, Value::from));
        out.insert("elapsed_ms".to_owned(), Value::from(ms(self.started.elapsed())));
        out.insert(
            "last_advance_ms".to_owned(),
            Value::from(ms(step.last_advance.saturating_duration_since(self.started))),
        );
        Value::Object(out)
    }
}

/// [`RestoreProgress::enter`] on this process's record.
pub fn enter(phase: RestorePhase) {
    RestoreProgress::global().enter(phase);
}

/// [`RestoreProgress::advance`] on this process's record.
pub fn advance(done: u64, total: Option<u64>) {
    RestoreProgress::global().advance(done, total);
}

#[cfg(test)]
#[path = "restore_progress_tests.rs"]
mod tests;
