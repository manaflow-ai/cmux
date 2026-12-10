//! Idle-close of detached terminals (`terminal-idle-close-v1`).
//!
//! A terminal may carry a durable idle-close policy in the workspace registry.
//! The owner's reaper periodically calls [`Mux::reap_idle_terminals`] with the
//! current time; a terminal that has had no attached view for at least its
//! policy is closed through the same path as `close-terminal` and
//! `terminal.close`.
//!
//! Unattached time is measured by this owner process only. After an owner
//! restart the clock starts again at the first reaper pass, so a restart can
//! delay a close but never make it early.
//!
//! The reaper is deadline-driven: it sleeps until the earliest unattached
//! terminal's policy is due, and is woken early when a policy changes or a
//! view detaches. With no policy-bearing terminal it blocks indefinitely
<<<<<<< ours
//! (it used to tick every 15 s whether or not any policy existed). The idle
//! freeing timer (`idle_freeing.rs`) runs on the same thread and deadline.
=======
//! (it used to tick every 15 s whether or not any policy existed).
//!
//! Unattached time counts the time the Mac slept (see [`IdleMoment`]), and
//! the reaper's wait to a deadline is at most [`IDLE_CLOSE_SLEEP_RECHECK`]:
//! it waits on the awake clock, which stops while the Mac sleeps, so a sleep
//! past a policy is seen within that long of waking.
>>>>>>> theirs

use std::sync::mpsc::{self, RecvTimeoutError};
use std::thread::JoinHandle;
use std::time::SystemTime;

use super::*;

/// Kept for API compatibility: the reaper no longer ticks. It wakes at the
/// next policy deadline or when a policy or an attachment changes.
pub const IDLE_CLOSE_REAP_INTERVAL: Duration = Duration::from_secs(15);

const IDLE_CLOSE_MUTATION_ORIGIN: &str = "cmux-tui-idle-close";

/// The longest the reaper waits for a deadline on the awake clock: a sleep
/// the awake clock never counts is seen by the wall clock within this long of
/// waking. Policies are unchanged; this only bounds how late a close can be.
pub(crate) const IDLE_CLOSE_SLEEP_RECHECK: Duration = Duration::from_secs(10 * 60);

/// A moment by two clocks. `Instant` is the awake clock on a Mac
/// (`CLOCK_UPTIME_RAW`): it stops while the Mac sleeps, so on a laptop that
/// sleeps every night an idle-close policy counted on it alone took far
/// longer than its real time (the same bug kept abandoned terminal hosts 8 to
/// 16 days on Leo's Mac, cmux#48608). The wall clock counts sleep; a wall
/// clock set back counts nothing, and the awake time still does.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct IdleMoment {
    pub(crate) awake: Instant,
    pub(crate) wall: SystemTime,
}

impl IdleMoment {
    /// The longer of the awake and the wall time from `earlier` to `self`.
    pub(crate) fn since(self, earlier: Self) -> Duration {
        let awake = self.awake.saturating_duration_since(earlier.awake);
        awake.max(self.wall.duration_since(earlier.wall).unwrap_or_default())
    }
}

/// One policy-bearing terminal as observed by a single reaper tick.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct IdleCandidate<'a> {
    pub(crate) terminal_id: &'a str,
    pub(crate) idle_close: Duration,
    /// Some client holds an attach stream on one of the terminal's views.
    pub(crate) attached: bool,
    /// Newest attach epoch over the terminal's views. A change means a view
    /// attached since the previous tick, even if it detached again.
    pub(crate) attach_epoch: u64,
}

#[derive(Debug, Clone, Copy)]
struct Unattached {
    since: IdleMoment,
    attach_epoch: u64,
}

/// Pure idle bookkeeping, driven by an injected clock.
#[derive(Debug, Default)]
pub(crate) struct IdleCloseTracker {
    unattached: HashMap<String, Unattached>,
}

impl IdleCloseTracker {
    /// Advance to `now` (awake clock) and `wall` (wall clock) and return the
    /// terminals whose continuous unattached time, sleep included, has
    /// reached their policy. Terminals absent from `candidates` (no policy,
    /// closed, or cleared) are forgotten.
    pub(crate) fn due(
        &mut self,
        now: Instant,
        wall: SystemTime,
        candidates: &[IdleCandidate<'_>],
    ) -> Vec<String> {
        let now = IdleMoment { awake: now, wall };
        let live: HashSet<&str> =
            candidates.iter().map(|candidate| candidate.terminal_id).collect();
        self.unattached.retain(|terminal_id, _| live.contains(terminal_id.as_str()));
        let mut due = Vec::new();
        for candidate in candidates {
            if candidate.attached {
                self.unattached.remove(candidate.terminal_id);
                continue;
            }
            let fresh = Unattached { since: now, attach_epoch: candidate.attach_epoch };
            let entry = self.unattached.entry(candidate.terminal_id.to_string()).or_insert(fresh);
            if entry.attach_epoch != candidate.attach_epoch {
                *entry = fresh;
            }
            if now.since(entry.since) >= candidate.idle_close {
                due.push(candidate.terminal_id.to_string());
            }
        }
        due
    }

    /// When, on the awake clock, the reaper should look again: when the
    /// earliest tracked unattached terminal becomes due, but at most
    /// [`IDLE_CLOSE_SLEEP_RECHECK`] after `now`, so a sleep (which the awake
    /// clock does not count) is noticed soon after waking.
    pub(crate) fn next_deadline(
        &self,
        now: Instant,
        wall: SystemTime,
        candidates: &[IdleCandidate<'_>],
    ) -> Option<Instant> {
        let moment = IdleMoment { awake: now, wall };
        candidates
            .iter()
            .filter(|candidate| !candidate.attached)
            .filter_map(|candidate| {
                let entry = self.unattached.get(candidate.terminal_id)?;
                let left = candidate.idle_close.saturating_sub(moment.since(entry.since));
                now.checked_add(left.min(IDLE_CLOSE_SLEEP_RECHECK))
            })
            .min()
    }

    pub(crate) fn forget(&mut self, terminal_id: &str) {
        self.unattached.remove(terminal_id);
    }

    #[cfg(test)]
    pub(crate) fn tracked(&self) -> usize {
        self.unattached.len()
    }
}

impl Mux {
    /// Store (`Some`) or clear (`None`, never close) one hosted terminal's
    /// idle-close policy. `terminal_id` is the stable host id.
    pub fn set_terminal_idle_policy(
        &self,
        terminal_id: &str,
        idle_close_seconds: Option<u64>,
    ) -> anyhow::Result<()> {
        let result = {
            let mut registry = self.workspace_registry.lock().unwrap();
            registry.set_terminal_idle_policy(terminal_id, idle_close_seconds)
        };
        self.wake_idle_close_reaper();
        result
    }

    /// The stored idle-close policy of one hosted terminal.
    pub fn terminal_idle_policy(&self, terminal_id: &str) -> anyhow::Result<Option<u64>> {
        self.workspace_registry.lock().unwrap().terminal_idle_policy(terminal_id)
    }

    /// One reaper tick at `now` (awake clock) and `wall` (wall clock): close
    /// every policy-bearing terminal that has had no attached view for at
    /// least its policy, the Mac's sleep included. Returns the host ids of
    /// the terminals it closed.
    pub fn reap_idle_terminals(&self, now: Instant, wall: SystemTime) -> Vec<String> {
        self.reap_idle_terminals_until_next(now, wall).0
    }

    /// One reaper pass, plus when the next pass is due on the awake clock
    /// (`None`: no unattached policy-bearing terminal, wait for a change).
    pub(crate) fn reap_idle_terminals_until_next(
        &self,
        now: Instant,
        wall: SystemTime,
    ) -> (Vec<String>, Option<Instant>) {
        let (pruned, policies) = {
            let mut registry = self.workspace_registry.lock().unwrap();
            (registry.prune_terminal_idle_policies(), registry.live_terminal_idle_policies())
        };
        if let Err(error) = pruned {
            self.report_internal_diagnostic(format!("idle-close policy prune failed: {error}"));
        }
        let policies = match policies {
            Ok(policies) => policies,
            Err(error) => {
                self.report_internal_diagnostic(format!("idle-close policy read failed: {error}"));
                // Retry after a bounded pause; a read failure is not idle.
                return (Vec::new(), Some(now + IDLE_CLOSE_READ_RETRY));
            }
        };
        if policies.is_empty() {
            self.idle_close.lock().unwrap().due(now, wall, &[]);
            return (Vec::new(), None);
        }
        let placements = self.terminal_placements_by_host();
        let candidates: Vec<IdleCandidate<'_>> = policies
            .iter()
            .map(|policy| {
                let surfaces = views(&placements, &policy.terminal_id);
                let (attached, attach_epoch) = self.clients.attach_observation(surfaces);
                IdleCandidate {
                    terminal_id: &policy.terminal_id,
                    idle_close: Duration::from_secs(policy.idle_close_seconds),
                    attached,
                    attach_epoch,
                }
            })
            .collect();
        let due = self.idle_close.lock().unwrap().due(now, wall, &candidates);
        let any_due = !due.is_empty();
        let mut closed = Vec::with_capacity(due.len());
        for terminal_id in due {
            // Whatever happens next, this terminal's idle period is over: a
            // late attach resets it, and a failed close is retried after
            // another full period instead of on every tick.
            self.idle_close.lock().unwrap().forget(&terminal_id);
            if self.clients.attach_observation(views(&placements, &terminal_id)).0 {
                continue;
            }
            let incarnation = policies
                .iter()
                .find(|policy| policy.terminal_id == terminal_id)
                .and_then(|policy| policy.incarnation.clone());
            match self.close_terminal_with_mutation(
                &terminal_id,
                incarnation.as_deref(),
                None,
                None,
                &WorkspaceMutation::daemon_local(IDLE_CLOSE_MUTATION_ORIGIN),
            ) {
                Ok(_) => closed.push(terminal_id),
                Err(error) => self.report_internal_diagnostic(format!(
                    "idle-close of terminal {terminal_id} failed: {error}"
                )),
            }
        }
        // A closed or forgotten terminal is re-tracked from `now` on the
        // next pass, so the deadline below covers only live periods.
        let next = self.idle_close.lock().unwrap().next_deadline(now, wall, &candidates);
        // A due terminal was forgotten even when its close failed or a view
        // attached at the recheck; without a pass now it would never be
        // re-tracked and the reaper would block with no deadline.
        let next = if !any_due && next.is_none_or(|next| next > now) {
            next
        } else {
            // Something changed this pass: evaluate again at once so the
            // tracker records fresh periods for the terminals it forgot.
            Some(now)
        };
        (closed, next)
    }

    /// Wakes the idle-close reaper (a policy or an attachment changed).
    pub(crate) fn wake_idle_close_reaper(&self) {
        if let Some(waker) = self.idle_close_waker.lock().unwrap().as_ref() {
            let _ = waker.send(ReaperMessage::Wake);
        }
    }

    /// Every surface a client can attach to for a terminal, grouped by the
    /// stable host id it presents: placed views plus the catalog runtime,
    /// which resource clients attach to even when the terminal is unplaced.
    pub(super) fn terminal_placements_by_host(&self) -> HashMap<String, Vec<SurfaceId>> {
        let state = self.state.lock().unwrap();
        let mut placements: HashMap<String, Vec<SurfaceId>> = HashMap::new();
        let surfaces = state.surfaces.values().chain(state.terminal_catalog.values());
        for surface in surfaces {
            if let Some(identity) = self.resource_terminal_host_identity(surface) {
                let views = placements.entry(identity.terminal_id).or_default();
                if !views.contains(&surface.id) {
                    views.push(surface.id);
                }
            }
        }
        placements
    }
}

fn views<'a>(
    placements: &'a HashMap<String, Vec<SurfaceId>>,
    terminal_id: &str,
) -> &'a [SurfaceId] {
    placements.get(terminal_id).map(Vec::as_slice).unwrap_or(&[])
}

/// Retry pause after the registry could not read idle-close policies.
const IDLE_CLOSE_READ_RETRY: Duration = Duration::from_secs(30);

pub(crate) enum ReaperMessage {
    Wake,
    Stop,
}

/// Owner-side idle-close reaper thread. `stop` wakes and joins it; dropping
/// the handle wakes it without joining.
pub struct IdleTerminalReaper {
    stop: Option<mpsc::Sender<ReaperMessage>>,
    thread: Option<JoinHandle<()>>,
}

impl IdleTerminalReaper {
    pub fn stop(mut self) {
        if let Some(stop) = self.stop.take() {
            let _ = stop.send(ReaperMessage::Stop);
        }
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

impl Drop for IdleTerminalReaper {
    fn drop(&mut self) {
        if let Some(stop) = self.stop.take() {
            let _ = stop.send(ReaperMessage::Stop);
        }
    }
}

/// Start the reaper for an owner. It sleeps until the next idle-close
/// deadline, wakes early on policy or attachment changes, and runs until
/// stopped or the mux is gone. `_interval` is unused (no periodic tick).
pub fn start_idle_terminal_reaper(
    mux: Weak<Mux>,
    _interval: Duration,
) -> std::io::Result<IdleTerminalReaper> {
    let (stop, messages) = mpsc::channel::<ReaperMessage>();
    if let Some(owner) = mux.upgrade() {
        *owner.idle_close_waker.lock().unwrap() = Some(stop.clone());
        let waker = stop.clone();
        owner.clients.set_detach_waker(Box::new(move || {
            let _ = waker.send(ReaperMessage::Wake);
        }));
    }
    let thread = std::thread::Builder::new().name("mux-idle-close".into()).spawn(move || {
        loop {
            let Some(owner) = mux.upgrade() else { break };
            let now = Instant::now();
<<<<<<< ours
            let (_, next) = owner.reap_idle_terminals_until_next(now);
            // The freeing timer shares this thread and its one deadline (`idle_freeing.rs`).
            let freeing = owner.free_idle_terminals_until_next(now);
            let next = match (next, freeing) {
                (Some(a), Some(b)) => Some(a.min(b)),
                (a, b) => a.or(b),
            };
=======
            let (_, next) = owner.reap_idle_terminals_until_next(now, SystemTime::now());
>>>>>>> theirs
            drop(owner);
            let message = match next {
                None => messages.recv().map_err(|_| RecvTimeoutError::Disconnected),
                // At most IDLE_CLOSE_SLEEP_RECHECK (see `next_deadline`): this
                // wait is on the awake clock, which stops while the Mac sleeps.
                Some(next) => messages.recv_timeout(next.saturating_duration_since(now)),
            };
            match message {
                Ok(ReaperMessage::Wake) | Err(RecvTimeoutError::Timeout) => {}
                Ok(ReaperMessage::Stop) | Err(RecvTimeoutError::Disconnected) => break,
            }
        }
    })?;
    Ok(IdleTerminalReaper { stop: Some(stop), thread: Some(thread) })
}

#[cfg(test)]
#[path = "idle_close_tests.rs"]
mod tests;
