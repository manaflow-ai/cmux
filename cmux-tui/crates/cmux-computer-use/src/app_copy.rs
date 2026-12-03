//! An agent's own copy of an app, and its pause between steps.
//!
//! `launch_app` with `own_copy` starts a copy of the app that belongs to one
//! agent session: its own bundle (a copy-on-write clone where the file
//! system has one), its own app id, its own home folder, its own process. So
//! two agents working in "the same" app never type into each other's
//! windows, and an agent never touches the person's own window of it.
//!
//! While the agent's model is thinking, nothing needs to run in its copy: a
//! short [`Bounds::grace`] after a call returns (and at once when the
//! agent's turn ends, `session/idle`) the copy's process tree is paused, and
//! the session's next call resumes it before it reads or acts.
//!
//! Nothing stays paused for ever:
//! - every call of the session resumes its copies first, on every path (the
//!   [`Step`] guard re-arms the pause on drop, an error or a panic included);
//! - a watchdog thread resumes a copy paused longer than
//!   [`Bounds::max_pause`] (a lost turn end, an agent that never came back);
//! - a session unused for [`Bounds::idle_lease`] has its copies quit and
//!   their files removed, as the session's end does;
//! - the platform starts a copy in a process group that is killed when this
//!   process ends, however it ends (the pause signals the app's own tree,
//!   never that group's watchdog), and removes a dead worker's leftover copies
//!   when the next one starts ([`CopyHost::reclaim`]).
//!
//! The platform side is a [`CopyHost`] (macOS: `platform/macos/app_copy.rs`);
//! a desktop without one refuses `own_copy`.

use std::collections::HashMap;
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use crate::desktop::{App, DResult, DesktopError};

/// How many app copies one session may hold at once.
pub const MAX_COPIES_PER_SESSION: usize = 4;

/// One running copy, as its host started it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CopyProc {
    /// The app as the desktop lists it: the copy's own id and its pid.
    pub app: App,
    /// The app id it is a copy of (what policy and approvals match on).
    pub original: String,
    /// The host's own handle for it (macOS: the copy's folder name).
    pub key: String,
}

/// The platform side: start, pause, resume and end copies.
pub trait CopyHost: Send + Sync {
    /// Makes and starts a copy of the installed app `app_id` (an id the
    /// desktop launches by). Returns once its process runs.
    fn start(&self, app_id: &str) -> DResult<CopyProc>;
    /// Pauses the copy's process and every process it started.
    fn pause(&self, copy: &CopyProc) -> bool;
    /// Resumes what [`Self::pause`] paused.
    fn resume(&self, copy: &CopyProc) -> bool;
    /// Whether the copy's process still runs.
    fn alive(&self, copy: &CopyProc) -> bool;
    /// Resumes, quits and removes the copy and its files.
    fn end(&self, copy: &CopyProc);
}

/// The bounds of a pause and a lease.
#[derive(Clone, Copy, Debug)]
pub struct Bounds {
    /// How long after a call returns its session's copies are paused (a
    /// burst of calls keeps them running).
    pub grace: Duration,
    /// The longest a copy stays paused; then the watchdog resumes it.
    pub max_pause: Duration,
    /// A session unused this long has its copies ended.
    pub idle_lease: Duration,
    /// How often the watchdog looks when nothing woke it.
    pub tick: Duration,
}

impl Default for Bounds {
    fn default() -> Self {
        Self {
            grace: Duration::from_millis(750),
            max_pause: Duration::from_secs(15 * 60),
            idle_lease: Duration::from_secs(2 * 3600),
            tick: Duration::from_secs(1),
        }
    }
}

#[derive(Debug)]
struct Lease {
    copies: Vec<CopyProc>,
    /// Calls of the session running now (never paused while one runs).
    in_flight: u32,
    /// When the pause is due (after the grace), if armed.
    pause_due: Option<Instant>,
    /// When its copies were paused, while they are.
    paused_at: Option<Instant>,
    last_use: Instant,
}

impl Lease {
    fn new(now: Instant) -> Self {
        Self { copies: Vec::new(), in_flight: 0, pause_due: None, paused_at: None, last_use: now }
    }
}

#[derive(Default)]
struct State {
    leases: HashMap<String, Lease>,
    /// The watchdog thread runs.
    watching: bool,
    closed: bool,
}

/// What [`AppCopies::stats`] answers: counts and the last wake.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Stats {
    pub copies: usize,
    pub paused: usize,
    pub pauses: u64,
    pub resumes: u64,
    /// Resumes the watchdog did because a pause ran past its bound.
    pub forced_resumes: u64,
}

/// What the registry, its step guards and its watchdog share.
struct Shared {
    host: Arc<dyn CopyHost>,
    bounds: Bounds,
    state: Mutex<State>,
    wake: Condvar,
    stats: Mutex<Stats>,
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// One call of a session: its copies run until the guard drops, then the
/// pause is armed again.
pub struct Step {
    copies: Option<Arc<Shared>>,
    session: String,
}

impl Drop for Step {
    fn drop(&mut self) {
        if let Some(copies) = self.copies.take() {
            copies.step_done(&self.session);
        }
    }
}

/// Every session's app copies on this machine. Dropping it ends every copy
/// and stops the watchdog (which holds only the shared state).
pub struct AppCopies(Arc<Shared>);

impl AppCopies {
    pub fn new(host: Arc<dyn CopyHost>, bounds: Bounds) -> Arc<Self> {
        Arc::new(Self(Arc::new(Shared {
            host,
            bounds,
            state: Mutex::new(State::default()),
            wake: Condvar::new(),
            stats: Mutex::new(Stats::default()),
        })))
    }

    /// Starts (or hands back) the session's copy of `app_id`.
    pub fn lease(&self, session: &str, app_id: &str) -> DResult<App> {
        self.0.lease(session, app_id)
    }

    /// A call of `session` starts: its copies run until the [`Step`] drops.
    pub fn step(&self, session: &str) -> Step {
        self.0.step(session)
    }

    /// The agent's turn ended (`session/idle`; with `prefix`, every session
    /// whose key starts with `session`): its copies pause now, not after the
    /// grace.
    pub fn turn_ended(&self, session: &str, prefix: bool) {
        self.0.turn_ended(session, prefix);
    }

    /// The session ended: its copies quit and their files go.
    pub fn end(&self, session: &str) {
        self.0.end(session);
    }

    /// The app id a copy id stands for, when `app_id` is one of the copies.
    pub fn original_of(&self, app_id: &str) -> Option<String> {
        self.0.original_of(app_id)
    }

    /// The session whose copy runs as `pid`, if any.
    pub fn owner_of_pid(&self, pid: u32) -> Option<String> {
        self.0.owner_of_pid(pid)
    }

    /// Whether any session other than `session` holds a copy.
    pub fn others_hold_copies(&self, session: &str) -> bool {
        self.0.others_hold_copies(session)
    }

    pub fn stats(&self) -> Stats {
        self.0.stats()
    }

    /// Ends every copy (the worker is going away).
    pub fn close(&self) {
        self.0.close();
    }
}

impl Drop for AppCopies {
    fn drop(&mut self) {
        self.0.close();
    }
}

impl Shared {
    /// Starts (or hands back) the session's copy of `app_id`.
    fn lease(self: &Arc<Self>, session: &str, app_id: &str) -> DResult<App> {
        let quit = {
            let mut state = lock(&self.state);
            if state.closed {
                return Err(DesktopError::Failed("Computer Use is shutting down".into()));
            }
            let now = Instant::now();
            let lease = state.leases.entry(session.to_string()).or_insert_with(|| Lease::new(now));
            lease.last_use = now;
            // A paused copy has not quit; only running ones are asked.
            let (live, quit): (Vec<_>, Vec<_>) = if lease.paused_at.is_some() {
                (std::mem::take(&mut lease.copies), Vec::new())
            } else {
                lease.copies.drain(..).partition(|c| self.host.alive(c))
            };
            lease.copies = live;
            if let Some(copy) =
                lease.copies.iter().find(|c| c.original.eq_ignore_ascii_case(app_id))
            {
                let app = copy.app.clone();
                drop(state);
                quit.iter().for_each(|c| self.host.end(c));
                return Ok(app);
            }
            if lease.copies.len() >= MAX_COPIES_PER_SESSION {
                drop(state);
                quit.iter().for_each(|c| self.host.end(c));
                return Err(DesktopError::Unsupported(format!(
                    "this session already runs {MAX_COPIES_PER_SESSION} app copies; work in one of them"
                )));
            }
            quit
        };
        quit.iter().for_each(|c| self.host.end(c));
        // Started outside the lock: a copy takes a moment to make and start.
        let copy = self.host.start(app_id)?;
        let app = copy.app.clone();
        {
            let mut state = lock(&self.state);
            if state.closed {
                drop(state);
                self.host.end(&copy);
                return Err(DesktopError::Failed("Computer Use is shutting down".into()));
            }
            let now = Instant::now();
            let lease = state.leases.entry(session.to_string()).or_insert_with(|| Lease::new(now));
            lease.copies.push(copy);
            lease.last_use = now;
            self.ensure_watchdog(&mut state);
        }
        lock(&self.stats).copies += 1;
        Ok(app)
    }

    /// A call of `session` starts: its copies run until the [`Step`] drops.
    fn step(self: &Arc<Self>, session: &str) -> Step {
        let mut state = lock(&self.state);
        let Some(lease) = state.leases.get_mut(session) else {
            return Step { copies: None, session: String::new() };
        };
        lease.in_flight += 1;
        lease.pause_due = None;
        lease.last_use = Instant::now();
        if lease.paused_at.take().is_some() {
            for copy in &lease.copies {
                self.host.resume(copy);
            }
            lock(&self.stats).resumes += 1;
        }
        Step { copies: Some(Arc::clone(self)), session: session.to_string() }
    }

    fn step_done(&self, session: &str) {
        let mut state = lock(&self.state);
        let Some(lease) = state.leases.get_mut(session) else { return };
        lease.in_flight = lease.in_flight.saturating_sub(1);
        lease.last_use = Instant::now();
        if lease.in_flight == 0 && !lease.copies.is_empty() {
            lease.pause_due = Some(Instant::now() + self.bounds.grace);
            self.wake.notify_all();
        }
    }

    /// The agent's turn ended (`session/idle`; with `prefix`, every session
    /// whose key starts with `session`): its copies pause now, not after the
    /// grace.
    fn turn_ended(&self, session: &str, prefix: bool) {
        let mut state = lock(&self.state);
        let now = Instant::now();
        for (key, lease) in state.leases.iter_mut() {
            let hit = if prefix { key.starts_with(session) } else { key == session };
            if hit && lease.in_flight == 0 {
                self.pause_lease(lease, now);
            }
        }
    }

    /// The session ended: its copies quit and their files go.
    fn end(&self, session: &str) {
        let lease = lock(&self.state).leases.remove(session);
        if let Some(lease) = lease {
            for copy in &lease.copies {
                self.host.end(copy);
            }
        }
    }

    /// The app id a copy id stands for, when `app_id` is one of the copies.
    fn original_of(&self, app_id: &str) -> Option<String> {
        let state = lock(&self.state);
        state
            .leases
            .values()
            .flat_map(|l| &l.copies)
            .find_map(|c| c.app.id.eq_ignore_ascii_case(app_id).then(|| c.original.clone()))
    }

    /// The session whose copy runs as `pid`, if any.
    fn owner_of_pid(&self, pid: u32) -> Option<String> {
        let state = lock(&self.state);
        state
            .leases
            .iter()
            .find(|(_, l)| l.copies.iter().any(|c| c.app.pid == pid))
            .map(|(s, _)| s.clone())
    }

    /// Whether any session other than `session` holds a copy.
    fn others_hold_copies(&self, session: &str) -> bool {
        lock(&self.state).leases.iter().any(|(s, l)| s != session && !l.copies.is_empty())
    }

    fn stats(&self) -> Stats {
        let state = lock(&self.state);
        let mut stats = *lock(&self.stats);
        stats.copies = state.leases.values().map(|l| l.copies.len()).sum();
        stats.paused =
            state.leases.values().filter(|l| l.paused_at.is_some()).map(|l| l.copies.len()).sum();
        stats
    }

    /// Ends every copy (the worker is going away).
    fn close(&self) {
        let leases: Vec<Lease> = {
            let mut state = lock(&self.state);
            state.closed = true;
            self.wake.notify_all();
            state.leases.drain().map(|(_, l)| l).collect()
        };
        for lease in leases {
            for copy in &lease.copies {
                self.host.end(copy);
            }
        }
    }

    fn pause_lease(&self, lease: &mut Lease, now: Instant) {
        lease.pause_due = None;
        if lease.paused_at.is_some() || lease.copies.is_empty() {
            return;
        }
        for copy in &lease.copies {
            self.host.pause(copy);
        }
        lease.paused_at = Some(now);
        lock(&self.stats).pauses += 1;
    }

    fn ensure_watchdog(self: &Arc<Self>, state: &mut State) {
        if state.watching {
            return;
        }
        let shared = Arc::clone(self);
        let tick = self.bounds.tick;
        let started = std::thread::Builder::new()
            .name("cu-app-copies".into())
            .spawn(move || watch(shared, tick));
        state.watching = started.is_ok();
    }

    /// One watchdog pass: due pauses, pauses past their bound, idle leases
    /// and copies that quit. When the next pass is due.
    fn pass(&self) -> Option<Duration> {
        let mut ended = Vec::new();
        let mut next = self.bounds.tick;
        {
            let mut state = lock(&self.state);
            if state.closed {
                return None;
            }
            let now = Instant::now();
            let mut idle = Vec::new();
            for (session, lease) in state.leases.iter_mut() {
                if lease.in_flight > 0 {
                    continue;
                }
                if let Some(due) = lease.pause_due {
                    if due <= now {
                        self.pause_lease(lease, now);
                    } else {
                        next = next.min(due - now);
                    }
                }
                if let Some(at) = lease.paused_at
                    && now.duration_since(at) >= self.bounds.max_pause
                {
                    for copy in &lease.copies {
                        self.host.resume(copy);
                    }
                    lease.paused_at = None;
                    lock(&self.stats).forced_resumes += 1;
                }
                if now.duration_since(lease.last_use) >= self.bounds.idle_lease {
                    idle.push(session.clone());
                    continue;
                }
                // A copy that quit (the agent closed it, or it crashed) is
                // removed with its files. Only a running copy is asked: a
                // paused one has not quit.
                if lease.paused_at.is_none() {
                    let (live, dead): (Vec<_>, Vec<_>) =
                        lease.copies.drain(..).partition(|c| self.host.alive(c));
                    lease.copies = live;
                    ended.extend(dead);
                }
            }
            for session in idle {
                if let Some(lease) = state.leases.remove(&session) {
                    ended.extend(lease.copies);
                }
            }
            state.leases.retain(|_, l| !l.copies.is_empty() || l.in_flight > 0);
        }
        for copy in &ended {
            self.host.end(copy);
        }
        Some(next)
    }
}

/// The watchdog: runs until the registry closes (its owner dropped it).
fn watch(shared: Arc<Shared>, tick: Duration) {
    let mut wait = tick;
    loop {
        {
            let state = lock(&shared.state);
            if state.closed {
                return;
            }
            let _ = shared.wake.wait_timeout(state, wait);
        }
        match shared.pass() {
            Some(next) => wait = next.max(Duration::from_millis(10)),
            None => return,
        }
    }
}

#[cfg(test)]
#[path = "app_copy_tests.rs"]
mod tests;
