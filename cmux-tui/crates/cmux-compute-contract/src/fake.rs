//! The in-memory executor the acceptance tests drive: effects keyed by operation id, every effect
//! counted, and a switch that makes the next effect happen and then report failure (the crash
//! between an effect and its receipt).

use std::collections::{BTreeSet, HashMap};
use std::sync::{Arc, Mutex, MutexGuard};

use crate::service::{Executor, JobState};

#[derive(Debug, Default)]
pub struct FakeState {
    pub by_op: HashMap<String, String>,
    pub alive: BTreeSet<String>,
    pub destroyed: BTreeSet<String>,
    pub jobs: HashMap<String, (String, JobState)>,
    pub provisions: u32,
    pub execs: u32,
    /// The next effect happens, then its call reports failure.
    pub fail_after_next_effect: bool,
}

/// A handle that survives the service it is given to, as a real backend outlives a crashed cmux.
#[derive(Clone, Debug, Default)]
pub struct FakeExecutor(pub Arc<Mutex<FakeState>>);

impl FakeExecutor {
    fn lock(&self) -> MutexGuard<'_, FakeState> {
        self.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub fn state(&self) -> MutexGuard<'_, FakeState> {
        self.lock()
    }

    /// Set a job's output and state, as its process would.
    pub fn finish(&self, job: &str, output: &str, state: JobState) {
        if let Some(entry) = self.lock().jobs.get_mut(job) {
            *entry = (output.to_owned(), state);
        }
    }

    fn effect_result<T>(state: &mut FakeState, value: T) -> Result<T, String> {
        if std::mem::take(&mut state.fail_after_next_effect) {
            Err("injected: effect done, answer lost".to_owned())
        } else {
            Ok(value)
        }
    }
}

impl Executor for FakeExecutor {
    fn provision(&mut self, op_id: &str, _repo: &str, _vcpu: u32) -> Result<String, String> {
        let mut s = self.lock();
        if let Some(id) = s.by_op.get(op_id).cloned() {
            return Ok(id);
        }
        s.provisions += 1;
        let id = format!("cmp_{}", s.provisions);
        s.by_op.insert(op_id.to_owned(), id.clone());
        s.alive.insert(id.clone());
        Self::effect_result(&mut s, id)
    }

    fn exec(&mut self, op_id: &str, compute: &str, argv: &[String]) -> Result<String, String> {
        let mut s = self.lock();
        if let Some(id) = s.by_op.get(op_id).cloned() {
            return Ok(id);
        }
        if !s.alive.contains(compute) {
            return Err(format!("{compute} is not running"));
        }
        s.execs += 1;
        let id = format!("job_{}", s.execs);
        s.by_op.insert(op_id.to_owned(), id.clone());
        s.jobs.insert(id.clone(), (format!("$ {}\n", argv.join(" ")), JobState::Running));
        Self::effect_result(&mut s, id)
    }

    fn cancel(&mut self, job: &str) -> Result<(), String> {
        let mut s = self.lock();
        let entry = s.jobs.get_mut(job).ok_or("no such job")?;
        if entry.1 == JobState::Running {
            entry.1 = JobState::Cancelled;
        }
        Ok(())
    }

    fn destroy(&mut self, compute: &str) -> Result<(), String> {
        let mut s = self.lock();
        s.alive.remove(compute);
        s.destroyed.insert(compute.to_owned());
        Ok(())
    }

    fn job_state(&self, job: &str) -> Option<JobState> {
        self.lock().jobs.get(job).map(|(_, state)| *state)
    }

    fn output(&self, job: &str, cursor: u64, limit: usize) -> Option<(String, u64)> {
        let s = self.lock();
        let (text, _) = s.jobs.get(job)?;
        let bytes = text.as_bytes();
        let start = usize::try_from(cursor).unwrap_or(usize::MAX).min(bytes.len());
        let end = start.saturating_add(limit).min(bytes.len());
        let page = String::from_utf8_lossy(&bytes[start..end]).into_owned();
        Some((page, end as u64))
    }
}
