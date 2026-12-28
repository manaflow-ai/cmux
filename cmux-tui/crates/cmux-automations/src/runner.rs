//! The runner's tick: due times become run rows, rows become processes.

use std::fs::{File, OpenOptions};

use crate::catch_up::{CatchUp, plan_fires};
use crate::gate::{Gate, Verdict, clip_event, verdict};
use crate::run::{
    MAX_RETRIES, RETRY_BACKOFF_SECONDS, RETRY_WINDOW_SECONDS, Run, RunState, event_run_id,
    is_retryable, manual_run_id, retry_run_id, run_id,
};
use crate::store::{Store, StoreError};
use crate::sys::{create_private_dir, private_file};
use crate::trigger::Trigger;

/// Per-automation exclusive file lock held across the authoritative history
/// read, guardrail verdict, process spawn, and `Running` row write so
/// concurrent callers (`tick`, `start_manual_with_event`, `start_event`)
/// never launch overlapping live runs.
struct LaunchLock(File);

impl LaunchLock {
    fn acquire(store: &Store, automation: &str) -> Result<LaunchLock, StoreError> {
        let dir = store.dir_of(automation);
        create_private_dir(&dir)?;
        let file = private_file(OpenOptions::new().create(true).truncate(false).write(true))
            .open(dir.join(".launch.lock"))?;
        file.lock()?;
        Ok(LaunchLock(file))
    }
}

impl Drop for LaunchLock {
    fn drop(&mut self) {
        let _ = self.0.unlock();
    }
}

/// What an executor starts.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Job {
    pub automation: String,
    pub run: String,
    pub scheduled_at: Option<i64>,
    pub late_seconds: i64,
}

/// Starts runs. The real one ([`crate::exec::ProcessExecutor`]) spawns
/// `cmux automation _exec`; tests record.
pub trait Executor {
    /// Start the job; the process id it runs as.
    fn start(&mut self, job: &Job) -> Result<u32, String>;
    /// Whether that process still runs.
    fn is_alive(&self, pid: u32) -> bool;
}

/// How a run's process ended.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ExecOutcome {
    Exited {
        code: i32,
    },
    Signaled {
        signal: i32,
    },
    TimedOut,
    Error(String),
    /// The body never ran: the condition said no (`condition_false`).
    Skipped {
        reason: String,
    },
    /// The body never ran: the condition failed (`condition_exit_N`,
    /// `condition_timeout`).
    Refused {
        reason: String,
    },
}

/// What one tick did.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct TickReport {
    /// Run ids started.
    pub started: Vec<String>,
    /// Run rows recorded as skipped.
    pub skipped: usize,
    /// Automations whose schedule could not be read, with the reason.
    pub errors: Vec<(String, String)>,
}

fn start_run(
    store: &Store,
    mut run: Run,
    now: i64,
    exec: &mut dyn Executor,
) -> Result<(), StoreError> {
    let job = Job {
        automation: run.automation.clone(),
        run: run.id.clone(),
        scheduled_at: run.scheduled_at,
        late_seconds: run.late_seconds,
    };
    run.started_at = Some(now);
    run.runner = crate::sys::hostname();
    match exec.start(&job) {
        Ok(pid) => {
            run.state = RunState::Running;
            run.pid = Some(pid);
        }
        Err(why) => {
            run.state = RunState::Failed;
            run.reason = Some(format!("start_failed: {why}"));
            run.finished_at = Some(now);
        }
    }
    store.put_run(&run)
}

/// The guardrails' verdict on a fire of `a` at `now`.
pub fn gate_verdict(
    store: &Store,
    a: &crate::automation::Automation,
    now: i64,
    exec: &dyn Executor,
) -> Result<Verdict, StoreError> {
    let history = store.runs(&a.id)?;
    Ok(verdict(&a.gate, &history, now, &|pid| exec.is_alive(pid)))
}

/// One pass over every enabled automation at `now`.
pub fn tick(store: &Store, now: i64, exec: &mut dyn Executor) -> Result<TickReport, StoreError> {
    let mut report = TickReport::default();
    for a in store.list()? {
        // A fenced automation is moving to another store: it never fires here.
        if !a.enabled || a.fenced() {
            continue;
        }
        let since = store.state(&a.id)?.handled_through;
        let plan = match plan_fires(&a.trigger, since, now, a.catch_up) {
            Ok(plan) => plan,
            Err(e) => {
                report.errors.push((a.id.clone(), e.0));
                continue;
            }
        };
        let make_row = |id: String, t: i64, state: RunState, reason: Option<String>| Run {
            id,
            automation: a.id.clone(),
            trigger: "schedule".into(),
            scheduled_at: Some(t),
            state,
            reason,
            created_at: now,
            started_at: None,
            finished_at: (state == RunState::Skipped).then_some(now),
            late_seconds: (now - t).max(0),
            event: None,
            dropped: 0,
            pid: None,
            runner: None,
            exit_code: None,
            version: a.version,
            attempt: 0,
            retry_of: None,
        };
        for (t, why) in &plan.skipped {
            let row = make_row(run_id(&a.id, *t), *t, RunState::Skipped, Some(why.clone()));
            if store.insert_run(&row)? {
                report.skipped += 1;
            }
        }
        // Load run history once for this automation and keep it in sync with
        // every row inserted below, avoiding redundant `runs.jsonl` reads and
        // JSON parses across due fires, retry queueing, and queued-run launch.
        let mut history = store.runs(&a.id)?;
        let queue_all = matches!(a.catch_up, CatchUp::All { .. });
        for &t in &plan.run {
            let id = run_id(&a.id, t);
            if history.iter().any(|r| r.id == id) {
                continue;
            }
            let stop = match verdict(&a.gate, &history, now, &|pid| exec.is_alive(pid)) {
                Verdict::Go => None,
                // `catch_up all` queues behind a live run instead of skipping.
                Verdict::Busy { .. } if queue_all => None,
                other => other.reason(),
            };
            match stop {
                Some(why) => {
                    let row = make_row(id, t, RunState::Skipped, Some(why.into()));
                    if store.insert_run(&row)? {
                        report.skipped += 1;
                        history.push(row);
                    } else {
                        history = store.runs(&a.id)?;
                    }
                }
                None => {
                    let row = make_row(id, t, RunState::Queued, None);
                    if store.insert_run(&row)? {
                        history.push(row);
                    } else {
                        history = store.runs(&a.id)?;
                    }
                }
            }
        }
        if let Some(newest) =
            plan.run.iter().copied().chain(plan.skipped.iter().map(|(t, _)| *t)).max()
        {
            store.note_slot(&a.id, newest)?;
        }
        if plan.handled_through != since {
            store.set_handled_through(&a.id, plan.handled_through)?;
        }
        queue_retries(store, &mut history, now)?;
        // Start the oldest queued run when none is running. Only acquire the
        // per-automation launch lock and reload authoritative history when
        // there is queued work to launch, keeping idle ticks to a single read
        // while serializing launches against concurrent manual/event starts.
        if history.iter().any(|r| r.state == RunState::Queued) {
            let _launch = LaunchLock::acquire(store, &a.id)?;
            let history = store.runs(&a.id)?;
            let running = history
                .iter()
                .any(|r| r.state == RunState::Running && r.pid.is_some_and(|p| exec.is_alive(p)));
            if !running {
                let (queued, settled): (Vec<Run>, Vec<Run>) =
                    history.into_iter().partition(|r| r.state == RunState::Queued);
                for mut next in queued {
                    match verdict(&a.gate, &settled, now, &|_| false).reason() {
                        None => {
                            let id = next.id.clone();
                            start_run(store, next, now, exec)?;
                            report.started.push(id);
                            break;
                        }
                        Some(why) => {
                            next.state = RunState::Skipped;
                            next.reason = Some(why.into());
                            next.finished_at = Some(now);
                            store.put_run(&next)?;
                            report.skipped += 1;
                        }
                    }
                }
            }
        }
        if matches!(a.trigger, Trigger::At { .. })
            && a.trigger.next_after(now).ok().flatten().is_none()
        {
            store.set_enabled(&a.id, false, now)?;
        }
    }
    Ok(report)
}

/// Queue the retries that came due: a recent run whose process could not
/// start ([`is_retryable`]) gets one more try after its backoff, at most
/// [`MAX_RETRIES`] in a chain. The retry's id is derived from the run it
/// retries, so a tick that sees it twice makes one run.
fn queue_retries(store: &Store, history: &mut Vec<Run>, now: i64) -> Result<(), StoreError> {
    let mut pending: Vec<Run> = Vec::new();
    for r in history.iter() {
        let Some(reason) = r.reason.as_deref() else { continue };
        if r.state != RunState::Failed || !is_retryable(reason) || r.attempt >= MAX_RETRIES {
            continue;
        }
        let finished = r.finished_at.unwrap_or(r.created_at);
        let wait = RETRY_BACKOFF_SECONDS.get(r.attempt as usize).copied().unwrap_or(0);
        if now < finished.saturating_add(wait) || now - finished > RETRY_WINDOW_SECONDS + wait {
            continue;
        }
        let attempt = r.attempt + 1;
        let id = retry_run_id(&r.id, attempt);
        if history.iter().any(|h| h.id == id) {
            continue;
        }
        pending.push(Run {
            id,
            state: RunState::Queued,
            reason: None,
            created_at: now,
            started_at: None,
            finished_at: None,
            late_seconds: r.scheduled_at.map_or(0, |t| (now - t).max(0)),
            pid: None,
            runner: None,
            exit_code: None,
            attempt,
            retry_of: Some(r.id.clone()),
            ..r.clone()
        });
    }
    for retry in pending {
        if store.insert_run(&retry)? {
            history.push(retry);
        }
    }
    Ok(())
}

/// Start a manual run. The same `key` names the same run, so a retried
/// command starts it once. Returns the run id.
pub fn start_manual(
    store: &Store,
    automation: &str,
    key: &str,
    now: i64,
    exec: &mut dyn Executor,
) -> Result<String, StoreError> {
    start_manual_with_event(store, automation, key, None, now, exec)
}

/// [`start_manual`] with an event (`run --event`), as a watch line would
/// bring. A person's run skips the cooldown and cap, never the one live run:
/// beside a live run it is recorded `skipped: previous_run_running`. Its
/// condition still runs.
pub fn start_manual_with_event(
    store: &Store,
    automation: &str,
    key: &str,
    event: Option<&str>,
    now: i64,
    exec: &mut dyn Executor,
) -> Result<String, StoreError> {
    let a = store.get(automation)?;
    if let Some(h) = &a.handoff {
        return Err(crate::store::moving(&a, h));
    }
    let run = Run {
        id: manual_run_id(&a.id, key),
        automation: a.id.clone(),
        trigger: "manual".into(),
        event: event.map(clip_event),
        dropped: 0,
        scheduled_at: None,
        state: RunState::Queued,
        reason: None,
        created_at: now,
        started_at: None,
        finished_at: None,
        late_seconds: 0,
        pid: None,
        runner: None,
        exit_code: None,
        version: a.version,
        attempt: 0,
        retry_of: None,
    };
    let id = run.id.clone();
    let _launch = LaunchLock::acquire(store, &a.id)?;
    let history = store.runs(&a.id)?;
    if history.iter().any(|r| r.id == id) {
        return Ok(id);
    }
    let one_live = Gate::default();
    if let Verdict::Busy { .. } = verdict(&one_live, &history, now, &|pid| exec.is_alive(pid)) {
        let skipped = Run {
            state: RunState::Skipped,
            reason: Some("previous_run_running".into()),
            finished_at: Some(now),
            ..run
        };
        store.insert_run(&skipped)?;
        return Ok(id);
    }
    if store.insert_run(&run)? {
        start_run(store, run, now, exec)?;
    }
    Ok(id)
}

/// What a watch event did.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum EventOutcome {
    /// A run started (its id).
    Started(String),
    /// The guardrails dropped it (`paused`, `moving`, or a [`Verdict`]
    /// reason); the automation's dropped count went up.
    Dropped(&'static str),
}

/// A watch event of `automation` at `now`: a run with the event when the
/// guardrails let it, else a counted drop. `key` makes the run id unique.
/// Drops are counted, never rowed, so a log that spews cannot grow the
/// history; the next run carries the count.
pub fn start_event(
    store: &Store,
    automation: &str,
    event: &str,
    key: &str,
    now: i64,
    exec: &mut dyn Executor,
) -> Result<EventOutcome, StoreError> {
    let a = store.get(automation)?;
    let _launch = LaunchLock::acquire(store, &a.id)?;
    let stop = if !a.enabled {
        Some("paused")
    } else if a.fenced() {
        Some("moving")
    } else {
        gate_verdict(store, &a, now, exec)?.reason()
    };
    if let Some(why) = stop {
        store.add_dropped(&a.id)?;
        return Ok(EventOutcome::Dropped(why));
    }
    let run = Run {
        id: event_run_id(&a.id, key),
        automation: a.id.clone(),
        // `CMUX_AUTOMATION_TRIGGER`: `event` for `--when NAME`, `watch` for `--watch CMD`.
        // `webhook` for `--webhook`.
        trigger: match a.trigger {
            Trigger::Event { .. } => "event",
            Trigger::Webhook { .. } => "webhook",
            _ => "watch",
        }
        .into(),
        event: Some(clip_event(event)),
        dropped: store.take_dropped(&a.id)?,
        scheduled_at: None,
        state: RunState::Queued,
        reason: None,
        created_at: now,
        started_at: None,
        finished_at: None,
        late_seconds: 0,
        pid: None,
        runner: None,
        exit_code: None,
        version: a.version,
        attempt: 0,
        retry_of: None,
    };
    let id = run.id.clone();
    if store.insert_run(&run)? {
        start_run(store, run, now, exec)?;
    }
    Ok(EventOutcome::Started(id))
}

/// Record how a run ended.
pub fn finish(
    store: &Store,
    automation: &str,
    run: &str,
    outcome: ExecOutcome,
    now: i64,
) -> Result<(), StoreError> {
    let Some(mut r) = store.run(automation, run)? else {
        return Err(StoreError::NotFound(run.into()));
    };
    let (state, reason, code) = match outcome {
        ExecOutcome::Exited { code: 0 } => (RunState::Succeeded, None, Some(0)),
        ExecOutcome::Exited { code } => {
            (RunState::Failed, Some(format!("exit_{code}")), Some(code))
        }
        ExecOutcome::Signaled { signal } => {
            (RunState::Failed, Some(format!("signal_{signal}")), None)
        }
        ExecOutcome::TimedOut => (RunState::Failed, Some("timeout".into()), None),
        ExecOutcome::Error(why) => (RunState::Failed, Some(format!("error: {why}")), None),
        ExecOutcome::Skipped { reason } => (RunState::Skipped, Some(reason), None),
        ExecOutcome::Refused { reason } => (RunState::Failed, Some(reason), None),
    };
    r.state = state;
    r.reason = reason;
    r.exit_code = code;
    r.finished_at = Some(now);
    store.put_run(&r)
}

/// After a runner (re)starts: a `running` row whose process is gone failed
/// with `runner_died`. It is never re-run by itself, because its agent may
/// have done part of the work. Returns how many rows were fixed.
pub fn recover_orphans(
    store: &Store,
    now: i64,
    exec: &mut dyn Executor,
) -> Result<usize, StoreError> {
    let mut fixed = 0;
    for a in store.list()? {
        for mut r in store.runs(&a.id)? {
            if r.state == RunState::Running && !r.pid.is_some_and(|p| exec.is_alive(p)) {
                r.state = RunState::Failed;
                r.reason = Some("runner_died".into());
                r.finished_at = Some(now);
                store.put_run(&r)?;
                fixed += 1;
            }
        }
    }
    Ok(fixed)
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;
    use std::fs;

    use super::*;
    use crate::automation::{AutomationSpec, Body};

    struct RacingManualExec {
        store: Store,
        automation_id: String,
        injected: Cell<bool>,
        started: Vec<String>,
    }

    impl Executor for RacingManualExec {
        fn start(&mut self, job: &Job) -> Result<u32, String> {
            self.started.push(job.run.clone());
            Ok(999)
        }

        fn is_alive(&self, pid: u32) -> bool {
            if pid == 111 && !self.injected.replace(true) {
                let manual = Run {
                    id: manual_run_id(&self.automation_id, "concurrent-manual"),
                    automation: self.automation_id.clone(),
                    trigger: "manual".into(),
                    event: None,
                    dropped: 0,
                    scheduled_at: None,
                    state: RunState::Running,
                    reason: None,
                    created_at: 60,
                    started_at: Some(60),
                    finished_at: None,
                    late_seconds: 0,
                    pid: Some(222),
                    runner: None,
                    exit_code: None,
                    version: 1,
                    attempt: 0,
                    retry_of: None,
                };
                let _ = self.store.put_run(&manual);
            }
            pid == 222
        }
    }

    #[test]
    fn tick_reloads_history_before_launch_so_concurrent_manual_run_blocks_queued_work()
    -> Result<(), Box<dyn std::error::Error>> {
        let root = std::env::temp_dir()
            .join(format!("cmux-automations-runner-race-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let store = Store::open(&root)?;
        let a = store.create(
            AutomationSpec {
                name: "race".into(),
                trigger: Trigger::Every { seconds: 60, anchor: 0 },
                body: Body::Command { command: "true".into(), folder: None },
                catch_up: CatchUp::All { max: 5 },
                timeout_seconds: 60,
                enabled: true,
                gate: Gate::default(),
            },
            0,
        )?;
        // Seed a stale dead running row so `verdict` queries `is_alive(111)` mid-tick.
        store.put_run(&Run {
            id: run_id(&a.id, 0),
            automation: a.id.clone(),
            trigger: "schedule".into(),
            event: None,
            dropped: 0,
            scheduled_at: Some(0),
            state: RunState::Running,
            reason: None,
            created_at: 0,
            started_at: Some(0),
            finished_at: None,
            late_seconds: 0,
            pid: Some(111),
            runner: None,
            exit_code: None,
            version: a.version,
            attempt: 0,
            retry_of: None,
        })?;
        // Also seed a retryable failed row whose retry comes due at t=60.
        store.put_run(&Run {
            id: "run_failed_retryable".into(),
            automation: a.id.clone(),
            trigger: "manual".into(),
            event: None,
            dropped: 0,
            scheduled_at: None,
            state: RunState::Failed,
            reason: Some("start_failed: transient".into()),
            created_at: 10,
            started_at: Some(10),
            finished_at: Some(10),
            late_seconds: 0,
            pid: None,
            runner: None,
            exit_code: None,
            version: a.version,
            attempt: 0,
            retry_of: None,
        })?;

        let mut exec = RacingManualExec {
            store: store.clone(),
            automation_id: a.id.clone(),
            injected: Cell::new(false),
            started: Vec::new(),
        };
        let report = tick(&store, 60, &mut exec)?;
        assert!(exec.injected.get(), "concurrent manual run should have been injected mid-tick");
        assert!(
            report.started.is_empty() && exec.started.is_empty(),
            "queued work must not start beside a concurrent live manual run"
        );
        let _ = fs::remove_dir_all(&root);
        Ok(())
    }

    #[test]
    fn concurrent_tick_and_manual_run_never_start_two_live_processes()
    -> Result<(), Box<dyn std::error::Error>> {
        use std::collections::HashSet;
        use std::sync::atomic::{AtomicU32, AtomicUsize, Ordering};
        use std::sync::{Arc, Barrier, Mutex};
        use std::time::Duration;

        struct SharedExec {
            next_pid: Arc<AtomicU32>,
            started: Arc<AtomicUsize>,
            live: Arc<Mutex<HashSet<u32>>>,
        }

        impl Executor for SharedExec {
            fn start(&mut self, _job: &Job) -> Result<u32, String> {
                let pid = self.next_pid.fetch_add(1, Ordering::SeqCst);
                self.started.fetch_add(1, Ordering::SeqCst);
                if let Ok(mut live) = self.live.lock() {
                    live.insert(pid);
                }
                std::thread::sleep(Duration::from_millis(15));
                Ok(pid)
            }

            fn is_alive(&self, pid: u32) -> bool {
                self.live.lock().is_ok_and(|live| live.contains(&pid))
            }
        }

        for round in 0..4u32 {
            let root = std::env::temp_dir()
                .join(format!("cmux-automations-launch-lock-{}-{round}", std::process::id()));
            let _ = fs::remove_dir_all(&root);
            let store = Store::open(&root)?;
            let a = store.create(
                AutomationSpec {
                    name: "shared-guard".into(),
                    trigger: Trigger::Every { seconds: 60, anchor: 0 },
                    body: Body::Command { command: "true".into(), folder: None },
                    catch_up: CatchUp::All { max: 5 },
                    timeout_seconds: 60,
                    enabled: true,
                    gate: Gate::default(),
                },
                0,
            )?;

            let next_pid = Arc::new(AtomicU32::new(1000));
            let started = Arc::new(AtomicUsize::new(0));
            let live = Arc::new(Mutex::new(HashSet::new()));
            let barrier = Arc::new(Barrier::new(2));

            let s1 = store.clone();
            let b1 = barrier.clone();
            let mut e1 = SharedExec {
                next_pid: next_pid.clone(),
                started: started.clone(),
                live: live.clone(),
            };
            let t_tick = std::thread::Builder::new().name("test-runner-tick".into()).spawn(
                move || -> Result<TickReport, StoreError> {
                    b1.wait();
                    tick(&s1, 60, &mut e1)
                },
            )?;

            let s2 = store.clone();
            let aid = a.id.clone();
            let b2 = barrier.clone();
            let mut e2 = SharedExec {
                next_pid: next_pid.clone(),
                started: started.clone(),
                live: live.clone(),
            };
            let t_manual = std::thread::Builder::new().name("test-runner-manual".into()).spawn(
                move || -> Result<String, StoreError> {
                    b2.wait();
                    start_manual_with_event(&s2, &aid, "manual-key", None, 60, &mut e2)
                },
            )?;

            let _ = t_tick.join().map_err(|_| "tick thread panicked")??;
            let _ = t_manual.join().map_err(|_| "manual thread panicked")??;
            assert_eq!(
                started.load(Ordering::SeqCst),
                1,
                "round {round}: concurrent tick and manual run must start at most one live process"
            );
            let _ = fs::remove_dir_all(&root);
        }
        Ok(())
    }
}
