//! `updater` role, `cmux host update` verbs ([`super`]). Linux, root, image layout.

use std::cell::Cell;
use std::fs;
use std::io::Read as _;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::{Condvar, LazyLock, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use cmux_server_core::role::{HostEvent, Role, RoleContext, RoleError, StopContext};
use serde_json::{Value, json};

use super::carrier::{CARRIER_MAX_HOLD, CarrierHold, CarrierLook};
use super::channel::{self, CHANNEL_MAX_BYTES, CHANNEL_URL, CMUX_TUI, CMUX_TUI_HOOK};
use super::credential_wake::{self, WakeTries};
use super::gate::{Gate, HoldKind, Honor, Refused};
use super::resolve::{
    GuardStep, Resolved, guard_rollback_waits, resolve_with, timeout_rollback_waits,
};
use super::store::{self, STORE_DIR};
use super::unread::{UNREAD_MAX_HOLD, UnreadHold};
use super::{
    DOWNLOAD_DIR, Decision, Pending, Plan, clear_pending, decide, load_pending, load_state,
    off_reason, record_installed, record_rollback, save_pending, save_state,
};
use crate::agent::PauseSeen;
use crate::config::Paths;
use crate::daemon_spec::{WORK_HOME, WORK_USER};
use machine::{Caller, Event, Refusal, Verdict};

mod carrier_reads;
pub mod machine;
pub(crate) use carrier_reads::carrier_input_idle_within;
#[allow(unused_imports)]
pub(in crate::updater) use carrier_reads::*;

/// First check after `cmux host run`.
const BOOT_DELAY: Duration = Duration::from_secs(30);
/// Every 15 s (+[`JITTER`]): a fix reaches an idle machine in ~20 s. At 60 s
/// the half-interval wait dominated publish-to-first-seen (23 builds,
/// 2026-11-13: p50 65 s, 17 s floor). A look: GET of the ~2 KB uncached
/// signed channel file, a signature check; logs only on change.
const INTERVAL: Duration = Duration::from_secs(15);
/// Waiting for a turn to end or a carrier detach: go within ~20 s of idle.
/// The busy look is local (acpmux, admin channel).
pub(crate) const BUSY_RETRY: Duration = Duration::from_secs(15);
/// Max added per wait, drawn fresh ([`next_look`]), so machines started
/// together don't look in step.
const JITTER: Duration = Duration::from_millis(3_750);

/// [`BUSY_RETRY`] while waiting for idle, else [`INTERVAL`], plus jitter.
pub(super) fn next_look(outcome: &Outcome, draw: u64) -> Duration {
    let base = if matches!(outcome, Outcome::Busy(_)) { BUSY_RETRY } else { INTERVAL };
    base + Duration::from_millis(draw % (JITTER.as_millis() as u64 + 1))
}

/// Between looks on an unused machine (empty [`busy_sessions`]). Leo,
/// 2026-11-27: "we defo dont wanna waste the freestyle vms TOO much". The
/// provider pauses a VM after `idleTimeoutSeconds` (300 s) without traffic,
/// so the 15 s GET kept idle VMs up for days (staging, 2026-11-27: 77
/// running VMs with recent traffic, 23 of one team's 24 over a day old).
/// `Resumed`, `Bound` or a channel change sends [`Msg::Check`] (look now);
/// busy machines keep 15 s.
pub(super) const IDLE_INTERVAL: Duration = Duration::from_secs(30 * 60);

/// Network channel reads; only these keep a VM awake.
pub(super) fn read_channel_look(outcome: &Outcome) -> bool {
    matches!(
        outcome,
        Outcome::Current(_)
            | Outcome::Older
            | Outcome::RolledBackBefore
            | Outcome::Staged(_)
            | Outcome::Failed(_)
    )
}

/// Idle after a channel read: [`IDLE_INTERVAL`] + jitter; else [`next_look`].
pub(super) fn next_look_when(outcome: &Outcome, idle: bool, draw: u64) -> Duration {
    if idle && read_channel_look(outcome) {
        IDLE_INTERVAL + Duration::from_millis(draw % (JITTER.as_millis() as u64 + 1))
    } else {
        next_look(outcome, draw)
    }
}

/// A fresh random draw for [`next_look`] (std's per-process random hash keys).
fn jitter_draw() -> u64 {
    use std::hash::{BuildHasher as _, Hasher as _};
    let mut hasher = std::collections::hash_map::RandomState::new().build_hasher();
    hasher.write_u64(wall_ms());
    hasher.finish()
}
pub(super) use super::gate::CONNECT_HOLD;
/// Session hosts replay their journal before listening (minutes).
pub(super) const HEALTH_TIMEOUT: Duration = Duration::from_secs(10 * 60);
/// Guard rolls back an unproven update this long after the flip.
const GUARD_AFTER_SECS: u64 = 20 * 60;
const GUARD_UNIT: &str = "cmux-self-update-guard";
const HOST_UNIT: &str = "cmux-host.service";
const ACPMUX_UNIT: &str = "acpmux.service";
const ACPMUX_UNIT_FILE: &str = "/home/cmux/.config/systemd/user/acpmux.service";
const CURRENT_ACPMUX: &str = "/opt/cmux/current/bin/acpmux";

pub(super) fn log(line: &str) {
    eprintln!("cmux-host: updater: {line}");
}

pub(crate) fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

pub(super) enum Msg {
    Check,
    Stop,
}

/// Role state ([`machine::State`]): stop count (a stale worker touches
/// nothing, [`stopped`]; verbs never stop), [`Committing`], unrecorded
/// holds. Locked per [`machine::step`].
static ROLE: LazyLock<Mutex<machine::State>> = LazyLock::new(Mutex::default);

/// Notified whenever a commit leaves its section.
static COMMIT_LEFT: Condvar = Condvar::new();

/// `event` on [`ROLE`].
fn role_step(event: Event) -> Verdict {
    let mut state = ROLE.lock().unwrap_or_else(|e| e.into_inner());
    let step = machine::step(state.clone(), event);
    *state = step.state;
    step.verdict
}

/// Impossible verdict; caller plays safe.
fn unexpected(event: Event, verdict: Verdict) {
    log(&format!("the role machine answered {event:?} with {verdict:?}"));
}

/// [`machine::Commit::Held`] from a worker's last [`stopped`] look through
/// flip and restarts; a stop waits it out (a rename, a few `--no-block`
/// systemctl calls) before bumping. Left on drop, even on panic.
struct Committing {
    entered: bool,
}

impl Committing {
    /// Enters the section, waiting for the commit in it.
    fn enter() -> Committing {
        let mut state = ROLE.lock().unwrap_or_else(|e| e.into_inner());
        loop {
            let step = machine::step(state.clone(), Event::Enter);
            match step.verdict {
                Verdict::Entered => {
                    *state = step.state;
                    return Committing { entered: true };
                }
                Verdict::Refused(Refusal::CommitHeld) => {
                    state = COMMIT_LEFT.wait(state).unwrap_or_else(|e| e.into_inner());
                }
                other => {
                    unexpected(Event::Enter, other);
                    return Committing { entered: false };
                }
            }
        }
    }
}

impl Drop for Committing {
    fn drop(&mut self) {
        if !self.entered {
            return;
        }
        match role_step(Event::Leave) {
            Verdict::Left => {}
            other => unexpected(Event::Leave, other),
        }
        COMMIT_LEFT.notify_all();
    }
}

pub(super) fn wall_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64)
}

/// Starts/extends the connect hold ([`HoldKind::Resume`]: start, resume,
/// restore; [`HoldKind::Connect`]: bind, carrier). Cloud's bind takes it
/// before sending (`Bound` is late). In the state dir ([`Gate`]) for every
/// flipper. False if a restart is pending (a bind leaves `bind.json`).
/// Takes the gate flock: never call it,
/// [`hold_if_paused`], [`flip_look`] or [`carrier_busy_from`] in
/// [`Gate::run`]/[`flip_in_gate`] (deadlock); use `Inside::hold_connects(now)`.
/// Unrecordable holds stay in [`ROLE`] (local flips wait; no bind).
pub(crate) fn hold_connects(paths: &Paths, kind: HoldKind) -> bool {
    hold_connects_at(paths, wall_ms(), kind)
}

/// [`hold_connects`] at `now` (wall ms).
fn hold_connects_at(paths: &Paths, now: u64, kind: HoldKind) -> bool {
    match super::gate::hold_connects(paths, now, kind) {
        Ok(go) => go,
        Err(e) => {
            log(&format!("the connect hold was not recorded ({e}); this process holds it"));
            unrecorded_hold(now, kind);
            false
        }
    }
}

/// [`super::gate::hold_pause_wake`] at `now`; failures kept locally.
fn hold_pause_wake_at(paths: &Paths, now: u64) -> bool {
    match super::gate::hold_pause_wake(paths, now) {
        Ok(go) => go,
        Err(e) => {
            log(&format!("the pause-wake hold was not recorded ({e}); this process holds it"));
            unrecorded_hold(now, HoldKind::Resume);
            false
        }
    }
}

/// Keeps a hold of `kind` from `now` the gate failed to record.
fn unrecorded_hold(now: u64, kind: HoldKind) {
    let event = Event::HoldNotRecorded { kind, now_ms: now };
    match role_step(event) {
        Verdict::Kept => {}
        other => unexpected(event, other),
    }
}

/// What is left at `now_ms` of the unrecorded holds `honor` honors.
fn unrecorded_left(now_ms: u64, honor: Honor) -> Option<Duration> {
    let event = Event::HeldLeft { honor, now_ms };
    match role_step(event) {
        Verdict::HeldLeft(left) => left,
        other => {
            unexpected(event, other);
            None
        }
    }
}

/// Flip's answer under the connect hold; retried as busy.
fn connect_hold_busy(left: Duration) -> Outcome {
    Outcome::Busy(vec![format!("connect hold, {} s left", left.as_secs())])
}

/// The flip's answer to the hold as it stands now.
#[cfg(test)]
pub(super) fn held_outcome(paths: &Paths) -> Option<Outcome> {
    held_for(paths).map(connect_hold_busy)
}

/// `realtime - boottime` jumped since the last look (not a baseline, so
/// small syncs never add up).
pub(super) fn restore_look(last: &mut Option<i128>, now: i128) -> bool {
    let restored = restored_between(*last, now);
    *last = Some(now);
    restored
}

/// `realtime - boottime` at the worker's last look ([`hold_after_restore`]).
static CLOCK_OFFSET: Mutex<Option<i128>> = Mutex::new(None);

/// `realtime - boottime` moved by a whole stop (a restore).
pub(super) fn restored_between(before: Option<i128>, now: i128) -> bool {
    before.is_some_and(|before| {
        crate::agent::clock_set_wake(before, now) == crate::agent::Wake::ClockSet
    })
}

/// Connect hold for a snapshot restore `Resumed` hasn't reached (it waits on
/// a metadata read; a new machine restores the bake's snapshot with its
/// start hold expired; probe 2026-11-08: a flip 10 s after create cut the
/// app's first link). For a boot clock that stops while stopped; one running
/// through is [`hold_if_paused`]'s.
fn hold_after_restore(paths: &Paths) {
    #[cfg(target_os = "linux")]
    {
        let now = crate::linux::realtime_minus_boottime_ns();
        let mut last = CLOCK_OFFSET.lock().unwrap_or_else(|e| e.into_inner());
        if restore_look(&mut last, now) {
            hold_connects(paths, HoldKind::Resume);
            log("a snapshot restore: no flip during the connect hold");
        }
    }
}

/// Now on the boot clock and the wall clock: `(boot ns, wall ms)`.
pub(super) type Clock<'a> = &'a dyn Fn() -> (i128, u64);

fn clocks() -> (i128, u64) {
    (crate::linux::boottime_ns(), wall_ms())
}

/// Last handled pause count ([`crate::agent::PauseWatch::pause_seq`]); set
/// at role start, whose hold (or own-flip restart's 2-min mark) covers
/// earlier pauses.
static HANDLED: AtomicU64 = AtomicU64::new(0);

/// Starts the connect hold at `now` if `watch` counted a pause past `handled`
/// (taking it) or is still waking: the machine was paused, restored or
/// forked. Reads the pause watch directly, not waiting for `Resumed` (after
/// a wake and a metadata read): claimed spares flipped 1-184 s after create
/// (chat probe, 17 of 45 runs, 2026-11-07 to 11-08). A count, not a time, so
/// no pause between steps is missed.
pub(super) fn hold_if_paused(
    paths: &Paths,
    watch: &crate::agent::PauseWatch,
    handled: &AtomicU64,
    now: (i128, u64),
) -> bool {
    hold_if_paused_past(paths, watch, handled, None, now)
}

/// [`hold_if_paused`] minus `own` ([`own_wake_covers`])
fn hold_if_paused_past(
    paths: &Paths,
    watch: &crate::agent::PauseWatch,
    handled: &AtomicU64,
    own: Option<PauseSeen>,
    now: (i128, u64),
) -> bool {
    if !paused_since(watch, handled, own, now) {
        return false;
    }
    // Own wake (links hold for themselves); still paused for its person, a
    // flip would restart its agent (gate::PAUSE_WAKE_HOLD).
    hold_pause_wake_at(paths, now.1);
    log("the machine was stopped (a pause or restore): no flip during the pause-wake hold");
    true
}

/// [`hold_if_paused`]'s test minus `own` ([`own_wake_covers`]), no hold:
/// safe in the gate flock ([`flip_in_gate`]).
pub(super) fn paused_since(
    watch: &crate::agent::PauseWatch,
    handled: &AtomicU64,
    own: Option<PauseSeen>,
    now: (i128, u64),
) -> bool {
    let seen = watch.seen();
    // Taken first, also for the own wake's count: a later pause counts past it.
    let counted = seen.pauses > handled.fetch_max(seen.pauses, Ordering::SeqCst);
    if own.is_some_and(|own| own_wake_covers(own, seen, now.0)) {
        return false;
    }
    counted || seen.waking(now.0)
}

/// Whether `seen` (at boot time `now_ns`) is still `own`, the wake a
/// `--skip-resume-hold` check started in (the Scaler refresh's resume): the
/// watch has not looked since, or counted exactly one pause, the one after
/// `own`'s last look, and is not waking. A pause after any later look is a
/// new stop (review F1 on ffbe82dc, #39366); one before the first look reads
/// as the same wake.
pub(super) fn own_wake_covers(own: PauseSeen, seen: PauseSeen, now_ns: i128) -> bool {
    seen == own
        || (seen.pauses == own.pauses.saturating_add(1)
            && seen.pause_from_ns == own.last_look_ns
            && !seen.waking(now_ns))
}

/// A pause not `own` ([`hold_if_paused`]) or restore since `last`
/// ([`restore_look`]) starts the connect hold; true if it did.
pub(super) fn flip_look(
    paths: &Paths,
    watch: &crate::agent::PauseWatch,
    handled: &AtomicU64,
    own: Option<PauseSeen>,
    last: &mut Option<i128>,
    offset_now: i128,
    now: (i128, u64),
) -> bool {
    let paused = hold_if_paused_past(paths, watch, handled, own, now);
    let restored = restore_look(last, offset_now);
    if restored {
        hold_connects_at(paths, now.1, HoldKind::Resume);
        log("a snapshot restore: no flip during the connect hold");
    }
    paused || restored
}

/// A check's looks: record, handled count, last offset, watch at start.
pub(super) struct Looks<'a> {
    pub(super) watch: &'a crate::agent::PauseWatch,
    pub(super) handled: &'a AtomicU64,
    pub(super) offset: &'a Mutex<Option<i128>>,
    pub(super) start: PauseSeen,
}

impl Looks<'static> {
    /// The service's worker: the supervisor's own watch, kept across steps.
    fn worker() -> Looks<'static> {
        Looks {
            watch: &crate::agent::PAUSES,
            handled: &HANDLED,
            offset: &CLOCK_OFFSET,
            start: crate::agent::PAUSES.seen(),
        }
    }
}

/// Stops a check looks for before its flip and in its gate.
///
/// Review F1 of #39032 at 51f0d38f: with `--skip-resume-hold` the Scaler's
/// refresh follows its own resume; that wake is no stop ([`own_wake_covers`]).
/// A new pause or restore still stops the flip in the gate whatever `honor` is.
pub(super) struct Stops<'l, 'a> {
    looks: &'l Looks<'a>,
    /// The wake the check's skipped resume hold covers.
    own: Option<PauseSeen>,
    /// A stop a look before the gate found.
    found: Cell<bool>,
}

impl<'l, 'a> Stops<'l, 'a> {
    /// Under [`Honor::AllButResume`], a wake at start is the refresh's own.
    pub(super) fn new(looks: &'l Looks<'a>, honor: Honor, now_ns: i128) -> Self {
        let own =
            (honor == Honor::AllButResume && looks.start.waking(now_ns)).then_some(looks.start);
        Stops { looks, own, found: Cell::new(false) }
    }

    /// The look before the gate ([`flip_look`]).
    pub(super) fn before_gate(&self, paths: &Paths, offset_now: i128, now: (i128, u64)) -> bool {
        let mut last = self.looks.offset.lock().unwrap_or_else(|e| e.into_inner());
        let looks = self.looks;
        let stop =
            flip_look(paths, looks.watch, looks.handled, self.own, &mut last, offset_now, now);
        self.note(stop)
    }

    /// The pause count read again right before the gate ([`hold_if_paused`]).
    pub(super) fn recount(&self, paths: &Paths, now: (i128, u64)) -> bool {
        let looks = self.looks;
        let stop = hold_if_paused_past(paths, looks.watch, looks.handled, self.own, now);
        self.note(stop)
    }

    /// In gate: a stop found earlier, or a pause/restore since; starts no hold
    /// (flock held).
    pub(super) fn in_gate(&self, offset_now: i128, now: (i128, u64)) -> bool {
        let paused = paused_since(self.looks.watch, self.looks.handled, self.own, now);
        let mut last = self.looks.offset.lock().unwrap_or_else(|e| e.into_inner());
        let restored = restore_look(&mut last, offset_now);
        self.found.get() || paused || restored
    }

    fn note(&self, stop: bool) -> bool {
        if stop {
            self.found.set(true);
        }
        stop
    }
}

/// An outside check's looks (`cmux host update check`): [`super::PAUSE_FILE`]
/// reread each look, own count and restore look.
pub(super) struct OtherLook {
    watch: crate::agent::PauseWatch,
    handled: AtomicU64,
    offset: Mutex<Option<i128>>,
    start: PauseSeen,
}

impl OtherLook {
    pub(super) fn start(paths: &Paths, offset_now: i128) -> OtherLook {
        let watch = crate::agent::PauseWatch::load(&paths.at(super::PAUSE_FILE));
        // One look for the count handled and the start ([`Stops::new`]).
        let start = watch.seen();
        let handled = AtomicU64::new(start.pauses);
        OtherLook { watch, handled, offset: Mutex::new(Some(offset_now)), start }
    }

    pub(super) fn looks(&self) -> Looks<'_> {
        Looks {
            watch: &self.watch,
            handled: &self.handled,
            offset: &self.offset,
            start: self.start,
        }
    }
}

/// [`wait`], then the pause look over it ([`hold_if_paused`]).
fn wait_watching(paths: &Paths, rx: &Receiver<Msg>, d: Duration) -> bool {
    let go_on = wait(rx, d);
    if go_on {
        hold_if_paused(paths, &crate::agent::PAUSES, &HANDLED, clocks());
    }
    go_on
}

/// Hold left, with unrecorded ones; an unreadable gate: [`BUSY_RETRY`].
pub(super) fn held_for(paths: &Paths) -> Option<Duration> {
    let now = wall_ms();
    let gate = Gate::new(paths).held_left(now).unwrap_or_else(|e| {
        log(&format!("the restart gate can't be read ({e}); no flip"));
        Some(BUSY_RETRY)
    });
    gate.max(unrecorded_left(now, Honor::All))
}

thread_local! {
    static WORKER_GENERATION: Cell<Option<u64>> = const { Cell::new(None) };
}

thread_local! {
    /// [`within`]'s deadline: kills a running GET.
    static DEADLINE: Cell<Option<Instant>> = const { Cell::new(None) };
}

/// Runs `f` with every GET it makes ([`curl`]) killed at `deadline`.
pub(super) fn within<T>(deadline: Instant, f: impl FnOnce() -> T) -> T {
    let before = DEADLINE.with(|d| d.replace(Some(deadline)));
    let out = f();
    DEADLINE.with(|d| d.set(before));
    out
}

fn past_deadline() -> bool {
    DEADLINE.with(Cell::get).is_some_and(|at| Instant::now() >= at)
}

thread_local! {
    /// [`commands_within`]'s deadline; else each command's own 60 s.
    static COMMANDS_BY: Cell<Option<Instant>> = const { Cell::new(None) };
}

/// The longest any one `systemctl` or `systemd-run` may take.
const COMMAND_LIMIT: Duration = Duration::from_secs(60);

/// Kills `f`'s systemd commands at `deadline`, starts none past it: bounds the
/// bind's flock wait ([`super::first_ready::RESTORE_BOUND`]).
pub(super) fn commands_within<T>(deadline: Instant, f: impl FnOnce() -> T) -> T {
    let before = COMMANDS_BY.with(|d| d.replace(Some(deadline)));
    let out = f();
    COMMANDS_BY.with(|d| d.set(before));
    out
}

/// `timeout` arg: min of [`COMMAND_LIMIT`] and time left (ms rounded up,
/// never `0` = none); `None` past the deadline: don't run.
pub(super) fn command_timeout() -> Option<String> {
    command_timeout_at(COMMANDS_BY.with(Cell::get), Instant::now())
}

pub(super) fn command_timeout_at(by: Option<Instant>, now: Instant) -> Option<String> {
    let left = match by {
        Some(by) if now >= by => return None,
        Some(by) => (by - now).min(COMMAND_LIMIT),
        None => COMMAND_LIMIT,
    };
    let ms = left.as_nanos().div_ceil(1_000_000).max(1);
    Some(format!("{}.{:03}", ms / 1000, ms % 1000))
}

fn stopped() -> bool {
    let by = match WORKER_GENERATION.with(Cell::get) {
        Some(generation) => Caller::Worker { generation },
        None => Caller::Verb,
    };
    let event = Event::Live { by };
    match role_step(event) {
        Verdict::Live => false,
        Verdict::Refused(Refusal::Stale { .. }) => true,
        other => {
            unexpected(event, other);
            true
        }
    }
}

struct Worker {
    tx: Sender<Msg>,
    thread: JoinHandle<()>,
    done: Receiver<()>,
}

/// The role `cmux host run` starts last on a bound Cloud machine.
pub struct UpdaterRole {
    paths: Paths,
    worker: Option<Worker>,
}

impl UpdaterRole {
    pub fn new(paths: Paths) -> Self {
        Self { paths, worker: None }
    }

    fn halt(&mut self, deadline: Instant) -> Result<(), RoleError> {
        let Some(worker) = self.worker.take() else { return Ok(()) };
        let _ = worker.tx.send(Msg::Stop);
        // Once no commit runs: a flip ends, none starts.
        loop {
            match role_step(Event::Stop) {
                Verdict::Stopped { .. } => break,
                Verdict::Refused(Refusal::CommitHeld) if Instant::now() < deadline => {
                    std::thread::sleep(Duration::from_millis(20));
                }
                Verdict::Refused(Refusal::CommitHeld) => {
                    return Err(RoleError("updater was flipping at the deadline".to_owned()));
                }
                other => {
                    unexpected(Event::Stop, other);
                    break;
                }
            }
        }
        match worker.done.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
            Err(RecvTimeoutError::Timeout) => {
                // Worker kills its download; restarts end on their own.
                Err(RoleError("updater did not stop by the deadline".to_owned()))
            }
            _ => {
                let _ = worker.thread.join();
                Ok(())
            }
        }
    }
}

impl Role for UpdaterRole {
    fn name(&self) -> &str {
        "updater"
    }

    fn start(&mut self, ctx: &RoleContext) -> Result<(), RoleError> {
        // A Cloud machine only: bound, the system root, the image's store.
        if ctx.instance_id.is_none() || !self.paths.is_system_root() || self.worker.is_some() {
            return Ok(());
        }
        if !self.paths.at(store::CURRENT_LINK).exists() {
            return Ok(());
        }
        start_hold(&self.paths, wall_ms(), crate::linux::realtime_minus_boottime_ns());
        hold_after_restore(&self.paths);
        HANDLED.store(crate::agent::PAUSES.pause_seq(), Ordering::SeqCst);
        let (tx, rx) = mpsc::channel();
        let (done_tx, done) = mpsc::channel::<()>();
        let paths = self.paths.clone();
        let generation = match role_step(Event::Start) {
            Verdict::Started { generation } => generation,
            other => {
                // A count no stop reaches: the worker is stale from its first look.
                unexpected(Event::Start, other);
                u64::MAX
            }
        };
        LIVE_GENERATION.store(generation, Ordering::SeqCst);
        let thread = std::thread::Builder::new()
            .name("cmux-host-updater".to_owned())
            .spawn(move || {
                let _done = done_tx;
                WORKER_GENERATION.with(|g| g.set(Some(generation)));
                run(&paths, &rx);
            })
            .map_err(|e| RoleError(e.to_string()))?;
        self.worker = Some(Worker { tx, thread, done });
        Ok(())
    }

    fn stop(&mut self, ctx: &StopContext) -> Result<(), RoleError> {
        self.halt(ctx.deadline)
    }

    fn on_event(&mut self, event: &HostEvent) -> Result<(), RoleError> {
        match event {
            HostEvent::Resumed | HostEvent::Bound { .. } | HostEvent::ChannelChanged => {
                // A resume is the machine's own wake; `Bound` is a person's machine.
                match event {
                    HostEvent::Resumed => {
                        hold_connects(&self.paths, HoldKind::Resume);
                    }
                    HostEvent::Bound { .. } => {
                        hold_connects(&self.paths, HoldKind::Connect);
                    }
                    _ => {}
                }
                if let Some(worker) = &self.worker {
                    let _ = worker.tx.send(Msg::Check);
                }
                Ok(())
            }
            HostEvent::Parked { deadline } | HostEvent::Shutdown { deadline } => {
                self.halt(*deadline)
            }
            _ => Ok(()),
        }
    }
}

/// Role start's hold at `now_ms` (offset `offset_ns`): a boot may be a new or
/// claimed machine whose first link comes soon, so it takes the connect hold
/// (resume kind). The own flip's restart ([`super::gate::Gate::take_own_flip`])
/// takes none, so the worker can take a newer build at once; later binds,
/// sessions, pauses still hold. True when it was the own flip's restart.
pub(super) fn start_hold(paths: &Paths, now_ms: u64, offset_ns: i128) -> bool {
    if Gate::new(paths).take_own_flip(now_ms, offset_ns) {
        log("the restart after this machine's own update: no start hold");
        return true;
    }
    hold_connects_at(paths, now_ms, HoldKind::Resume);
    false
}

/// Waits `d` or until a message: false when the role stops.
pub(super) fn wait(rx: &Receiver<Msg>, d: Duration) -> bool {
    match rx.recv_timeout(d) {
        Ok(Msg::Check) | Err(RecvTimeoutError::Timeout) => true,
        Ok(Msg::Stop) | Err(RecvTimeoutError::Disconnected) => false,
    }
}

fn run(paths: &Paths, rx: &Receiver<Msg>) {
    if let Some(pending) = load_pending(paths)
        && !resolve(paths, &pending, rx)
    {
        return;
    }
    if !wait_watching(paths, rx, BOOT_DELAY) {
        return;
    }
    loop {
        // A check waits the hold out, unless never bound ([`adopt_before_bind`]).
        hold_after_restore(paths);
        if let Some(left) = held_for(paths) {
            let wait = adopt_before_bind(paths).map_or(left, |next| next.min(left));
            if !wait_watching(paths, rx, wait) {
                return;
            }
            continue;
        }
        let (outcome, _) = check(paths, Honor::All);
        // Local looks only: idle stops channel reads till wake or bind.
        let idle = read_channel_look(&outcome)
            && matches!(busy_sessions(paths), Ok(busy) if busy.is_empty());
        let next = next_look_when(&outcome, idle, jitter_draw());
        if !wait_watching(paths, rx, next) {
            return;
        }
    }
}

/// Generation [`UpdaterRole::start`] began last; `u64::MAX` if none.
static LIVE_GENERATION: AtomicU64 = AtomicU64::new(u64::MAX);

/// Offset and pause count at [`adopt_before_bind`]'s last decision: a restore
/// moves the first ([`restored_between`]) or the watch counts it.
static STEPPED_AT: Mutex<Option<(i128, u64)>> = Mutex::new(None);

/// Cloud role's first bind runs the step first, unless it ran since the
/// last restore. A snapshot restore gets its bind token and `Resumed` together;
/// when the bind went first its connect hold refused the step ("the restart
/// gate: connect hold, 299 s left") and the machine served the image's build
/// for five minutes (2026-11-26: most guests). Runs as the live
/// generation ([`stopped`]), ends by [`super::first_ready::RESTORE_BOUND`].
pub(crate) fn before_first_bind(paths: &Paths) {
    let generation = LIVE_GENERATION.load(Ordering::SeqCst);
    if generation == u64::MAX {
        return;
    }
    let stepped = *STEPPED_AT.lock().unwrap_or_else(|e| e.into_inner());
    let (offset, boot) = (crate::linux::realtime_minus_boottime_ns(), crate::linux::boottime_ns());
    if stepped_since_restore(stepped, offset, crate::agent::PAUSES.seen(), boot) {
        return;
    }
    let before = WORKER_GENERATION.with(|g| g.replace(Some(generation)));
    let _ = adopt_before_bind(paths);
    WORKER_GENERATION.with(|g| g.set(before));
}

/// The step decided the build with no stop since (`offset`, `seen` at
/// `boot`); a waking watch may not have counted it.
pub(super) fn stepped_since_restore(
    stepped: Option<(i128, u64)>,
    offset: i128,
    seen: PauseSeen,
    boot: i128,
) -> bool {
    !seen.waking(boot)
        && stepped
            .is_some_and(|(at, seq)| seq == seen.pauses && !restored_between(Some(at), offset))
}

/// Never-bound machine under a resume hold: take the channel build now. A new
/// machine is a snapshot restore ([`hold_after_restore`], [`hold_if_paused`]);
/// no link comes before the bind, ordered after the flip
/// ([`super::first_ready::after_restore`]). When to look again; None if bound.
fn adopt_before_bind(paths: &Paths) -> Option<Duration> {
    if !paths.is_system_root() || super::first_ready::not_before_bind(paths).is_some() {
        return None;
    }
    let target = channel::local_target()?;
    // A stopped worker touches nothing more ([`stopped`]).
    if stopped() {
        return None;
    }
    let started = Instant::now();
    let deadline = started + super::first_ready::RESTORE_BOUND;
    // All GETs and commands end by the deadline: bounds the bind's flock wait.
    let first = within(deadline, || {
        commands_within(deadline, || {
            super::first_ready::after_restore(
                paths,
                target,
                deadline,
                &mut super::first_ready::Machine(paths),
                // As [`check`]: commit from the last [`stopped`] look on; a stop flips nothing.
                || {
                    let commit = Committing::enter();
                    if stopped() { Err("the updater stopped".to_owned()) } else { Ok(commit) }
                },
                || {
                    let _ = systemctl(&["restart", "--no-block", HOST_UNIT]);
                },
            )
        })
    });
    use super::first_ready::First;
    if matches!(first, First::Current(_) | First::Flipped(_)) {
        *STEPPED_AT.lock().unwrap_or_else(|e| e.into_inner()) =
            Some((crate::linux::realtime_minus_boottime_ns(), crate::agent::PAUSES.pause_seq()));
    }
    let outcome = match first {
        First::NotFirst(_) => return None,
        First::Current(commit) => Outcome::Current(commit),
        First::Flipped(commit) => {
            log(&format!(
                "before the first bind: updated in {} ms; restarting the service",
                started.elapsed().as_millis()
            ));
            Outcome::Updating(commit)
        }
        First::OnImage(why) => Outcome::Failed(why),
    };
    save_outcome(paths, &outcome, "before the first bind: ", None);
    Some(next_look(&outcome, jitter_draw()))
}

/// What one check did.
#[derive(Debug)]
pub enum Outcome {
    Off(String),
    Current(String),
    Older,
    RolledBackBefore,
    /// The channel's staged rollout does not cover this machine yet.
    Staged(String),
    Busy(Vec<String>),
    /// The flip happened; this process is about to be restarted.
    Updating(String),
    Failed(String),
}

impl Outcome {
    fn line(&self) -> String {
        match self {
            Outcome::Off(why) => format!("off: {why}"),
            Outcome::Current(commit) => format!("current ({commit})"),
            Outcome::Older => "the channel's build is older than the one applied here".to_owned(),
            Outcome::RolledBackBefore => "the channel's build was rolled back here".to_owned(),
            Outcome::Staged(why) => why.clone(),
            Outcome::Busy(names) => format!("waiting for idle: {}", names.join(", ")),
            Outcome::Updating(commit) => format!("updating to {commit}"),
            Outcome::Failed(why) => format!("failed: {why}"),
        }
    }

    /// Verb answer; `skipped_hold`: hold passed, for the Scaler's count.
    pub(super) fn json(&self, skipped_hold: Option<HoldKind>) -> Value {
        let state = match self {
            Outcome::Off(_) => "off",
            Outcome::Current(_) => "current",
            Outcome::Older => "older",
            Outcome::RolledBackBefore => "rolled-back-before",
            Outcome::Staged(_) => "staged",
            Outcome::Busy(_) => "busy",
            Outcome::Updating(_) => "updating",
            Outcome::Failed(_) => "failed",
        };
        let mut v = json!({"state": state, "detail": self.line()});
        if let (Some(kind), Some(map)) = (skipped_hold, v.as_object_mut()) {
            map.insert("skipped_hold".into(), json!(kind.name()));
        }
        v
    }
}

/// Updater flock (`<state>/lock`): one check, commit, rollback or guard at a
/// time across processes. Drop unlocks before close so a forked child's copy
/// keeps no lock (else "another update check runs").
pub(super) struct Lock {
    _lock: cmux_file_lock::FileLock,
}

impl Lock {
    pub(super) fn take(paths: &Paths, wait: bool) -> Option<Lock> {
        use cmux_file_lock::{FileLock, Kind};
        let dir = paths.at(super::STATE_DIR);
        fs::create_dir_all(&dir).ok()?;
        let file = fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .open(dir.join("lock"))
            .ok()?;
        // The same exclusive flock as before: blocking, or one try.
        let lock = if wait {
            FileLock::take(file, Kind::Exclusive).ok()?
        } else {
            FileLock::try_take(file, Kind::Exclusive).ok()?
        };
        Some(Lock { _lock: lock })
    }
}

/// One check under `honor`, and the hold passed; updates restart the service.
pub fn check(paths: &Paths, honor: Honor) -> (Outcome, Option<HoldKind>) {
    let Some(_lock) = Lock::take(paths, false) else {
        return (Outcome::Failed("another update check runs".to_owned()), None);
    };
    // Service's own watch; elsewhere its record, own count and restore.
    let other;
    let looks = if crate::agent::PAUSES.has_looked() {
        Looks::worker()
    } else {
        other = OtherLook::start(paths, crate::linux::realtime_minus_boottime_ns());
        other.looks()
    };
    let stops = Stops::new(&looks, honor, clocks().0);
    let mut skipped = None;
    let mut offered_commit = None;
    let outcome = check_step(paths, looks.watch, looks.handled, &clocks, || {
        check_inner(paths, &stops, honor, &mut skipped, &mut offered_commit)
    });
    if let Some(kind) = skipped {
        log(&format!("went past a {} hold (--skip-resume-hold): {}", kind.name(), outcome.line()));
    }
    save_outcome(paths, &outcome, "", offered_commit.as_deref());
    (outcome, skipped)
}

/// Outcome for `update status` and Cloud (`look.rs`); `prefix`: the step.
pub(super) fn save_outcome(
    paths: &Paths,
    outcome: &Outcome,
    prefix: &str,
    offered_commit: Option<&str>,
) {
    let mut state = load_state(paths);
    let line = format!("{prefix}{}", outcome.line());
    if state.last.as_deref() != Some(line.as_str()) {
        log(&line);
    }
    state.last = Some(line);
    state.last_at = now();
    state.look = Some(super::look::Look::next(
        state.look.take(),
        super::look::seen_of(outcome),
        wall_ms(),
        offered_commit,
    ));
    let _ = save_state(paths, &state);
}

/// Runs `inner`, then the pause look on every exit but a flip: an early
/// return after a pause starts the connect hold.
pub(super) fn check_step(
    paths: &Paths,
    watch: &crate::agent::PauseWatch,
    handled: &AtomicU64,
    clock: Clock<'_>,
    inner: impl FnOnce() -> Outcome,
) -> Outcome {
    let outcome = inner();
    if !matches!(outcome, Outcome::Updating(_)) {
        hold_if_paused(paths, watch, handled, clock());
    }
    outcome
}

/// [`check`]'s work with `stops`; `skipped` gets the hold passed.
fn check_inner(
    paths: &Paths,
    stops: &Stops<'_, '_>,
    honor: Honor,
    skipped: &mut Option<HoldKind>,
    offered_commit: &mut Option<String>,
) -> Outcome {
    if let Some(why) = off_reason(paths) {
        return Outcome::Off(why);
    }
    if load_pending(paths).is_some() {
        return Outcome::Failed("an update is waiting for its health check".to_owned());
    }
    let Some(target) = channel::local_target() else {
        return Outcome::Off(format!("no build for {}", channel::local_platform()));
    };
    let payload = match read_channel(paths) {
        Ok(payload) => payload,
        Err(e) => return Outcome::Failed(e),
    };
    let mut state = load_state(paths);
    let plan = match decide(paths, &state, &payload, target) {
        Ok(Decision::Update(plan)) => plan,
        Ok(Decision::Current) => return Outcome::Current(payload.commit),
        Ok(Decision::Older) => return Outcome::Older,
        Ok(Decision::RolledBack) => return Outcome::RolledBackBefore,
        Ok(Decision::Staged(why)) => {
            *offered_commit = Some(payload.commit);
            return Outcome::Staged(why);
        }
        Err(e) => return Outcome::Failed(e),
    };
    *offered_commit = Some(plan.commit.clone());
    match busy_sessions(paths) {
        Ok(busy) if busy.is_empty() => {}
        Ok(busy) => return Outcome::Busy(busy),
        Err(e) => return Outcome::Busy(vec![e]),
    }
    if let Err(e) = stage(paths, &plan) {
        return Outcome::Failed(e);
    }
    if stopped() {
        return Outcome::Failed("the updater stopped".to_owned());
    }
    if let Err(e) = store::build_profile(paths, plan.from, plan.to, &plan.replacements()) {
        return Outcome::Failed(format!("building profile {}: {e}", plan.to));
    }
    record_installed(&mut state, &plan);
    let _ = save_state(paths, &state);
    let pending = plan.pending(now());
    if let Err(e) = save_pending(paths, &pending) {
        return Outcome::Failed(format!("recording the update: {e}"));
    }
    if let Err(e) = arm_guard(&pending) {
        clear_pending(paths);
        return Outcome::Failed(format!("arming the guard: {e}"));
    }
    // Staged: last look right before flip, so a turn fits only in ms, and
    // acpmux adopts its agent. Carrier look: [`flip_in_gate`].
    let last = match off_reason(paths) {
        Some(why) => Some(Outcome::Off(why)),
        None => match unread_bounded(acpmux_busy_before_flip()) {
            Ok(busy) if busy.is_empty() => None,
            Ok(busy) => Some(Outcome::Busy(busy)),
            Err(e) => Some(Outcome::Busy(vec![e])),
        },
    };
    let commit = Committing::enter();
    // A stop during this check (its download, its busy look) holds its flip.
    stops.before_gate(paths, crate::linux::realtime_minus_boottime_ns(), clocks());
    let last =
        last.or_else(|| stopped().then(|| Outcome::Failed("the updater stopped".to_owned())));
    if let Some(outcome) = last {
        drop(commit);
        disarm_guard();
        clear_pending(paths);
        return outcome;
    }
    // Recount pauses before the gate, which sees the hold a new one starts.
    stops.recount(paths, clocks());
    // Hold and carrier looks, flip and restarts run in `Gate::run`:
    // a bind or session before the restart is seen, after waits.
    // After the carrier look: a stop found above, or a pause/restore since.
    let stopped = || stops.in_gate(crate::linux::realtime_minus_boottime_ns(), clocks());
    let carrier = || carrier_sessions_within(CARRIER_READ_IN_GATE);
    let (flipped, went_past) = flip_in_gate(paths, wall_ms, honor, carrier, stopped, |inside| {
        store::flip(paths, plan.to)?;
        log(&format!(
            "profile {} -> {}: cmux-tui {} ({}); restarting the services",
            plan.from,
            plan.to,
            short_hex(&plan.cmux_tui.sha256),
            short_hex(&plan.commit)
        ));
        inside.flip_restart_queued(wall_ms(), crate::linux::realtime_minus_boottime_ns());
        note_turns_at_restart(paths, &pending);
        restart_after_flip(paths, &store_binary(&plan.old_cmux_tui));
        Ok::<(), std::io::Error>(())
    });
    drop(commit);
    *skipped = went_past;
    if !matches!(flipped, Gated::Flipped) {
        disarm_guard();
        clear_pending(paths);
    }
    match flipped {
        Gated::Flipped => Outcome::Updating(plan.commit),
        Gated::Held(left) => connect_hold_busy(left),
        Gated::Busy(why) => Outcome::Busy(vec![why]),
        Gated::Off(why) => Outcome::Off(why),
        Gated::Failed(e) => Outcome::Failed(format!("flipping to profile {}: {e}", plan.to)),
    }
}

/// `cmux host update adopt`: puts a machine predating self-update (or whose
/// work link the Mac app replaced, turning the updater off) on the channel
/// build via the Cloud exec route when it never registers on the carrier relay
/// (cmuxterm-hq#7086). Its link is down: no holds, no busy/carrier reads.
/// Relinks work cmux-tui ([`super::relink_work_link`]), stages, builds, flips,
/// restarts; the new `cmux host run` proves or rolls back ([`healthy`]), its
/// guard its own. A rollback leaves the work link on the image's build (old
/// file kept at [`super::WORK_CMUX_TUI_KEPT`]).
pub fn adopt(paths: &Paths) -> Outcome {
    let Some(_lock) = Lock::take(paths, false) else {
        return Outcome::Failed("another update check runs".to_owned());
    };
    if paths.at(super::OFF_FILE).exists() {
        return Outcome::Off(format!("{} exists", super::OFF_FILE));
    }
    if load_pending(paths).is_some() {
        return Outcome::Failed("an update is waiting for its health check".to_owned());
    }
    let Some(target) = channel::local_target() else {
        return Outcome::Off(format!("no build for {}", channel::local_platform()));
    };
    let payload = match read_channel(paths) {
        Ok(payload) => payload,
        Err(e) => return Outcome::Failed(e),
    };
    let mut state = load_state(paths);
    let plan = match decide(paths, &state, &payload, target) {
        Ok(Decision::Update(plan)) => plan,
        Ok(Decision::Current) => return Outcome::Current(payload.commit),
        Ok(Decision::Older) => return Outcome::Older,
        Ok(Decision::RolledBack) => return Outcome::RolledBackBefore,
        Ok(Decision::Staged(why)) => return Outcome::Staged(why),
        Err(e) => return Outcome::Failed(e),
    };
    if let Err(e) = stage(paths, &plan) {
        return Outcome::Failed(e);
    }
    if let Err(e) = store::build_profile(paths, plan.from, plan.to, &plan.replacements()) {
        return Outcome::Failed(format!("building profile {}: {e}", plan.to));
    }
    record_installed(&mut state, &plan);
    let _ = save_state(paths, &state);
    flip_and_restart(paths, *plan, "adopt")
}

/// `cmux host update install --file PATH --commit C --committed-at T`: stores
/// `file` (a client's pinned cmux-tui, e.g. `cmux link machine update
/// --to-bundled`) and flips to it as [`adopt`] does. Run as root from the new
/// build. Only cmux-tui changes ([`super::decide_pinned`]); a build not newer
/// than the last applied, or rolled back here, is skipped so nothing moves a
/// machine back. Honors no hold: the caller waits.
pub fn install_pinned(paths: &Paths, file: &Path, commit: &str, committed_at: u64) -> Outcome {
    let Some(_lock) = Lock::take(paths, false) else {
        return Outcome::Failed("another update check runs".to_owned());
    };
    if paths.at(super::OFF_FILE).exists() {
        return Outcome::Off(format!("{} exists", super::OFF_FILE));
    }
    if load_pending(paths).is_some() {
        return Outcome::Failed("an update is waiting for its health check".to_owned());
    }
    let sha256 = match store::sha256_file(file) {
        Ok(sha) => sha,
        Err(e) => return Outcome::Failed(format!("{}: {e}", file.display())),
    };
    let size = fs::metadata(file).map(|m| m.len()).unwrap_or(0);
    let pinned = super::Pinned { sha256, size, commit: commit.to_owned(), committed_at };
    let mut state = load_state(paths);
    let plan = match super::decide_pinned(paths, &state, &pinned) {
        Ok(Decision::Update(plan)) => plan,
        Ok(Decision::Current) => return Outcome::Current(pinned.commit),
        Ok(Decision::Older) => return Outcome::Older,
        Ok(Decision::RolledBack) => return Outcome::RolledBackBefore,
        Ok(Decision::Staged(why)) => return Outcome::Staged(why),
        Err(e) => return Outcome::Failed(e),
    };
    if !store::has_entry(paths, &pinned.sha256, CMUX_TUI)
        && let Err(e) = store::add_entry(paths, &pinned.sha256, CMUX_TUI, file)
    {
        return Outcome::Failed(format!("adding {} to the store: {e}", file.display()));
    }
    if let Err(e) = store::build_profile(paths, plan.from, plan.to, &plan.replacements()) {
        return Outcome::Failed(format!("building profile {}: {e}", plan.to));
    }
    // Hook entry stays the profile's.
    if !state.installed.contains(&pinned.sha256) {
        state.installed.push(pinned.sha256);
    }
    let _ = save_state(paths, &state);
    flip_and_restart(paths, *plan, "install")
}

/// [`adopt`]/[`install_pinned`] tail: pending, guard, relink, flip, restart;
/// `what` names the verb.
fn flip_and_restart(paths: &Paths, plan: Plan, what: &str) -> Outcome {
    // No hold, but memory-only credential chats get woken first so the restart
    // keeps them (cmux#57418: "Not logged in").
    wake_credentials_before_restart(what);
    let pending = plan.pending(now());
    if let Err(e) = save_pending(paths, &pending) {
        return Outcome::Failed(format!("recording the update: {e}"));
    }
    // The new profile's own `cmux` (the binary has `host` only under that name).
    let guard = store::profile_dir(paths, plan.to).join("bin/cmux");
    if let Err(e) = arm_guard_with(&pending, &guard) {
        clear_pending(paths);
        return Outcome::Failed(format!("arming the guard: {e}"));
    }
    let commit = Committing::enter();
    // Last: earlier failures keep the link.
    let relinked = match super::relink_work_link(paths) {
        Ok(relinked) => relinked,
        Err(e) => {
            drop(commit);
            disarm_guard();
            clear_pending(paths);
            return Outcome::Failed(format!("relinking {}: {e}", super::WORK_CMUX_TUI_LINK));
        }
    };
    if let Err(e) = store::flip(paths, plan.to) {
        super::restore_work_link(paths, relinked);
        drop(commit);
        disarm_guard();
        clear_pending(paths);
        return Outcome::Failed(format!("flipping to profile {}: {e}", plan.to));
    }
    if relinked != super::Relinked::Unchanged {
        log(&format!("{} links {} again", super::WORK_CMUX_TUI_LINK, super::CURRENT_CMUX_TUI));
    }
    log(&format!(
        "{what}: profile {} -> {}: cmux-tui {} ({}); restarting the services",
        plan.from,
        plan.to,
        short_hex(&plan.cmux_tui.sha256),
        short_hex(&plan.commit)
    ));
    note_turns_at_restart(paths, &pending);
    restart_after_flip(paths, &store_binary(&plan.old_cmux_tui));
    drop(commit);
    Outcome::Updating(plan.commit)
}

/// What the flip's step inside the gate did.
#[derive(Debug)]
pub(super) enum Gated<E> {
    Flipped,
    /// A hold the check honors is on (also one a new carrier session just took).
    Held(Duration),
    /// Attached carrier sessions hold the update.
    Busy(String),
    /// [`super::OFF_FILE`] appeared.
    Off(String),
    Failed(E),
}

/// The flip's last step, in the gate ([`Gate::run`], flock held): `honor`'s
/// holds, [`super::OFF_FILE`], a live `carrier` look, then `flip` (calls
/// `restart_queued` between flip and restarts). A new session's hold shares
/// the flock. The carrier look can take up to
/// [`CARRIER_READ_IN_GATE`] (past: busy), so `stopped` rechecks pauses after;
/// one starts a resume hold and stops the flip whatever `honor`. Holds start at
/// `clock()` when taken. Returns the hold passed (`--skip-resume-hold`).
pub(super) fn flip_in_gate<E>(
    paths: &Paths,
    clock: impl Fn() -> u64,
    honor: Honor,
    carrier: impl FnOnce() -> Result<Vec<String>, Unread>,
    stopped: impl FnOnce() -> bool,
    flip: impl FnOnce(&super::gate::Inside) -> Result<(), E>,
) -> (Gated<E>, Option<HoldKind>) {
    // A hold this process could not record holds its own flips.
    if let Some(left) = unrecorded_left(clock(), honor) {
        return (Gated::Held(left), None);
    }
    let ran = Gate::new(paths).run(clock(), honor, |inside| {
        if paths.at(super::OFF_FILE).exists() {
            return (Gated::Off(format!("{} exists", super::OFF_FILE)), inside.skipped());
        }
        let new_session = Cell::new(false);
        let busy = match carrier() {
            // Timeout: busy, not a look, so slow never reads as no sessions.
            Err(Unread::TimedOut(limit)) => Some(format!(
                "carrier sessions unknown (no answer within {} s inside the gate)",
                limit.as_secs()
            )),
            read => carrier_look(read.map_err(Unread::why), || {
                let now = clock();
                if let Err(e) = inside.hold_connects(now) {
                    log(&format!("the connect hold was not recorded ({e}); this process holds it"));
                    unrecorded_hold(now, HoldKind::Connect);
                }
                new_session.set(true);
            }),
        };
        let gated = match busy {
            Some(why) => Gated::Busy(why),
            None if new_session.get() => Gated::Held(CONNECT_HOLD),
            None if stopped() => {
                let now = clock();
                if let Err(e) = inside.hold(HoldKind::Resume, now) {
                    log(&format!("the resume hold was not recorded ({e}); this process holds it"));
                    unrecorded_hold(now, HoldKind::Resume);
                }
                log("the machine was stopped during the carrier look: no flip during the connect hold");
                Gated::Held(CONNECT_HOLD)
            }
            None => match flip(inside) {
                Ok(()) => Gated::Flipped,
                Err(e) => Gated::Failed(e),
            },
        };
        (gated, inside.skipped())
    });
    ran.unwrap_or_else(|refused| match refused {
        Refused::Held(left) => (Gated::Held(left), None),
        refused => (Gated::Busy(refused.to_string()), None),
    })
}

/// A hash's first 12 chars; shorter or non-ASCII stays whole.
pub(super) fn short_hex(hash: &str) -> &str {
    hash.get(..12).unwrap_or(hash)
}

pub(super) fn store_binary(sha: &str) -> PathBuf {
    Path::new(STORE_DIR).join(sha).join(CMUX_TUI)
}

/// Fetches missing, signed sha256+size.
fn stage(paths: &Paths, plan: &Plan) -> Result<(), String> {
    stage_with(paths, plan, |bin, file| fetch(&bin.url, bin.size, Some(file)).map(drop))
}

/// [`stage`] with `download` (`bin` into the file) for the GET.
pub(super) fn stage_with(
    paths: &Paths,
    plan: &Plan,
    mut download: impl FnMut(&channel::Binary, &Path) -> Result<(), String>,
) -> Result<(), String> {
    let need: Vec<_> = [(&plan.cmux_tui, CMUX_TUI), (&plan.cmux_tui_hook, CMUX_TUI_HOOK)]
        .into_iter()
        .filter(|(bin, name)| !store::has_entry(paths, &bin.sha256, name))
        .collect();
    let total: u64 = need.iter().map(|(bin, _)| bin.size).sum();
    if let Some(free) = free_bytes(&paths.at(store::STORE_ROOT))
        && free < total.saturating_mul(2) + (256 << 20)
    {
        return Err(format!("{free} bytes free; the update needs {total} and room to spare"));
    }
    let dir = paths.at(DOWNLOAD_DIR);
    fs::create_dir_all(&dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    for (bin, name) in need {
        let file = dir.join(format!("{}-{name}", bin.sha256));
        let _ = fs::remove_file(&file);
        download(bin, &file).map_err(|e| format!("downloading {}: {e}", bin.url))?;
        let size = fs::metadata(&file).map(|m| m.len()).unwrap_or(0);
        if size != bin.size {
            let _ = fs::remove_file(&file);
            return Err(format!("{} is {size} bytes, not the channel's {}", bin.url, bin.size));
        }
        if let Err(e) = store::add_entry(paths, &bin.sha256, name, &file) {
            let _ = fs::remove_file(&file);
            return Err(format!("{}: {e}", bin.url));
        }
    }
    Ok(())
}

fn free_bytes(path: &Path) -> Option<u64> {
    use std::os::unix::ffi::OsStrExt as _;
    let c = std::ffi::CString::new(path.as_os_str().as_bytes()).ok()?;
    // SAFETY: a valid C string and an out parameter of the right type.
    let mut st: libc::statvfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::statvfs(c.as_ptr(), &mut st) } != 0 {
        return None;
    }
    Some(st.f_bavail as u64 * st.f_frsize as u64)
}

/// Last verified channel ([`channel::Cache`]).
static CHANNEL_CACHE: Mutex<channel::Cache> = Mutex::new(channel::Cache::new());

/// Conditional GET, verified now against the machine's persistent PQ ratchet.
pub(super) fn read_channel(paths: &Paths) -> Result<channel::Payload, String> {
    let ratchet = paths.at(super::STATE_DIR).join("pq-ratchet.json");
    read_channel_from_with_ratchet(
        &CHANNEL_CACHE,
        CHANNEL_URL,
        "=https",
        &channel::trusted_keys(),
        now(),
        Some(&ratchet),
    )
}

/// Room for the status line and headers `--include` puts before the body.
const HEAD_MAX_BYTES: u64 = 32 << 10;

/// Conditional GET over `proto`; [`channel::Cache::take`] verifies a file or
/// 304. Cache unlocked during GET.
#[cfg(test)]
pub(super) fn read_channel_from(
    cache: &Mutex<channel::Cache>,
    url: &str,
    proto: &str,
    keys: &[(String, [u8; 32])],
    now: u64,
) -> Result<channel::Payload, String> {
    read_channel_from_with_ratchet(cache, url, proto, keys, now, None)
}

fn read_channel_from_with_ratchet(
    cache: &Mutex<channel::Cache>,
    url: &str,
    proto: &str,
    keys: &[(String, [u8; 32])],
    now: u64,
    ratchet_path: Option<&Path>,
) -> Result<channel::Payload, String> {
    let (etag, last_modified) = cache.lock().unwrap_or_else(|e| e.into_inner()).validators();
    let mut headers = Vec::new();
    if let Some(etag) = etag {
        headers.push(format!("If-None-Match: {etag}"));
    }
    if let Some(last_modified) = last_modified {
        headers.push(format!("If-Modified-Since: {last_modified}"));
    }
    let max = CHANNEL_MAX_BYTES as u64;
    let raw = curl(url, proto, max, max.saturating_add(HEAD_MAX_BYTES), &headers, true, None)
        .map_err(|e| format!("reading {url}: {e}"))?;
    let answer = channel::parse_response(&raw).map_err(|e| format!("reading {url}: {e}"))?;
    cache
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .take_at(answer, keys, now, ratchet_path)
        .map_err(|e| format!("refusing {url}: {e}"))
}

/// HTTPS curl GET, no redirects, `max` bytes max.
pub(super) fn fetch(url: &str, max: u64, out: Option<&Path>) -> Result<Vec<u8>, String> {
    curl(url, "=https", max, max, &[], false, out)
}

/// curl GET over `proto` with `headers`; `include` prepends status and headers.
fn curl(
    url: &str,
    proto: &str,
    max_body: u64,
    max: u64,
    headers: &[String],
    include: bool,
    out: Option<&Path>,
) -> Result<Vec<u8>, String> {
    let mut cmd = Command::new("curl");
    cmd.args(["--fail", "--silent", "--show-error", "--proto", proto, "--tlsv1.2"])
        .args(["--connect-timeout", "20", "--max-time", "900", "--retry", "2"])
        .arg("--max-filesize")
        .arg(max_body.to_string());
    for header in headers {
        cmd.arg("--header").arg(header);
    }
    if include {
        cmd.arg("--include");
    }
    if let Some(out) = out {
        cmd.arg("--output").arg(out);
    }
    let mut child = cmd
        .arg(url)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("curl: {e}"))?;
    // Drain pipes on threads so curl never blocks.
    let drain = |pipe: Option<Box<dyn std::io::Read + Send>>, limit: u64| {
        std::thread::spawn(move || {
            let mut buf = Vec::new();
            if let Some(pipe) = pipe {
                let _ = pipe.take(limit + 1).read_to_end(&mut buf);
            }
            buf
        })
    };
    let stdout = drain(child.stdout.take().map(|p| Box::new(p) as _), max);
    let stderr = drain(child.stderr.take().map(|p| Box::new(p) as _), 64 << 10);
    let status = loop {
        if stopped() {
            // Our own child: kill and reap it.
            let _ = child.kill();
            let _ = child.wait();
            return Err("the updater stopped".to_owned());
        }
        if past_deadline() {
            let _ = child.kill();
            let _ = child.wait();
            return Err("past the step's deadline".to_owned());
        }
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) => std::thread::sleep(Duration::from_millis(200)),
            Err(e) => return Err(format!("curl: {e}")),
        }
    };
    let body = stdout.join().unwrap_or_default();
    if !status.success() {
        let err = stderr.join().unwrap_or_default();
        return Err(String::from_utf8_lossy(&err).trim().to_owned());
    }
    if body.len() as u64 > max {
        return Err("the body is over its limit".to_owned());
    }
    Ok(body)
}

/// Work-user acpmux, 20 s: (ok, stdout).
fn acpmux(args: &[&str]) -> Option<(bool, String)> {
    let user = crate::linux::spawn::lookup_user(WORK_USER)?;
    let output = Command::new("timeout")
        .args(["20", "runuser", "-u", WORK_USER, "--", "env"])
        .arg(format!("HOME={WORK_HOME}"))
        .arg(format!("XDG_RUNTIME_DIR=/run/user/{}", user.uid))
        .arg(CURRENT_ACPMUX)
        .args(args)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    Some((output.status.success(), String::from_utf8_lossy(&output.stdout).into_owned()))
}

/// `cmd`'s stdout on exit 0; past `limit` + [`READ_KILL_AFTER`] its process
/// group is killed: [`Unread::TimedOut`].
pub(super) fn output_within(mut cmd: Command, limit: Duration) -> Result<Vec<u8>, Unread> {
    use std::os::unix::process::CommandExt as _;
    let mut child = cmd
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .process_group(0)
        .spawn()
        .map_err(|e| Unread::Failed(format!("cmux-tui: {e}")))?;
    let pid = child.id();
    let mut out = child.stdout.take();
    let (tx, rx) = mpsc::channel();
    // Detached: stuck reader holds only a pipe.
    std::thread::spawn(move || {
        let mut bytes = Vec::new();
        if let Some(out) = out.as_mut() {
            let _ = out.read_to_end(&mut bytes);
        }
        let _ = tx.send(bytes);
    });
    let bytes = match rx.recv_timeout(limit.saturating_add(READ_KILL_AFTER)) {
        Ok(bytes) => bytes,
        Err(_) => {
            let _ = Command::new("kill")
                .args(["-KILL", "--", &format!("-{pid}")])
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status();
            let _ = child.wait();
            return Err(Unread::TimedOut(limit));
        }
    };
    let status = child.wait().map_err(|e| Unread::Failed(format!("cmux-tui: {e}")))?;
    if !status.success() {
        return Err(Unread::of(status, limit));
    }
    Ok(bytes)
}

/// Busy acpmux sessions (turn or permission). Fails closed; empty only when
/// no daemon runs and its unit is down or absent.
fn acpmux_busy_sessions() -> Result<Vec<String>, String> {
    Ok(acpmux_look()?.0)
}

/// Plus `acpmux --json ls` (None: no daemon).
fn acpmux_look() -> Result<(Vec<String>, Option<String>), String> {
    let (_, status) = acpmux(&["--json", "daemon", "status"]).ok_or("acpmux did not run")?;
    match super::daemon_running(&status) {
        None => return Err("acpmux daemon status is unreadable".to_owned()),
        Some(false) => {
            return match user_unit_state(ACPMUX_UNIT).as_deref() {
                Some("inactive" | "failed") => Ok((Vec::new(), None)),
                _ if !Path::new(ACPMUX_UNIT_FILE).exists() => Ok((Vec::new(), None)),
                state => Err(format!("no acpmux daemon answered, its unit is {state:?}")),
            };
        }
        Some(true) => {}
    }
    let (ok, ls) = acpmux(&["--json", "ls"]).ok_or("acpmux ls did not run")?;
    if !ok {
        return Err("acpmux ls failed".to_owned());
    }
    let mut busy =
        super::busy_sessions_in(&ls).ok_or_else(|| "acpmux ls is unreadable".to_owned())?;
    // A request in flight (an agent's start, a command's read) holds the restart as a turn does.
    busy.extend(super::requests_in_flight_in(&status));
    Ok((busy, Some(ls)))
}

/// What the wakes keep between looks ([`super::credential_wake`]).
static CREDENTIAL_WAKES: Mutex<WakeTries> = Mutex::new(WakeTries::new());

/// Wake budget per look; guard armed by then ([`GUARD_AFTER_SECS`]). Unreached
/// sessions hold, woken next time.
const WAKES_WITHIN: Duration = Duration::from_secs(90);

/// Pre-flip look: busy sessions, else wake memory-only-credential chats
/// ([`WakeTries::before_flip`]); a failed wake holds. No wake after a stop.
fn acpmux_busy_before_flip() -> Result<Vec<String>, String> {
    let began = Instant::now();
    CREDENTIAL_WAKES.lock().unwrap_or_else(|e| e.into_inner()).before_flip(
        acpmux_look,
        |id| wake_session(id, began),
        log,
    )
}

/// One wake round for [`flip_and_restart`] within [`WAKES_WITHIN`], so the new
/// acpmux adopts each agent; failures are logged, the flip goes on.
fn wake_credentials_before_restart(what: &str) {
    let ls = match acpmux_look() {
        Ok((_, Some(ls))) => ls,
        Ok((_, None)) => return,
        Err(e) => return log(&format!("{what}: no credential wakes ({e})")),
    };
    let began = Instant::now();
    let looked = CREDENTIAL_WAKES.lock().unwrap_or_else(|e| e.into_inner()).look(
        &ls,
        |id| wake_session(id, began),
        log,
    );
    if !looked.holding.is_empty() {
        log(&format!("{what} goes on; not woken: {}", looked.holding.join(", ")));
    }
}

fn wake_session(id: &str, began: Instant) -> credential_wake::Woke {
    if stopped() || began.elapsed() >= WAKES_WITHIN {
        return credential_wake::Woke::NotReached;
    }
    match acpmux(&["--json", "session", "wake", id]) {
        Some((ok, reply)) => credential_wake::woke(ok, &reply),
        None => credential_wake::Woke::Failed,
    }
}

/// `systemctl --user is-active UNIT` in the work user's manager: its word.
fn user_unit_state(unit: &str) -> Option<String> {
    let user = crate::linux::spawn::lookup_user(WORK_USER)?;
    let output = Command::new("timeout")
        .args(["20", "runuser", "-u", WORK_USER, "--", "env"])
        .arg(format!("XDG_RUNTIME_DIR=/run/user/{}", user.uid))
        .args(["systemctl", "--user", "is-active", unit])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    let word = String::from_utf8_lossy(&output.stdout).trim().to_owned();
    (!word.is_empty()).then_some(word)
}

/// The session host answers `identify` and it and acpmux run the new store
/// entry (the executable, not the commit, tells builds apart).
fn healthy(paths: &Paths, pending: &Pending) -> bool {
    let new = store_binary(&pending.cmux_tui);
    let runs_new = |pid: &str| exe_of(pid).as_deref() == Some(new.as_path());
    let serving = crate::cloud::role::daemon_socket(paths).is_some_and(|socket| {
        crate::cloud::role::query_identify(&socket, Duration::from_secs(2)).is_ok()
    });
    let session_host = serving
        && fs::read_to_string(paths.at(crate::config::DAEMON_PID_FILE))
            .is_ok_and(|pid| runs_new(&pid));
    if !session_host {
        return false;
    }
    if !paths.at(ACPMUX_UNIT_FILE).exists() {
        return true;
    }
    acpmux(&["--json", "daemon", "status"])
        .and_then(|(_, status)| serde_json::from_str::<Value>(status.trim()).ok())
        .and_then(|v| v.get("pid").and_then(Value::as_u64))
        .is_some_and(|pid| runs_new(&pid.to_string()))
}

/// Executable of one known `pid` (decimal, trimmed), no scan: [`healthy`]
/// and `linux::procs::runs_other_build` tell builds apart by it.
pub(crate) fn exe_of(pid: &str) -> Option<PathBuf> {
    let pid = pid.trim();
    if pid.is_empty() || !pid.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    fs::read_link(format!("/proc/{pid}/exe")).ok()
}

/// Proves or rolls back; false if role stopped (guard covers it).
fn resolve(paths: &Paths, pending: &Pending, rx: &Receiver<Msg>) -> bool {
    if store::current_generation(paths).ok() != Some(pending.to) {
        log("the pending update's profile is not current (rolled back?); clearing it");
        clear_pending(paths);
        return true;
    }
    let start = Instant::now();
    let resolved = resolve_with(
        || healthy(paths, pending),
        || paths.at(crate::config::HOST_DEFERRED_FILE).exists(),
        || start.elapsed(),
        |d| wait(rx, d),
        |step| match step {
            GuardStep::Disarm => disarm_guard(),
            GuardStep::Rearm => {
                if let Err(e) = arm_guard(pending) {
                    log(&format!("re-arming the guard after the host's replacement: {e}"));
                }
            }
        },
    );
    match resolved {
        Resolved::Healthy => {
            commit(paths, pending);
            true
        }
        Resolved::Stopped => false,
        Resolved::TimedOut => {
            let mut carrier = RollbackCarrier::default();
            timeout_rollback_waits(
                &mut || carrier.look(paths, Instant::now(), carrier_sessions()),
                || {
                    rollback(
                        paths,
                        pending,
                        "the new build did not serve within ten minutes of its restart",
                        true,
                    )
                },
                rx,
            )
        }
    }
}

fn commit(paths: &Paths, pending: &Pending) {
    let _lock = Lock::take(paths, true);
    if load_pending(paths).as_ref() != Some(pending) {
        return;
    }
    let mut state = load_state(paths);
    state.applied_commit = Some(pending.commit.clone());
    state.applied_committed_at = pending.committed_at;
    let took = now().saturating_sub(pending.started_at);
    state.last = Some(format!("updated to {} (serving {took} s after the flip)", pending.commit));
    let turns_lost = count_turns_lost(pending);
    state.look = Some(
        settled_look(state.look.take(), pending, super::look::Settle::Updated)
            .with_turns_lost(&pending.commit, turns_lost),
    );
    state.last_at = now();
    clear_pending(paths);
    disarm_guard();
    let (profiles, packages) = store::gc(paths, &[pending.from], &state.installed);
    state.installed.retain(|sha| !packages.contains(sha));
    let _ = save_state(paths, &state);
    log(&format!(
        "updated to {} (profile {}, serving {took} s after the flip); removed profiles {profiles:?}",
        pending.commit, pending.to
    ));
}

/// Records acpmux sessions mid-turn before the restarts (usually none;
/// `adopt`/`install` skip the idle wait). If `ls` fails, count stays unknown.
fn note_turns_at_restart(paths: &Paths, pending: &Pending) {
    let at_restart = match acpmux(&["--json", "ls"]) {
        Some((true, ls)) => super::busy_sessions_in(&ls),
        _ => None,
    };
    let Some(at_restart) = at_restart else {
        return log("the sessions before the restart are unread; turns lost stay uncounted");
    };
    if !at_restart.is_empty() {
        log(&format!("{} session(s) mid-turn at the restart", at_restart.len()));
    }
    let noted = Pending { turns_at_restart: Some(at_restart), ..pending.clone() };
    if let Err(e) = save_pending(paths, &noted) {
        log(&format!("noting the sessions before the restart: {e}"));
    }
}

/// Turns the restarts cut ([`super::turns_lost_in`]); None if either session list is unread.
fn count_turns_lost(pending: &Pending) -> Option<u32> {
    let at_restart = pending.turns_at_restart.as_ref()?;
    if at_restart.is_empty() {
        return Some(0);
    }
    let lost = match acpmux(&["--json", "ls"]) {
        Some((true, ls)) => super::turns_lost_in(&ls, at_restart),
        _ => None,
    };
    log(&format!("turns lost to the update: {lost:?} of {}", at_restart.len()));
    lost
}

/// Look after the flip, for the Cloud census (did a build stay put).
pub(super) fn settled_look(
    look: Option<super::look::Look>,
    pending: &Pending,
    how: super::look::Settle,
) -> super::look::Look {
    super::look::Look::settle(
        look,
        &pending.commit,
        pending.started_at.saturating_mul(1000),
        how,
        wall_ms(),
    )
}

/// Flips back, restarts the new build. `Some(wait)`: a bind is in flight,
/// nothing done; recheck carrier sessions after `wait`.
fn rollback(paths: &Paths, pending: &Pending, why: &str, in_host: bool) -> Option<Duration> {
    let _lock = Lock::take(paths, true);
    if load_pending(paths).as_ref() != Some(pending) {
        return None;
    }
    // A stopped worker leaves the rollback to the guard.
    let _commit = Committing::enter();
    if stopped() {
        return None;
    }
    // Gated: no bind goes out or is in flight; the hold doesn't stop it.
    let rolled = Gate::new(paths).run(wall_ms(), Honor::Nothing, |inside| {
        log(&format!("rolling {} back to profile {}: {why}", pending.commit, pending.from));
        if let Err(e) = store::flip(paths, pending.from) {
            log(&format!("flipping back to profile {}: {e}", pending.from));
            return;
        }
        let mut state = load_state(paths);
        record_rollback(&mut state, pending);
        state.last = Some(format!("rolled back {}: {why}", pending.commit));
        state.look =
            Some(settled_look(state.look.take(), pending, super::look::Settle::RolledBack));
        state.last_at = now();
        let _ = save_state(paths, &state);
        clear_pending(paths);
        if in_host {
            disarm_guard();
        }
        inside.restart_queued(wall_ms());
        restart_after_flip(paths, &store_binary(&pending.cmux_tui));
    });
    match rolled {
        Ok(()) => None,
        Err(refused) => {
            log(&format!("the rollback waits: {refused}"));
            Some(refused.retry_in())
        }
    }
}

fn systemctl(args: &[&str]) -> bool {
    let Some(limit) = command_timeout() else {
        log(&format!("systemctl {} not run: past the bound", args.join(" ")));
        return false;
    };
    Command::new("timeout")
        .arg(limit)
        .arg("systemctl")
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success())
}

/// Work user's `systemctl --user`, ≤60 s.
fn user_systemctl(args: &[&str]) -> bool {
    let Some(user) = crate::linux::spawn::lookup_user(WORK_USER) else { return false };
    let Some(limit) = command_timeout() else {
        log(&format!("systemctl --user {} not run: past the bound", args.join(" ")));
        return false;
    };
    Command::new("timeout")
        .arg(limit)
        .args(["runuser", "-u", WORK_USER, "--", "env"])
        .arg(format!("XDG_RUNTIME_DIR=/run/user/{}", user.uid))
        .args(["systemctl", "--user"])
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success())
}

/// Old build's guard, timer at [`GUARD_AFTER_SECS`].
pub(super) fn arm_guard(pending: &Pending) -> Result<(), String> {
    arm_guard_with(pending, &store::profile_dir(&Paths::new("/"), pending.from).join("bin/cmux"))
}

/// [`arm_guard`] with `program`: an [`adopt`]'s old build has no guard.
fn arm_guard_with(pending: &Pending, program: &Path) -> Result<(), String> {
    disarm_guard();
    let _ = systemctl(&["stop", &format!("{GUARD_UNIT}.service")]);
    let _ = systemctl(&[
        "reset-failed",
        &format!("{GUARD_UNIT}.service"),
        &format!("{GUARD_UNIT}.timer"),
    ]);
    // Bounded: a loaded boot keeps the manager busy.
    let limit = command_timeout().ok_or("systemd-run not run: past the bound")?;
    let status = Command::new("timeout")
        .arg(limit)
        .arg("systemd-run")
        .arg(format!("--unit={GUARD_UNIT}"))
        .arg(format!("--on-active={GUARD_AFTER_SECS}"))
        // --collect: next update can recreate the units.
        .args(["--collect", "--timer-property=AccuracySec=10s", "--property=Type=oneshot"])
        .arg("--quiet")
        .arg(program)
        .args(["host", "update", "guard", "--to", &pending.to.to_string()])
        .stdin(Stdio::null())
        .status()
        .map_err(|e| format!("systemd-run: {e}"))?;
    if status.success() { Ok(()) } else { Err(format!("systemd-run exited {status}")) }
}

/// Stops the guard timer (never called by guard).
pub(super) fn disarm_guard() {
    let _ = systemctl(&["stop", &format!("{GUARD_UNIT}.timer")]);
    let _ = systemctl(&["reset-failed", &format!("{GUARD_UNIT}.timer")]);
}

/// Reports stopping ([`report_then_restart`]), then restarts acpmux,
/// other `cmux-*` units, last `cmux-host.service`.
pub(super) fn restart_after_flip(paths: &Paths, old: &Path) {
    report_then_restart(
        || after_flip::report_stopping(paths),
        || after_flip::restart_services(old),
    );
}

/// [`restart_after_flip`]'s effects; tests swap in a call record.
#[cfg(not(test))]
mod after_flip {
    use std::path::Path;

    use crate::config::Paths;

    pub(super) fn report_stopping(paths: &Paths) -> Result<(), String> {
        crate::cloud::role::report_stopping(paths, crate::cloud::role::STOPPING_REPORT_BOUND)
    }

    pub(super) fn restart_services(old: &Path) {
        super::restart_others(old);
        let _ = super::systemctl(&["restart", "--no-block", super::HOST_UNIT]);
    }
}

#[cfg(test)]
pub(super) mod after_flip {
    use std::cell::RefCell;
    use std::path::Path;

    use crate::config::Paths;

    thread_local! {
        /// What [`super::restart_after_flip`] did on this thread, in order.
        pub(in crate::updater) static CALLS: RefCell<Vec<String>> = const { RefCell::new(Vec::new()) };
    }

    pub(super) fn report_stopping(paths: &Paths) -> Result<(), String> {
        CALLS.with(|c| c.borrow_mut().push(format!("stopping {}", paths.at("/").display())));
        Ok(())
    }

    pub(super) fn restart_services(old: &Path) {
        CALLS.with(|c| c.borrow_mut().push(format!("restart {}", old.display())));
    }
}

/// Bounded `stopping` `report` (Cloud hands no spare out), then `restart`
/// anyway; a failed report is logged.
pub(super) fn report_then_restart(
    report: impl FnOnce() -> Result<(), String>,
    restart: impl FnOnce(),
) {
    match report() {
        Ok(()) => log("reported stopping to the Cloud before the restart"),
        Err(e) => log(&format!("the stopping report before the restart: {e}")),
    }
    restart();
}

/// [`restart_after_flip`] minus `cmux-host.service`: acpmux, and `cmux-*` units
/// systemd says start cmux-tui; not by `_old`, which a pinned install may
/// not match (plans/cmux-next/pty-holder.md §4).
pub(super) fn restart_others(_old: &Path) {
    if !user_systemctl(&["restart", "--no-block", ACPMUX_UNIT]) {
        log("restarting the work user's acpmux.service failed (none on this image?)");
    }
    let listed = systemctl_stdout(&[
        "list-units",
        "--type=service",
        "--state=running",
        "--plain",
        "--no-legend",
        "--no-pager",
        "cmux-*.service",
    ]);
    for unit in running_units(listed.as_deref().unwrap_or_default()) {
        // Only image units; other runners of the binary stay.
        if unit == HOST_UNIT || unit.starts_with(GUARD_UNIT) {
            continue;
        }
        let exec = systemctl_stdout(&["show", "--property=ExecStart", "--value", &unit]);
        if exec.as_deref().is_some_and(starts_cmux_tui) {
            let _ = systemctl(&["restart", "--no-block", &unit]);
        }
    }
}

/// Bounded `systemctl` stdout, or None.
fn systemctl_stdout(args: &[&str]) -> Option<String> {
    let Some(limit) = command_timeout() else {
        log(&format!("systemctl {} not run: past the bound", args.join(" ")));
        return None;
    };
    let output = Command::new("timeout")
        .arg(limit)
        .arg("systemctl")
        .args(args)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    output.status.success().then(|| String::from_utf8_lossy(&output.stdout).into_owned())
}

/// `cmux-*` units in `list-units` output (first words).
pub(super) fn running_units(listed: &str) -> Vec<String> {
    let mut units: Vec<String> = Vec::new();
    for line in listed.lines() {
        let Some(unit) = line.split_whitespace().next() else { continue };
        if unit.starts_with("cmux-")
            && unit.ends_with(".service")
            && !unit.contains('/')
            && !units.iter().any(|u| u == unit)
        {
            units.push(unit.to_owned());
        }
    }
    units
}

/// Whether `ExecStart` (`{ path=… ; argv[]=… }`) runs cmux-tui.
pub(super) fn starts_cmux_tui(exec_start: &str) -> bool {
    exec_start.split(';').any(|field| {
        let field = field.trim().trim_start_matches('{').trim();
        field
            .strip_prefix("path=")
            .is_some_and(|path| Path::new(path.trim()).file_name().is_some_and(|n| n == CMUX_TUI))
    })
}

/// `status [--json] | check [--skip-resume-hold] | guard --to N`; the skip is
/// for the Scaler's warmed spare ([`Honor::AllButResume`]).
pub fn verb(args: &[String]) -> u8 {
    let paths = Paths::new("/");
    match args.iter().map(String::as_str).collect::<Vec<_>>().as_slice() {
        ["status"] | ["status", "--json"] => {
            let state = load_state(&paths);
            let value = json!({
                "channel": CHANNEL_URL,
                "off": off_reason(&paths),
                "current": store::current_generation(&paths).ok(),
                "generations": store::generations(&paths),
                "cmux_tui": store::current_generation(&paths).ok()
                    .and_then(|g| store::linked_package(&paths, g, CMUX_TUI).ok()),
                "pending": load_pending(&paths),
                "state": state,
            });
            println!("{value}");
            0
        }
        ["adopt"] => {
            let outcome = adopt(&paths);
            log(&outcome.line());
            println!("{}", outcome.json(None));
            if matches!(outcome, Outcome::Failed(_)) { 1 } else { 0 }
        }
        ["install", "--file", file, "--commit", commit, "--committed-at", at] => {
            let Ok(at) = at.parse::<u64>() else { return 2 };
            let outcome = install_pinned(&paths, Path::new(file), commit, at);
            log(&outcome.line());
            println!("{}", outcome.json(None));
            if matches!(outcome, Outcome::Failed(_)) { 1 } else { 0 }
        }
        ["check"] | ["check", "--skip-resume-hold"] => {
            let honor = if args.len() > 1 { Honor::AllButResume } else { Honor::All };
            let (outcome, skipped) = check(&paths, honor);
            println!("{}", outcome.json(skipped));
            if matches!(outcome, Outcome::Failed(_)) { 1 } else { 0 }
        }
        // No pause record: the guard's rollback ignores holds (`Honor::Nothing`,
        // #37280) and waits only for attached carrier sessions.
        ["guard", "--to", to] => {
            let Ok(to) = to.parse::<u64>() else { return 2 };
            let Some(pending) = load_pending(&paths).filter(|p| p.to == to) else { return 0 };
            if store::current_generation(&paths).ok() != Some(to) {
                clear_pending(&paths);
                return 0;
            }
            let mut carrier = RollbackCarrier::default();
            guard_rollback_waits(
                &mut || carrier.look(&paths, Instant::now(), carrier_sessions()),
                || {
                    rollback(
                        &paths,
                        &pending,
                        "the new build did not prove itself within twenty minutes of the flip",
                        false,
                    )
                },
                std::thread::sleep,
            );
            0
        }
        _ => {
            eprintln!(
                "usage: cmux host update status [--json] | check [--skip-resume-hold] | adopt | install --file PATH --commit SHA --committed-at SECONDS | guard --to GENERATION"
            );
            2
        }
    }
}

#[cfg(test)]
#[path = "role_lock_tests.rs"]
mod lock_tests;
