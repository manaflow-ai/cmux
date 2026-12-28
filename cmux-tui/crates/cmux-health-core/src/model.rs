//! The health state machine: one entry per registered part, the signals the
//! host fed it, its repair episode, and one shared deadline min-heap.
//!
//! Constant cost as parts grow. Each armed part sits at an indexed position
//! `(deadline, generation, slot)` inside an intrusive 4-ary binary min-heap
//! backed by a flat L1-cache-resident `heap_pos: Vec<u32>` array, so
//! re-arming or disarming updates in place in O(log_4 n) with zero dead
//! entries, zero allocations, and O(1) `next_tick_ms` / `next_tick_id` peeks.
//! A tick pops only expired entries, so it costs O(expired · log n), never
//! O(parts). A hidden part has no deadline at all, and the snapshot walks only
//! the non-healthy set.
//!
//! Every op re-evaluates the one part it names ([`Health::refresh`]): the
//! part's condition (`healthy`, `slow` or `stuck`, and why) comes from its
//! signals at `nowMs`, with the next time that condition could change on its
//! own as its deadline. Repairs run only from `tick` and `repairNow`, the
//! two ops that return actions; any other op that makes a repair due arms
//! the part's deadline at `nowMs`, so the host's timer fires at once.
//!
//! The repair episode of a stuck part: attempt 1 at once, then attempt `n+1`
//! when the wait after attempt `n` (its backoff; at least `PAGE_BOOT_MS` after a
//! repair that loads a page again) passes without the part's signal
//! coming back (a `repairResult` with `ok: false` makes it due at once).
//! Past [`policy::MAX_REPAIRS`] attempts in [`policy::REPAIR_WINDOW_MS`] the
//! part is `failed` once its episode has lasted [`policy::FAILURE_MIN_MS`]: it tries again by
//! itself from step 1 once its oldest attempt leaves the window, and the user's click clears the
//! cap and starts again at step 1 at once. The episode ends only when the signal comes back
//! (a beat, `responsive`, `connected`, `loaded`), never on a result alone.
//!
//! Pages silent together are one stall ([`policy::PAGE_SHARED_STALL_MS`]): the model keeps the
//! timed pages (visible, not resting, not crashed) in an indexed 4-ary min-heap ordered by their
//! last beat, so a page finds the oldest silence among the others in O(1), and a stall of many
//! pages is waited out instead of reloading each one and then killing the renderer they share.
//! The stall's renderer restarts are counted for all pages together, with their backoff and cap.
//!
//! A page whose document the host is loading (`navigationStarted`) is loading, not hung
//! ([`policy::PAGE_LOAD_MS`]): no repair goes to it until its document loads or that wait passes.
//! A page in a repair episode keeps the ladder's own wait after the repair that loads it.

use crate::detail::{self, Cause};
use crate::policy;
use crate::{Action, Kind, Outcome, PendingView, Receipt, RepairAction, Snapshot, State};
use std::collections::{BTreeSet, HashMap, VecDeque};

mod evaluate;
mod heaps;
mod snapshot_json;
use evaluate::{evaluate, hung_at};
use heaps::{ABSENT_POS, FastBuildHasher, pos_from_u32};

/// How a stuck part is repaired.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
enum Mode {
    /// Not repaired (`slow`, or a stuck the model only waits out).
    #[default]
    Wait,
    /// The repair ladder with backoff and the cap.
    Ladder(&'static [RepairAction]),
    /// The page silent longest in a stall of several: [`policy::PAGE_SHARED_STALL_LADDER`], with the
    /// attempts, backoff and cap of all pages' renderer restarts together.
    Shared,
    /// `holdReplace`, once per daemon process.
    Hold,
}

/// A part's condition at one instant, before its repair episode.
#[derive(Debug, Clone, Copy, Default)]
struct Cond {
    /// `Healthy`, `Slow` or `Stuck`.
    level: State,
    cause: Cause,
    mode: Mode,
    /// When the condition can next change without a new signal.
    next: Option<u64>,
}

impl Cond {
    fn at(level: State, cause: Cause, mode: Mode) -> Self {
        Self { level, cause, mode, next: None }
    }

    /// `self` and `other`: the worse condition (the first on a tie), the
    /// earlier of their next changes.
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

/// What the host told the model about one part.
#[derive(Debug, Default)]
struct Signals {
    /// The last beat (or `loaded`, `connected`, a show).
    last_beat: Option<u64>,
    /// A page said it is at rest (its last beat was `rest`): nothing happened in it for a while,
    /// so it sends no beats and its silence is not timed. Input sent to it is (`input_since`),
    /// and any plain beat, show or load wakes it.
    resting: bool,
    /// A page's last beat was `rest`: if it is shown again without sending a new beat, it returns
    /// to rest once it answers its probe.
    rested: bool,
    /// The last `busy` event: the page drew a long frame while visible (its thread is alive).
    busy_at: Option<u64>,
    /// When the host started loading the page's document (`navigationStarted`); cleared by `loaded`.
    loading_since: Option<u64>,
    sent: u64,
    handled: u64,
    /// When `sent` first pulled ahead of `handled`.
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

/// One ongoing repair episode.
#[derive(Debug, Default)]
struct Repair {
    attempt: u32,
    action: RepairAction,
    /// When the next step may run.
    next_at: Option<u64>,
    /// Attempts sent in the sliding cap window.
    history: VecDeque<u64>,
    /// When the current stuck episode began (`FAILURE_MIN_MS` waits this long before `failed`).
    started_at: Option<u64>,
    /// The ladder is exhausted; its visible failure still waits for FAILURE_MIN_MS.
    failed: bool,
    /// `holdReplace` was sent for the current daemon process.
    held: bool,
    /// When an in-flight `probePage` expires (its window). `Some(at)` with `at <= now`: the probe
    /// went unanswered, so the ladder may step. Cleared when the episode ends.
    probe_until: Option<u64>,
    /// The person asked for this episode's repair (`repairNow`): no probe, no busy wait.
    asked: bool,
    /// The last probe before a reload was sent: once the busy hold ends, the page is asked again, and
    /// only that probe going unanswered reloads it. A page at rest beats no more, so a minute with no
    /// beat says nothing about it; its answer does (Leo's NIGHTLY 1cec498, 2026-12-01: two visible
    /// chat reloads by app health in 2.9 h after #69211).
    reprobed: bool,
    /// Actions sent for this part, never reset (matched against `repairResult.token`).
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
    /// The beat this part currently sits under in [`Health::timed`] (visible, not resting, not crashed).
    timed_beat: Option<u64>,
}

/// What a page sees of the other timed pages and of the shared renderer-restart budget.
#[derive(Debug, Clone, Copy, Default)]
struct Siblings {
    /// Oldest timed page: `(last_beat, slot)`.
    oldest: Option<(u64, usize)>,
    /// Oldest `last_beat` of any timed page other than the one being evaluated.
    other_beat: Option<u64>,
    /// The last renderer restart sent for any page.
    restarted_at: Option<u64>,
    /// Renderer restarts sent for pages inside the cap's window.
    restarts: u32,
    /// When the oldest renderer restart leaves the cap's window.
    restarts_free_at: Option<u64>,
}

type ReceiptParts = (RepairAction, Outcome, String);
type DeadlineEntry = (u64, u64, usize);
type TimedEntry = (u64, usize);

/// The health model.
#[derive(Debug, Default)]
pub struct Health {
    slots: Vec<Option<Part>>,
    free: Vec<usize>,
    ids: HashMap<String, usize, FastBuildHasher>,
    /// Indexed 4-ary min-heap of `(deadline, generation, slot)`.
    heap: Vec<DeadlineEntry>,
    /// Flat per-slot position in `heap` (`ABSENT_POS` if unarmed); fits in L1 cache.
    heap_pos: Vec<u32>,
    armed: usize,
    generation: u64,
    unhealthy: BTreeSet<String>,
    /// Timed pages (visible, not resting, not crashed), in an indexed 4-ary min-heap by `(last_beat, slot)`.
    timed: Vec<TimedEntry>,
    /// Flat per-slot position in `timed` (`ABSENT_POS` if untimed); fits in L1 cache.
    timed_pos: Vec<u32>,
    /// The `restartRenderer` times sent for any page inside [`policy::REPAIR_WINDOW_MS`].
    renderer_restarts: VecDeque<u64>,
    receipts: VecDeque<Receipt>,
    pending: VecDeque<PendingView>,
    /// Reusable scratch buffer for due slots collected during `tick`.
    due_scratch: Vec<usize>,
    /// Ticks that arrived at least [`policy::OBSERVER_LATE_MS`] late (the host itself stalled).
    observer_stalls: u64,
    /// Heap pops done by `tick` (read by scale tests).
    #[cfg(test)]
    pub(crate) visited: usize,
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

    #[inline]
    fn slot(&self, id: &str) -> Option<usize> {
        self.ids.get(id).copied()
    }

    /// The live part in `slot`; `None` only for a slot freed by `unregister`.
    #[inline]
    fn part(&mut self, slot: usize) -> Option<&mut Part> {
        self.slots.get_mut(slot)?.as_mut()
    }

    #[inline]
    fn set_heap_pos(&mut self, slot: usize, pos: u32) {
        if let Some(p) = self.heap_pos.get_mut(slot) {
            *p = pos;
        }
    }

    #[inline]
    fn set_timed_pos(&mut self, slot: usize, pos: u32) {
        if let Some(p) = self.timed_pos.get_mut(slot) {
            *p = pos;
        }
    }

    /// Adds a part (or renames one already known). With `now` it is armed
    /// from then; without, from its first signal. `visible: false` registers
    /// it hidden, never timed.
    pub fn register(&mut self, id: &str, kind: Kind, label: &str, now: Option<u64>, visible: bool) {
        if let Some(slot) = self.slot(id) {
            if let Some(part) = self.part(slot)
                && part.label != label
            {
                part.label.clear();
                part.label.push_str(label);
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
            timed_beat: None,
        };
        let slot = match self.free.pop() {
            Some(slot) => match self.slots.get_mut(slot) {
                Some(free) => {
                    *free = Some(part);
                    self.set_heap_pos(slot, ABSENT_POS);
                    self.set_timed_pos(slot, ABSENT_POS);
                    slot
                }
                None => {
                    self.slots.push(Some(part));
                    self.heap_pos.push(ABSENT_POS);
                    self.timed_pos.push(ABSENT_POS);
                    self.slots.len().saturating_sub(1)
                }
            },
            None => {
                self.slots.push(Some(part));
                self.heap_pos.push(ABSENT_POS);
                self.timed_pos.push(ABSENT_POS);
                self.slots.len().saturating_sub(1)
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
        if let Some(pos) = self.timed_pos.get(slot).copied().and_then(pos_from_u32) {
            let _ = self.timed_remove_at(pos);
        }
        let was_unhealthy = self
            .slots
            .get_mut(slot)
            .and_then(Option::take)
            .is_some_and(|p| p.state != State::Healthy);
        self.set_heap_pos(slot, ABSENT_POS);
        self.set_timed_pos(slot, ABSENT_POS);
        self.free.push(slot);
        if was_unhealthy {
            self.unhealthy.remove(id);
        }
    }

    /// Changes `id`'s signals with `change`, then re-evaluates it.
    #[inline]
    fn signal(&mut self, id: &str, now: u64, change: impl FnOnce(&mut Part)) {
        let Some(slot) = self.slot(id) else { return };
        let Some(part) = self.part(slot) else { return };
        change(part);
        self.refresh(slot, now, None);
    }

    pub fn beat(&mut self, id: &str, now: u64) {
        self.answered(id, now, false);
    }

    /// A page's last beat before it rests (`policy::PAGE_REST_AFTER_MS` with nothing happening in
    /// it): it answers like a beat, then its silence is not timed until it beats again, is shown
    /// or loads. Input sent to it in the meantime still is.
    pub fn rest(&mut self, id: &str, now: u64) {
        self.answered(id, now, true);
    }

    #[inline]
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

    /// The host's input counters (monotonic): sent and handled.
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

    /// Hidden: never timed, and its episode is dropped (a hidden page is not
    /// judged). Shown: armed from `now`.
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
                // Fresh start on show: old input or silence from before it was
                // hidden does not count against it.
                s.last_beat = Some(now);
                s.resting = false;
                s.input_since = None;
                s.handled = s.sent;
                s.busy_at = None;
                // A load started while hidden finishes from now on.
                if s.loading_since.is_some() {
                    s.loading_since = Some(now);
                }
            }
        });
    }

    /// One event; an unknown name is ignored (a newer host).
    pub fn event(&mut self, id: &str, event: &str, now: u64, value: Option<u64>) {
        self.signal(id, now, |part| {
            let s = &mut part.signals;
            match event {
                "crashed" => s.crashed = true,
                // The page drew a long frame while visible: busy, its thread alive.
                "busy" => s.busy_at = Some(now),
                // The host started loading the page's document (a reload for a web source change,
                // crash recovery, a repair): it loads, and its old document's input died with it.
                "navigationStarted" => {
                    s.loading_since = Some(now);
                    s.crashed = false;
                    // A repair's own reload keeps its episode: the ladder's wait times it, from the
                    // silence that started it.
                    if part.repair.attempt == 0 {
                        s.last_beat = Some(now);
                    }
                    (s.resting, s.rested) = (false, false);
                    s.handled = s.sent;
                    s.input_since = None;
                }
                "loaded" => {
                    // A page that loaded answers; its old input died with it.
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
                    // Bounded: only the newest few matter to the loop rule.
                    while s.starts.len() > policy::DAEMON_LOOP_STARTS.saturating_mul(4) {
                        s.starts.pop_front();
                    }
                    (s.restoring, s.restore_bytes) = (false, 0);
                    s.starting = true;
                    // A new process: tell the launcher again if it loops.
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

    /// Bytes on disk (the daemon's registry + WAL + output cleanup).
    pub fn size(&mut self, id: &str, bytes: u64, now: u64) {
        self.signal(id, now, |part| part.signals.size = bytes);
    }

    /// The host ran `action` for `id`. A result for an older step is ignored:
    /// with `token` (the action's own) exactly, without by its action alone.
    /// `ok` alone never heals a part; `ok: false` makes the next step due now.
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
        let receipt = (action, outcome, detail::receipt_result(ok));
        self.receipt(id.to_string(), now, receipt);
        self.refresh(slot, now, None);
    }

    /// The user's one click: clears the cap and starts the ladder at step 1.
    /// Only a part the ladder repairs, while stuck, repairing or failed.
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

    /// Runs every expired deadline; the actions for the host.
    ///
    /// Moves every silence clock forward by `late` (never past `now`): the time the observer stalled
    /// is not charged to the parts it watches. Leo's Mac, 2026-11-27 13:30:57 and 13:31:32 (load 187
    /// on 15 cores): two agent chats were reloaded for "Not answering for 65 s" and "Has not handled
    /// your clicks or typing for 10 s" while the app's own main thread, which delivers their beats and
    /// runs this timer, was stalled (the app relaunched 37 s later). Leo, 2026-11-22: "we need to make
    /// sure any solutions that reloading would help with, we never encounter those classes of bugs in
    /// the first place." A page that really hangs stays silent after the stall and is judged from
    /// there, at most [`policy::PAGE_STUCK_MS`] later. The same shape as the daemon's admission lease
    /// (cmux#62394): wall time the runtime gave no task is not the task's fault.
    pub fn tick(&mut self, now: u64) -> Vec<Action> {
        if let Some(due) = self.next_tick_ms() {
            let late = now.saturating_sub(due);
            if late >= policy::OBSERVER_LATE_MS {
                self.forgive(late, now);
            }
        }
        if self.heap.first().is_none_or(|&(deadline, _, _)| deadline > now) {
            return Vec::new();
        }
        let mut due = std::mem::take(&mut self.due_scratch);
        due.clear();
        while let Some(&(deadline, _, slot)) = self.heap.first() {
            if deadline > now {
                break;
            }
            let _ = self.heap_remove_at(0);
            self.armed = self.armed.saturating_sub(1);
            if let Some(part) = self.part(slot) {
                part.deadline = None;
            }
            #[cfg(test)]
            {
                self.visited = self.visited.saturating_add(1);
            }
            due.push(slot);
        }
        let mut actions = Vec::new();
        for &slot in &due {
            self.refresh(slot, now, Some(&mut actions));
        }
        due.clear();
        self.due_scratch = due;
        actions
    }

    /// How many times the host's timer came at least [`policy::OBSERVER_LATE_MS`] late (each one's
    /// stall was not charged to the parts): the detector of this class.
    pub fn observer_stalls(&self) -> u64 {
        self.observer_stalls
    }

    /// Earliest live deadline and its part id in one O(1) lookup.
    #[inline]
    pub(crate) fn next_tick_pair(&self) -> (Option<u64>, Option<&str>) {
        match self.heap.first() {
            Some(&(deadline, _, slot)) => {
                let id = self.slots.get(slot).and_then(Option::as_ref).map(|p| p.id.as_str());
                (Some(deadline), id)
            }
            None => (None, None),
        }
    }

    /// The earliest live deadline: the host's one timer. `None`: no timer.
    #[inline]
    pub fn next_tick_ms(&mut self) -> Option<u64> {
        self.heap.first().map(|&(deadline, _, _)| deadline)
    }

    /// The part [`Self::next_tick_ms`] is for (the host's wakeup ledger names it).
    #[inline]
    pub fn next_tick_id(&mut self) -> Option<&str> {
        let &(_, _, slot) = self.heap.first()?;
        self.slots.get(slot)?.as_ref().map(|p| p.id.as_str())
    }

    /// A user action the host queued (newest first).
    pub fn pending(&mut self, id: &str, label: &str, now: u64) {
        self.pending.retain(|p| p.id != id);
        self.pending.push_front(PendingView { id: id.into(), label: label.into(), since_ms: now });
    }

    pub fn pending_done(&mut self, id: &str) {
        self.pending.retain(|p| p.id != id);
    }

    pub fn snapshot(&self) -> Snapshot {
        let mut worst = State::Healthy;
        let mut parts = Vec::with_capacity(self.unhealthy.len());
        for id in &self.unhealthy {
            let Some(p) =
                self.ids.get(id).and_then(|&slot| self.slots.get(slot)).and_then(Option::as_ref)
            else {
                continue;
            };
            if p.state > worst {
                worst = p.state;
            }
            parts.push(snapshot_json::part_view_owned(p));
        }
        Snapshot {
            worst,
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

    /// Re-evaluates one part at `now`: its state, detail and deadline. With
    /// `actions` (tick, repairNow) a due repair runs; without, it is armed at
    /// `now` for the host's next tick.
    fn refresh(&mut self, slot: usize, now: u64, mut actions: Option<&mut Vec<Action>>) {
        let mut pending_receipt: Option<ReceiptParts> = None;
        let siblings = self.time_page(slot, now);
        let restarts = &mut self.renderer_restarts;
        let Some(part) = self.slots.get_mut(slot).and_then(Option::as_mut) else { return };
        let cond = evaluate(part, slot, siblings, now);
        let mut deadline = cond.next;
        let kind = part.kind;
        let hung_at = hung_at(part, cond.cause);
        let mut busy = false;
        let r = &mut part.repair;
        let mut state = match (cond.level, cond.mode) {
            (State::Stuck, Mode::Ladder(ladder)) => {
                r.started_at.get_or_insert(now);
                if r.failed {
                    // The cap is MAX_REPAIRS in the window, not for good: once the oldest attempt leaves
                    // it, the part tries again by itself from step 1, with no click (David Beyer,
                    // 2026-11-20: "Agent chat needs a repair" asked for what the app can do itself).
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
                        r.sent = r.sent.saturating_add(1);
                        let (action, token) = (r.action, r.sent);
                        out.push(Action {
                            id: part.id.clone(),
                            kind,
                            action,
                            attempt: 0,
                            token,
                            label: part.label.clone(),
                            cause: detail::cause(cond.cause),
                        });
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
                        r.sent = r.sent.saturating_add(1);
                        let (action, token) = (r.action, r.sent);
                        out.push(Action {
                            id: part.id.clone(),
                            kind,
                            action,
                            attempt: 0,
                            token,
                            label: part.label.clone(),
                            cause: detail::cause(cond.cause),
                        });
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
                        pending_receipt = Some((r.action, Outcome::GaveUp, words));
                        State::Failed
                    } else {
                        r.attempt = r.attempt.saturating_add(1);
                        r.history.push_back(now);
                        r.action = policy::step(ladder, r.attempt);
                        r.next_at =
                            Some(now.saturating_add(policy::wait_after(r.action, r.attempt)));
                        r.sent = r.sent.saturating_add(1);
                        if kind == Kind::Page && r.action == RepairAction::RestartRenderer {
                            restarts.push_back(now);
                        }
                        let (action, attempt, token) = (r.action, r.attempt, r.sent);
                        out.push(Action {
                            id: part.id.clone(),
                            kind,
                            action,
                            attempt,
                            token,
                            label: part.label.clone(),
                            cause: detail::cause(cond.cause),
                        });
                        let words =
                            detail::receipt_started(kind, action, attempt, policy::MAX_REPAIRS);
                        pending_receipt = Some((action, Outcome::Started, words));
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
                        r.attempt = r.attempt.saturating_add(1);
                        r.action = RepairAction::HoldReplace;
                        r.sent = r.sent.saturating_add(1);
                        let (token, attempt, action) = (r.sent, r.attempt, r.action);
                        out.push(Action {
                            id: part.id.clone(),
                            kind,
                            action,
                            attempt,
                            token,
                            label: part.label.clone(),
                            cause: detail::cause(cond.cause),
                        });
                        let words = detail::receipt_started(kind, action, attempt, 0);
                        pending_receipt = Some((action, Outcome::Started, words));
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
                        pending_receipt = Some((restart, Outcome::GaveUp, words));
                    }
                    State::Failed
                } else if let Some(out) = actions {
                    let attempt = siblings.restarts.saturating_add(1);
                    (r.attempt, r.failed, r.action) = (attempt, false, restart);
                    r.next_at = Some(now.saturating_add(policy::shared_wait_after(attempt)));
                    r.sent = r.sent.saturating_add(1);
                    restarts.push_back(now);
                    let token = r.sent;
                    out.push(Action {
                        id: part.id.clone(),
                        kind,
                        action: restart,
                        attempt,
                        token,
                        label: part.label.clone(),
                        cause: detail::cause(cond.cause),
                    });
                    let words =
                        detail::receipt_started(kind, restart, attempt, policy::MAX_REPAIRS);
                    pending_receipt = Some((restart, Outcome::Started, words));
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
                        pending_receipt =
                            Some((r.action, Outcome::Ok, detail::receipt_recovered(kind)));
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
        match state {
            State::Healthy => {
                if !part.detail.is_empty() {
                    part.detail.clear();
                }
            }
            State::Repairing => {
                part.detail.clear();
                detail::write_repairing(
                    &mut part.detail,
                    kind,
                    cond.cause,
                    r.action,
                    r.attempt,
                    policy::MAX_REPAIRS,
                );
            }
            State::Failed => {
                part.detail.clear();
                detail::write_failed(&mut part.detail, kind, cond.cause, policy::MAX_REPAIRS);
            }
            State::Slow if busy => {
                part.detail.clear();
                detail::write_busy(&mut part.detail, cond.cause, policy::PAGE_HUNG_MS);
            }
            State::Slow | State::Stuck => {
                part.detail.clear();
                detail::write_cause(&mut part.detail, cond.cause);
            }
        }
        part.mode = cond.mode;
        let was_healthy = part.state == State::Healthy;
        if part.state != state {
            part.state = state;
            part.since_ms = now;
        }
        if !was_healthy && state == State::Healthy {
            self.unhealthy.remove(part.id.as_str());
        } else if was_healthy && state != State::Healthy {
            self.unhealthy.insert(part.id.clone());
        }
        if let Some(receipt) = pending_receipt {
            let id = part.id.clone();
            self.receipt(id, now, receipt);
        }
        self.set_deadline(slot, deadline);
    }

    /// Parts with a live deadline, and heap entries (tests).
    #[cfg(test)]
    pub(crate) fn heap_sizes(&self) -> (usize, usize) {
        (self.armed, self.heap.len())
    }
}
