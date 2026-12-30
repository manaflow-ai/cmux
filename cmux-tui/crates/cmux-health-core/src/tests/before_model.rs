//! Exact BEFORE implementation of `model::Health` (parity oracle).

use super::before_detail as detail;
use crate::detail::Cause;
use crate::policy;
use crate::{Action, Kind, Outcome, PartView, PendingView, Receipt, RepairAction, Snapshot, State};
use std::cmp::Reverse;
use std::collections::{BTreeSet, BinaryHeap, HashMap, VecDeque};

mod evaluate {

    use super::*;

    /// A page stuck by silence while another timed page has been silent at least
    /// [`policy::PAGE_SLOW_SILENT_MS`]: one stall of what they share. `slow` and waited out; past
    /// [`policy::PAGE_SHARED_STALL_MS`] from the oldest silence (and the backoff after the last renderer
    /// restart, [`policy::shared_wait_after`]), the page silent longest alone restarts the renderer
    /// (`Mode::Shared`; past the cap it is `failed` until the oldest restart leaves the window).
    /// `None`: not a shared stall.
    fn shared_stall(slot: usize, silent_ms: u64, siblings: Siblings, now: u64) -> Option<Cond> {
        let other = siblings.other_beat?;
        if other.saturating_add(policy::PAGE_SLOW_SILENT_MS) > now {
            return None;
        }
        let (since, leader) = siblings.oldest?;
        let cause = Cause::PagesStalled { ms: silent_ms };
        if siblings.restarts >= policy::MAX_REPAIRS {
            if leader == slot {
                let stuck = Cond::at(State::Stuck, cause, Mode::Shared);
                return Some(match siblings.restarts_free_at {
                    Some(at) => stuck.until(at),
                    None => stuck,
                });
            }
            let recheck = now.saturating_add(policy::PAGE_SHARED_RECHECK_MS);
            return Some(Cond::at(State::Slow, cause, Mode::Wait).until(recheck));
        }
        let after_restart = siblings
            .restarted_at
            .map_or(0, |at| at.saturating_add(policy::shared_wait_after(siblings.restarts)));
        let escalate_at = since.saturating_add(policy::PAGE_SHARED_STALL_MS).max(after_restart);
        if leader == slot && now >= escalate_at {
            return Some(Cond::at(State::Stuck, cause, Mode::Shared));
        }
        let recheck = now.saturating_add(policy::PAGE_SHARED_RECHECK_MS);
        let next = if escalate_at > now { escalate_at.min(recheck) } else { recheck };
        Some(Cond::at(State::Slow, cause, Mode::Wait).until(next))
    }

    /// When a page stuck by `cause` counts as hung: [`policy::PAGE_HUNG_MS`] after its last progress (a
    /// beat or a `busy` line; for unhandled input, the input or a `busy` line: a page that beats but never
    /// handles the person's typing is reloaded a minute on, not held for good). None for any other part
    /// or cause.
    pub(super) fn hung_at(part: &Part, cause: Cause) -> Option<u64> {
        let s = &part.signals;
        let since = match cause {
            Cause::PageSilent { .. } => s.last_beat,
            Cause::PageInput { .. } => s.input_since,
            _ => return None,
        };
        (part.kind == Kind::Page).then_some(())?;
        Some(since.max(s.busy_at)?.saturating_add(policy::PAGE_HUNG_MS))
    }

    /// The condition of `part` (in `slot`) at `now` (the daemon's start list is pruned).
    pub(super) fn evaluate(part: &mut Part, slot: usize, siblings: Siblings, now: u64) -> Cond {
        let healthy = Cond::default();
        if !part.visible {
            return healthy;
        }
        let s = &mut part.signals;
        let stuck = |cause, mode| Cond::at(State::Stuck, cause, mode);
        let slow = |cause| Cond::at(State::Slow, cause, Mode::Wait);
        match part.kind {
            Kind::Page => {
                let ladder = Mode::Ladder(policy::PAGE_LADDER);
                if s.crashed {
                    return stuck(Cause::PageCrashed, ladder);
                }
                // Its document loads: not hung, whatever the old document's silence or input says. A
                // page in a repair episode keeps the ladder's own boot wait (`policy::wait_after`).
                if let Some(since) = s.loading_since.filter(|_| part.repair.attempt == 0) {
                    let ends = since.saturating_add(policy::PAGE_LOAD_MS);
                    if now < ends {
                        let ms = now.saturating_sub(since);
                        let slow_at = since.saturating_add(policy::PAGE_SLOW_SILENT_MS);
                        let (level, next) = if now >= slow_at {
                            (State::Slow, ends)
                        } else {
                            (State::Healthy, slow_at)
                        };
                        return Cond::at(level, Cause::PageLoading { ms }, Mode::Wait).until(next);
                    }
                }
                // Silent with its siblings: their shared renderer or the Mac stalls, not this page (its
                // unhandled input then waits for the same thread).
                let silent_ms =
                    s.last_beat.filter(|_| !s.resting).map(|beat| now.saturating_sub(beat));
                let shared = silent_ms
                    .filter(|&ms| ms >= policy::PAGE_STUCK_MS)
                    .and_then(|ms| shared_stall(slot, ms, siblings, now));
                if let Some(shared) = shared {
                    return shared;
                }
                // A resting page beats no more until something happens in it: silence is its normal state.
                let silence = s.last_beat.filter(|_| !s.resting).map_or(healthy, |beat| {
                    let ms = now.saturating_sub(beat);
                    if ms >= policy::PAGE_STUCK_MS {
                        stuck(Cause::PageSilent { ms }, ladder)
                    } else if ms >= policy::PAGE_SLOW_SILENT_MS {
                        slow(Cause::PageSilent { ms }).until(beat + policy::PAGE_STUCK_MS)
                    } else {
                        healthy.until(beat + policy::PAGE_SLOW_SILENT_MS)
                    }
                });
                let input = s.input_since.map_or(healthy, |since| {
                    let ms = now.saturating_sub(since);
                    if ms >= policy::PAGE_STUCK_MS {
                        stuck(Cause::PageInput { ms }, ladder)
                    } else if ms >= policy::PAGE_SLOW_INPUT_MS {
                        slow(Cause::PageInput { ms }).until(since + policy::PAGE_STUCK_MS)
                    } else {
                        healthy.until(since + policy::PAGE_SLOW_INPUT_MS)
                    }
                });
                silence.or(input)
            }
            Kind::Renderer => {
                let ladder = Mode::Ladder(policy::RENDERER_LADDER);
                if s.crashed {
                    return stuck(Cause::RendererCrashed, ladder);
                }
                s.unresponsive_since.map_or(healthy, |since| {
                    let ms = now.saturating_sub(since);
                    if ms >= policy::RENDERER_STUCK_MS {
                        stuck(Cause::RendererUnresponsive { ms }, ladder)
                    } else {
                        healthy.until(since + policy::RENDERER_STUCK_MS)
                    }
                })
            }
            Kind::Acpmux => {
                let ladder = Mode::Ladder(policy::ACPMUX_LADDER);
                if s.disconnected {
                    return stuck(Cause::AcpmuxDisconnected, ladder);
                }
                s.last_beat.map_or(healthy, |beat| {
                    let ms = now.saturating_sub(beat);
                    if ms >= policy::ACPMUX_SILENT_MS {
                        stuck(Cause::AcpmuxSilent { ms }, ladder)
                    } else {
                        healthy.until(beat + policy::ACPMUX_SILENT_MS)
                    }
                })
            }
            Kind::PageHost => {
                let ladder = Mode::Ladder(policy::PAGE_HOST_LADDER);
                if s.listener_missing {
                    stuck(Cause::HostListenerMissing, ladder)
                } else if s.host_broken {
                    stuck(Cause::HostLoadFailed, ladder)
                } else {
                    healthy
                }
            }
            Kind::SessionDaemon => {
                prune(&mut s.starts, policy::DAEMON_LOOP_WINDOW_MS, now);
                let starts = s.starts.len();
                let loop_starts =
                    starts.checked_sub(policy::DAEMON_LOOP_STARTS).and_then(|third| {
                        Some((*s.starts.front()?, *s.starts.back()?, *s.starts.get(third)?))
                    });
                let looping = if let Some((first, last, third)) = loop_starts {
                    let span_ms = last - first;
                    // Ends when the third newest start leaves the window.
                    let ends = third + policy::DAEMON_LOOP_WINDOW_MS;
                    stuck(Cause::DaemonLoop { starts, span_ms }, Mode::Hold).until(ends)
                } else {
                    healthy
                };
                let restore = if s.restoring {
                    let ms = now.saturating_sub(s.last_progress);
                    let bytes = s.restore_bytes;
                    if ms >= policy::DAEMON_STALL_MS {
                        stuck(Cause::DaemonStalled { bytes, ms }, Mode::Wait)
                    } else {
                        slow(Cause::DaemonRestoring { bytes, total: s.size })
                            .until(s.last_progress + policy::DAEMON_STALL_MS)
                    }
                } else {
                    healthy
                };
                let size = if s.size > policy::DAEMON_OVERSIZE_BYTES {
                    slow(Cause::DaemonOversize { bytes: s.size })
                } else {
                    healthy
                };
                looping.or(restore).or(size)
            }
            Kind::Roster => s.roster_since.map_or(healthy, |since| {
                let ms = now.saturating_sub(since);
                if ms >= policy::ROSTER_STUCK_MS {
                    stuck(Cause::RosterStuck { ms }, Mode::Wait)
                } else if ms >= policy::ROSTER_SLOW_MS {
                    slow(Cause::RosterSlow { ms }).until(since + policy::ROSTER_STUCK_MS)
                } else {
                    healthy.until(since + policy::ROSTER_SLOW_MS)
                }
            }),
        }
    }
}
use evaluate::{evaluate, hung_at};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
enum Mode {
    #[default]
    Wait,
    Ladder(&'static [RepairAction]),
    Shared,
    Hold,
}

#[derive(Debug, Clone, Copy, Default)]
struct Cond {
    level: State,
    cause: Cause,
    mode: Mode,
    next: Option<u64>,
}

impl Cond {
    fn at(level: State, cause: Cause, mode: Mode) -> Self {
        Self { level, cause, mode, next: None }
    }

    fn or(self, other: Cond) -> Cond {
        let next = match (self.next, other.next) {
            (Some(a), Some(b)) => Some(a.min(b)),
            (a, b) => a.or(b),
        };
        let worse = if other.level > self.level { other } else { self };
        Cond { next, ..worse }
    }

    fn until(mut self, at: u64) -> Self {
        self.next = Some(at);
        self
    }
}

#[derive(Debug, Default)]
struct Signals {
    last_beat: Option<u64>,
    resting: bool,
    rested: bool,
    busy_at: Option<u64>,
    loading_since: Option<u64>,
    sent: u64,
    handled: u64,
    input_since: Option<u64>,
    crashed: bool,
    unresponsive_since: Option<u64>,
    disconnected: bool,
    listener_missing: bool,
    load_failures: VecDeque<u64>,
    host_broken: bool,
    starts: VecDeque<u64>,
    starting: bool,
    restoring: bool,
    restore_bytes: u64,
    last_progress: u64,
    size: u64,
    roster_since: Option<u64>,
}

#[derive(Debug, Default)]
struct Repair {
    attempt: u32,
    action: RepairAction,
    next_at: Option<u64>,
    history: VecDeque<u64>,
    started_at: Option<u64>,
    failed: bool,
    held: bool,
    probe_until: Option<u64>,
    asked: bool,
    reprobed: bool,
    sent: u64,
}

#[derive(Debug)]
struct Part {
    id: String,
    kind: Kind,
    label: String,
    visible: bool,
    signals: Signals,
    repair: Repair,
    mode: Mode,
    state: State,
    since_ms: u64,
    detail: String,
    deadline: Option<u64>,
    generation: u64,
    timed_beat: Option<u64>,
}

#[derive(Debug, Clone, Copy, Default)]
struct Siblings {
    oldest: Option<(u64, usize)>,
    other_beat: Option<u64>,
    restarted_at: Option<u64>,
    restarts: u32,
    restarts_free_at: Option<u64>,
}

type ReceiptParts = (RepairAction, Outcome, String);

#[derive(Debug, Default)]
pub struct Health {
    slots: Vec<Option<Part>>,
    free: Vec<usize>,
    ids: HashMap<String, usize>,
    heap: BinaryHeap<Reverse<(u64, u64, usize)>>,
    armed: usize,
    generation: u64,
    unhealthy: BTreeSet<String>,
    timed: BTreeSet<(u64, usize)>,
    renderer_restarts: VecDeque<u64>,
    receipts: VecDeque<Receipt>,
    pending: VecDeque<PendingView>,
    observer_stalls: u64,
}

fn prune(times: &mut VecDeque<u64>, window: u64, now: u64) {
    while times.front().is_some_and(|&t| t.saturating_add(window) <= now) {
        times.pop_front();
    }
}

fn earliest(a: Option<u64>, b: Option<u64>) -> Option<u64> {
    match (a, b) {
        (Some(x), Some(y)) => Some(x.min(y)),
        (x, y) => x.or(y),
    }
}

impl Health {
    pub fn new() -> Self {
        Self::default()
    }

    fn slot(&self, id: &str) -> Option<usize> {
        self.ids.get(id).copied()
    }

    fn is_live(&self, slot: usize, generation: u64) -> bool {
        self.slots.get(slot).and_then(Option::as_ref).is_some_and(|p| p.generation == generation)
    }

    fn part(&mut self, slot: usize) -> Option<&mut Part> {
        self.slots.get_mut(slot)?.as_mut()
    }

    pub fn register(&mut self, id: &str, kind: Kind, label: &str, now: Option<u64>, visible: bool) {
        if let Some(slot) = self.slot(id) {
            if let Some(part) = self.part(slot) {
                part.label = label.to_string();
            }
            return;
        }
        let part = Part {
            id: id.to_string(),
            kind,
            label: label.to_string(),
            visible,
            signals: Signals { last_beat: now, ..Signals::default() },
            repair: Repair::default(),
            mode: Mode::Wait,
            state: State::Healthy,
            since_ms: now.unwrap_or(0),
            detail: String::new(),
            deadline: None,
            generation: 0,
            timed_beat: None,
        };
        let slot = match self.free.pop() {
            Some(slot) => match self.slots.get_mut(slot) {
                Some(free) => {
                    *free = Some(part);
                    slot
                }
                None => {
                    self.slots.push(Some(part));
                    self.slots.len() - 1
                }
            },
            None => {
                self.slots.push(Some(part));
                self.slots.len() - 1
            }
        };
        self.ids.insert(id.to_string(), slot);
        if let Some(now) = now {
            self.refresh(slot, now, None);
        }
    }

    pub fn unregister(&mut self, id: &str) {
        let Some(slot) = self.ids.remove(id) else { return };
        self.set_deadline(slot, None);
        if let Some(beat) = self.part(slot).and_then(|p| p.timed_beat.take()) {
            self.timed.remove(&(beat, slot));
        }
        if let Some(freed) = self.slots.get_mut(slot) {
            *freed = None;
            self.free.push(slot);
        }
        self.unhealthy.remove(id);
    }

    fn signal(&mut self, id: &str, now: u64, change: impl FnOnce(&mut Part)) {
        let Some(slot) = self.slot(id) else { return };
        let Some(part) = self.part(slot) else { return };
        change(part);
        self.refresh(slot, now, None);
    }

    pub fn beat(&mut self, id: &str, now: u64) {
        self.answered(id, now, false);
    }

    pub fn rest(&mut self, id: &str, now: u64) {
        self.answered(id, now, true);
    }

    fn answered(&mut self, id: &str, now: u64, resting: bool) {
        self.signal(id, now, |part| {
            let s = &mut part.signals;
            s.last_beat = Some(now);
            s.resting = resting;
            s.rested = resting;
            s.crashed = false;
            s.disconnected = false;
        });
    }

    pub fn input(&mut self, id: &str, sent: u64, handled: u64, now: u64) {
        self.signal(id, now, |part| {
            let s = &mut part.signals;
            s.sent = sent;
            s.handled = handled;
            if handled >= sent {
                s.input_since = None;
            } else if s.input_since.is_none() {
                s.input_since = Some(now);
            }
        });
    }

    pub fn visibility(&mut self, id: &str, visible: bool, now: u64) {
        self.signal(id, now, |part| {
            if part.visible == visible {
                return;
            }
            part.visible = visible;
            let r = &mut part.repair;
            (r.attempt, r.next_at, r.failed, r.action) = (0, None, false, RepairAction::None);
            (r.probe_until, r.asked, r.reprobed) = (None, false, false);
            r.started_at = None;
            if visible {
                let s = &mut part.signals;
                s.last_beat = Some(now);
                s.resting = false;
                s.input_since = None;
                s.handled = s.sent;
                s.busy_at = None;
                if s.loading_since.is_some() {
                    s.loading_since = Some(now);
                }
            }
        });
    }

    pub fn event(&mut self, id: &str, event: &str, now: u64, value: Option<u64>) {
        self.signal(id, now, |part| {
            let s = &mut part.signals;
            match event {
                "crashed" => s.crashed = true,
                "busy" => s.busy_at = Some(now),
                "navigationStarted" => {
                    s.loading_since = Some(now);
                    s.crashed = false;
                    if part.repair.attempt == 0 {
                        s.last_beat = Some(now);
                    }
                    (s.resting, s.rested) = (false, false);
                    s.handled = s.sent;
                    s.input_since = None;
                }
                "loaded" => {
                    s.loading_since = None;
                    s.crashed = false;
                    s.last_beat = Some(now);
                    (s.resting, s.rested) = (false, false);
                    s.handled = s.sent;
                    s.input_since = None;
                    s.listener_missing = false;
                    s.host_broken = false;
                    s.load_failures.clear();
                }
                "unresponsive" => {
                    s.unresponsive_since.get_or_insert(now);
                }
                "responsive" => {
                    s.unresponsive_since = None;
                    s.crashed = false;
                }
                "connected" => {
                    s.disconnected = false;
                    s.last_beat = Some(now);
                }
                "disconnected" => s.disconnected = true,
                "loadFailed" => {
                    prune(&mut s.load_failures, policy::PAGE_HOST_FAIL_WINDOW_MS, now);
                    s.load_failures.push_back(now);
                    if s.load_failures.len() >= policy::PAGE_HOST_FAILS {
                        s.host_broken = true;
                    }
                }
                "listenerMissing" => s.listener_missing = true,
                "started" => {
                    s.starts.push_back(now);
                    while s.starts.len() > 4 * policy::DAEMON_LOOP_STARTS {
                        s.starts.pop_front();
                    }
                    (s.restoring, s.restore_bytes) = (false, 0);
                    s.starting = true;
                    part.repair.held = false;
                }
                "ready" => {
                    s.starts.clear();
                    (s.starting, s.restoring) = (false, false);
                }
                "exited" => (s.starting, s.restoring) = (false, false),
                "restoreProgress" => match value {
                    _ if !s.starting => {}
                    Some(bytes) if s.restoring && bytes <= s.restore_bytes => {}
                    Some(bytes) => {
                        s.restoring = true;
                        s.restore_bytes = bytes;
                        s.last_progress = now;
                    }
                    None => {
                        s.restoring = true;
                        s.last_progress = now;
                    }
                },
                "restoreStarted" => {
                    s.roster_since.get_or_insert(now);
                }
                "restoreFinished" => s.roster_since = None,
                _ => {}
            }
        });
    }

    pub fn size(&mut self, id: &str, bytes: u64, now: u64) {
        self.signal(id, now, |part| part.signals.size = bytes);
    }

    pub fn repair_result(
        &mut self,
        id: &str,
        action: RepairAction,
        token: Option<u64>,
        ok: bool,
        now: u64,
    ) {
        let Some(slot) = self.slot(id) else { return };
        let Some(part) = self.part(slot) else { return };
        let stale = token.is_some_and(|token| token != part.repair.sent);
        if action == RepairAction::ProbePage {
            let r = &mut part.repair;
            let waiting = r.probe_until.is_some_and(|until| until > now);
            if stale
                || r.attempt != 0
                || r.action != action
                || !(waiting || (ok && r.probe_until.is_some()))
            {
                return;
            }
            if ok {
                r.probe_until = None;
                let s = &mut part.signals;
                s.last_beat = Some(now);
                (s.crashed, s.disconnected) = (false, false);
                s.handled = s.handled.max(s.sent);
                s.input_since = None;
                s.resting |= s.rested;
            } else {
                r.probe_until = Some(now);
            }
            self.refresh(slot, now, None);
            return;
        }
        if part.repair.attempt == 0 || part.repair.action != action || stale {
            return;
        }
        if !ok && part.repair.next_at.is_some() {
            part.repair.next_at = Some(now);
        }
        let outcome = if ok { Outcome::Ok } else { Outcome::Failed };
        let receipt = (action, outcome, crate::detail::receipt_result(ok));
        self.receipt(id.to_string(), now, receipt);
        self.refresh(slot, now, None);
    }

    pub fn repair_now(&mut self, id: &str, now: u64) -> Vec<Action> {
        let mut actions = Vec::new();
        let Some(slot) = self.slot(id) else { return actions };
        let Some(part) = self.part(slot) else { return actions };
        let repairable = matches!(part.mode, Mode::Ladder(_) | Mode::Shared)
            && matches!(part.state, State::Stuck | State::Repairing | State::Failed);
        if repairable {
            let shared = part.mode == Mode::Shared;
            part.repair = Repair {
                held: part.repair.held,
                sent: part.repair.sent,
                probe_until: Some(now),
                asked: true,
                ..Repair::default()
            };
            if shared {
                self.renderer_restarts.clear();
            }
            self.refresh(slot, now, Some(&mut actions));
        }
        actions
    }

    pub fn tick(&mut self, now: u64) -> Vec<Action> {
        if let Some(late) = self.next_tick_ms().map(|due| now.saturating_sub(due))
            && late >= policy::OBSERVER_LATE_MS
        {
            self.forgive(late, now);
        }
        let mut due = Vec::new();
        while let Some(&Reverse((deadline, generation, slot))) = self.heap.peek() {
            if deadline > now {
                break;
            }
            self.heap.pop();
            if self.is_live(slot, generation) {
                due.push(slot);
            }
        }
        for &slot in &due {
            self.set_deadline(slot, None);
        }
        let mut actions = Vec::new();
        for slot in due {
            self.refresh(slot, now, Some(&mut actions));
        }
        actions
    }

    fn forgive(&mut self, late: u64, now: u64) {
        let shift = |t: &mut Option<u64>| {
            if let Some(at) = t {
                *at = at.saturating_add(late).min(now);
            }
        };
        self.observer_stalls = self.observer_stalls.saturating_add(1);
        self.timed.clear();
        for (slot, part) in self.slots.iter_mut().enumerate() {
            let Some(part) = part.as_mut() else { continue };
            let s = &mut part.signals;
            shift(&mut s.last_beat);
            shift(&mut s.input_since);
            shift(&mut s.loading_since);
            shift(&mut s.unresponsive_since);
            shift(&mut s.roster_since);
            s.last_progress = s.last_progress.saturating_add(late).min(now);
            shift(&mut part.timed_beat);
            if let Some(beat) = part.timed_beat {
                self.timed.insert((beat, slot));
            }
        }
    }

    pub fn observer_stalls(&self) -> u64 {
        self.observer_stalls
    }

    pub fn next_tick_ms(&mut self) -> Option<u64> {
        while let Some(&Reverse((deadline, generation, slot))) = self.heap.peek() {
            if self.is_live(slot, generation) {
                return Some(deadline);
            }
            self.heap.pop();
        }
        None
    }

    pub fn next_tick_id(&mut self) -> Option<&str> {
        self.next_tick_ms()?;
        let &Reverse((_, _, slot)) = self.heap.peek()?;
        self.slots.get(slot)?.as_ref().map(|p| p.id.as_str())
    }

    pub fn pending(&mut self, id: &str, label: &str, now: u64) {
        self.pending.retain(|p| p.id != id);
        self.pending.push_front(PendingView { id: id.into(), label: label.into(), since_ms: now });
    }

    pub fn pending_done(&mut self, id: &str) {
        self.pending.retain(|p| p.id != id);
    }

    pub fn snapshot(&self) -> Snapshot {
        let parts: Vec<PartView> = self
            .unhealthy
            .iter()
            .filter_map(|id| self.slots.get(*self.ids.get(id)?)?.as_ref())
            .map(|p| PartView {
                id: p.id.clone(),
                kind: p.kind,
                label: p.label.clone(),
                state: p.state,
                since_ms: p.since_ms,
                detail: p.detail.clone(),
                action: match (p.state, p.mode) {
                    (State::Repairing | State::Failed, _) => p.repair.action,
                    (State::Stuck, Mode::Hold) => RepairAction::HoldReplace,
                    _ => RepairAction::None,
                },
                attempt: p.repair.attempt,
                max_attempts: if matches!(p.mode, Mode::Ladder(_) | Mode::Shared) {
                    policy::MAX_REPAIRS
                } else {
                    0
                },
                next_at_ms: if p.state == State::Repairing { p.repair.next_at } else { None },
                can_repair: matches!(p.mode, Mode::Ladder(_) | Mode::Shared)
                    && matches!(p.state, State::Stuck | State::Repairing | State::Failed),
            })
            .collect();
        Snapshot {
            worst: parts.iter().map(|p| p.state).max().unwrap_or_default(),
            parts,
            receipts: self.receipts.iter().cloned().collect(),
            pending: self.pending.iter().take(policy::PENDING_SHOWN).cloned().collect(),
            pending_more: self.pending.len().saturating_sub(policy::PENDING_SHOWN),
        }
    }

    fn receipt(&mut self, id: String, at_ms: u64, receipt: ReceiptParts) {
        let (action, outcome, detail) = receipt;
        self.receipts.push_front(Receipt { at_ms, id, action, outcome, detail });
        self.receipts.truncate(policy::RECEIPTS);
    }

    fn refresh(&mut self, slot: usize, now: u64, mut actions: Option<&mut Vec<Action>>) {
        let mut receipts: Vec<ReceiptParts> = Vec::new();
        let siblings = self.time_page(slot, now);
        let restarts = &mut self.renderer_restarts;
        let Some(part) = self.slots.get_mut(slot).and_then(Option::as_mut) else { return };
        let cond = evaluate(part, slot, siblings, now);
        let mut deadline = cond.next;
        let kind = part.kind;
        let (label, cause) = (part.label.clone(), detail::cause(cond.cause));
        let hung_at = hung_at(part, cond.cause);
        let mut busy = false;
        let r = &mut part.repair;
        let mut state = match (cond.level, cond.mode) {
            (State::Stuck, Mode::Ladder(ladder)) => {
                r.started_at.get_or_insert(now);
                if r.failed {
                    prune(&mut r.history, policy::REPAIR_WINDOW_MS, now);
                    if r.history.len() < policy::MAX_REPAIRS as usize {
                        (r.failed, r.attempt, r.next_at) = (false, 0, None);
                    }
                }
                let probes = kind == Kind::Page
                    && matches!(cond.cause, Cause::PageSilent { .. } | Cause::PageInput { .. });
                let probing = r.probe_until.is_some_and(|at| now < at);
                let due = (r.attempt == 0 && !probing) || r.next_at.is_some_and(|at| at <= now);
                if r.failed {
                    State::Failed
                } else if probes && r.attempt == 0 && r.probe_until.is_none() {
                    if let Some(out) = actions.as_deref_mut() {
                        r.probe_until = Some(now.saturating_add(policy::PAGE_PROBE_MS));
                        r.action = RepairAction::ProbePage;
                        r.sent += 1;
                        let (action, token, id) = (r.action, r.sent, part.id.clone());
                        out.push(Action { id, kind, action, attempt: 0, token, label, cause });
                        State::Repairing
                    } else {
                        deadline = Some(now);
                        State::Stuck
                    }
                } else if probes
                    && r.attempt == 0
                    && !r.asked
                    && !probing
                    && let Some(at) = hung_at.filter(|&at| now < at)
                {
                    busy = true;
                    deadline = earliest(deadline, Some(at));
                    State::Slow
                } else if probes && r.attempt == 0 && !r.asked && !probing && !r.reprobed {
                    if let Some(out) = actions.as_deref_mut() {
                        r.reprobed = true;
                        r.probe_until = Some(now.saturating_add(policy::PAGE_PROBE_MS));
                        r.action = RepairAction::ProbePage;
                        r.sent += 1;
                        let (action, token, id) = (r.action, r.sent, part.id.clone());
                        out.push(Action { id, kind, action, attempt: 0, token, label, cause });
                        State::Repairing
                    } else {
                        deadline = Some(now);
                        State::Stuck
                    }
                } else if !due {
                    State::Repairing
                } else if let Some(out) = actions.as_deref_mut() {
                    prune(&mut r.history, policy::REPAIR_WINDOW_MS, now);
                    if r.history.len() >= policy::MAX_REPAIRS as usize {
                        (r.failed, r.next_at) = (true, None);
                        let words = detail::receipt_gave_up(policy::MAX_REPAIRS);
                        receipts.push((r.action, Outcome::GaveUp, words));
                        State::Failed
                    } else {
                        r.attempt += 1;
                        r.history.push_back(now);
                        r.action = policy::step(ladder, r.attempt);
                        r.next_at = Some(now + policy::wait_after(r.action, r.attempt));
                        r.sent += 1;
                        if kind == Kind::Page && r.action == RepairAction::RestartRenderer {
                            restarts.push_back(now);
                        }
                        let (action, attempt, token) = (r.action, r.attempt, r.sent);
                        let id = part.id.clone();
                        out.push(Action { id, kind, action, attempt, token, label, cause });
                        let words =
                            detail::receipt_started(kind, action, attempt, policy::MAX_REPAIRS);
                        receipts.push((action, Outcome::Started, words));
                        State::Repairing
                    }
                } else {
                    deadline = Some(now);
                    if r.attempt == 0 { State::Stuck } else { State::Repairing }
                }
            }
            (State::Stuck, Mode::Hold) => {
                if !r.held {
                    if let Some(out) = actions {
                        r.held = true;
                        r.attempt += 1;
                        r.action = RepairAction::HoldReplace;
                        r.sent += 1;
                        let (id, token, attempt) = (part.id.clone(), r.sent, r.attempt);
                        let action = r.action;
                        out.push(Action { id, kind, action, attempt, token, label, cause });
                        let words = detail::receipt_started(kind, r.action, r.attempt, 0);
                        receipts.push((r.action, Outcome::Started, words));
                    } else {
                        deadline = Some(now);
                    }
                }
                State::Stuck
            }
            (State::Stuck, Mode::Shared) => {
                let restart = RepairAction::RestartRenderer;
                if siblings.restarts >= policy::MAX_REPAIRS {
                    if !r.failed {
                        (r.failed, r.next_at, r.action) = (true, None, restart);
                        let words = detail::receipt_gave_up(policy::MAX_REPAIRS);
                        receipts.push((restart, Outcome::GaveUp, words));
                    }
                    State::Failed
                } else if let Some(out) = actions {
                    let attempt = siblings.restarts + 1;
                    (r.attempt, r.failed, r.action) = (attempt, false, restart);
                    r.next_at = Some(now.saturating_add(policy::shared_wait_after(attempt)));
                    r.sent += 1;
                    restarts.push_back(now);
                    let (id, token) = (part.id.clone(), r.sent);
                    out.push(Action { id, kind, action: restart, attempt, token, label, cause });
                    let words =
                        detail::receipt_started(kind, restart, attempt, policy::MAX_REPAIRS);
                    receipts.push((restart, Outcome::Started, words));
                    State::Repairing
                } else {
                    deadline = Some(now);
                    State::Stuck
                }
            }
            (level, _) => {
                r.started_at = None;
                (r.probe_until, r.asked, r.reprobed) = (None, false, false);
                if r.attempt > 0 || r.failed {
                    if level == State::Healthy {
                        receipts.push((
                            r.action,
                            Outcome::Ok,
                            crate::detail::receipt_recovered(kind),
                        ));
                    }
                    (r.attempt, r.next_at, r.failed) = (0, None, false);
                    r.action = RepairAction::None;
                }
                level
            }
        };
        if state == State::Failed
            && let Some(at) = r.started_at.map(|at| at.saturating_add(policy::FAILURE_MIN_MS))
            && now < at
        {
            state = State::Repairing;
            deadline = earliest(deadline, Some(at));
        }
        if state == State::Repairing {
            deadline = earliest(deadline, r.next_at);
            deadline = earliest(deadline, r.probe_until.filter(|&at| at > now));
        }
        if state == State::Failed {
            let free = r.history.front().map(|&at| at.saturating_add(policy::REPAIR_WINDOW_MS));
            deadline = earliest(deadline, free);
        }
        part.detail = match state {
            State::Healthy => String::new(),
            State::Repairing => {
                detail::repairing(kind, cond.cause, r.action, r.attempt, policy::MAX_REPAIRS)
            }
            State::Failed => detail::failed(kind, cond.cause, policy::MAX_REPAIRS),
            State::Slow if busy => detail::busy(cond.cause, policy::PAGE_HUNG_MS),
            State::Slow | State::Stuck => detail::cause(cond.cause),
        };
        part.mode = cond.mode;
        if part.state != state {
            part.state = state;
            part.since_ms = now;
        }
        let id = part.id.clone();
        if state == State::Healthy {
            self.unhealthy.remove(&id);
        } else if !self.unhealthy.contains(&id) {
            self.unhealthy.insert(id.clone());
        }
        for receipt in receipts {
            self.receipt(id.clone(), now, receipt);
        }
        self.set_deadline(slot, deadline);
    }

    fn time_page(&mut self, slot: usize, now: u64) -> Siblings {
        let Some(part) = self.slots.get_mut(slot).and_then(Option::as_mut) else {
            return Siblings::default();
        };
        let s = &part.signals;
        let timed = part.kind == Kind::Page && part.visible && !s.resting && !s.crashed;
        let beat = s.last_beat.filter(|_| timed);
        if part.timed_beat != beat {
            if let Some(old) = part.timed_beat {
                self.timed.remove(&(old, slot));
            }
            if let Some(new) = beat {
                self.timed.insert((new, slot));
            }
            part.timed_beat = beat;
        }
        if part.kind != Kind::Page {
            return Siblings::default();
        }
        let mut first_two = self.timed.iter().take(2);
        let oldest = first_two.next().copied();
        let other_beat = match oldest {
            Some((_, first)) if first == slot => first_two.next().map(|&(beat, _)| beat),
            other => other.map(|(beat, _)| beat),
        };
        prune(&mut self.renderer_restarts, policy::REPAIR_WINDOW_MS, now);
        let restarts = &self.renderer_restarts;
        Siblings {
            oldest,
            other_beat,
            restarted_at: restarts.back().copied(),
            restarts: u32::try_from(restarts.len()).unwrap_or(u32::MAX),
            restarts_free_at: restarts
                .front()
                .map(|&at| at.saturating_add(policy::REPAIR_WINDOW_MS)),
        }
    }

    fn set_deadline(&mut self, slot: usize, deadline: Option<u64>) {
        self.generation += 1;
        let generation = self.generation;
        let Some(part) = self.part(slot) else { return };
        if part.deadline == deadline {
            return;
        }
        let was_armed = part.deadline.is_some();
        part.deadline = deadline;
        part.generation = generation;
        if was_armed {
            self.armed -= 1;
        }
        if let Some(at) = deadline {
            self.armed += 1;
            self.heap.push(Reverse((at, generation, slot)));
        }
        if self.heap.len() > 64 && self.heap.len() > 4 * self.armed {
            let live = self.slots.iter().enumerate().filter_map(|(slot, part)| {
                let part = part.as_ref()?;
                Some(Reverse((part.deadline?, part.generation, slot)))
            });
            self.heap = live.collect();
        }
    }
}
