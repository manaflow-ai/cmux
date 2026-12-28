//! Input for a terminal still being created (`terminal-input-while-creating-v1`, cx-wb5.78).
//!
//! A pane or tab creation that names a caller-minted `terminal_id` registers that id as
//! creating when the daemon receives the request, before its host starts and before the commit.
//! Input addressed to the id (`send {terminal_id}`) is then kept in one FIFO per id, in arrival
//! order across connections, up to [`CREATING_INPUT_LIMIT`] bytes. When the creation committed
//! and its terminal is live, the queue is written to it in order. Until that flush ended, input
//! to the id still joins the queue, and every other input path to the new terminal (`send
//! {surface}`, `send-key`, the `terminal.input.*` effects, image paste, `clear-history`) waits
//! for it, or starts it when the commit's flush has not
//! ([`Mux::wait_for_creating_input_flush`]), so queued bytes precede all later input. No
//! daemon-wide lock is held while bytes go to a host. A creation that fails or a closed
//! connection writes nothing; each sending connection gets its own bytes back in one
//! `terminal-input-unclaimed` notice. Clients send keys to the new terminal at once and never
//! hold or replay them.
//!
//! One rule for every queue (a creation's and an adoption's): the queue lives until its
//! operation ends, and that end writes it in order or gives it back. Every creation that starts
//! its commit ends it (`CreateCleanup`'s drop: commit, failure, cancel or panic) and every
//! adoption thread ends it ([`Mux::finish_adopting_input`]). [`INPUT_QUEUE_BACKSTOP`] (from the
//! first queued byte) gives a queue back (`reason: "expired"`) only when its operation never
//! ends. A queue was given back 10 s after its first byte before: a creation or an adoption that
//! took longer still went live, and the keys typed into it went to the focused terminal of the
//! window (the app types given-back bytes there) or nowhere, not to the terminal they were for.
//!
//! The connection that sent a creation can cancel its input (`cancel-creating-input`,
//! `creating-input-cancel-v1`, [`Mux::cancel_creating_input`]): the person closed the pane that
//! was still starting, so a line typed in it must never reach a shell. The creation itself is not
//! stopped. The caller's queued bytes are dropped with no notice (given back, the client would
//! type them in the terminal that has focus); bytes other connections queued go back to them
//! (`reason: "cancelled"`). The id then refuses input (`input.cancelled`): until the creation
//! ends, and when it committed for the expiry time after that, so a key sent by the id late cannot
//! reach the terminal the commit made live before its creator closes it.
//!
//! A terminal whose surviving host is being adopted (after an update's handoff or a crash, each
//! host adopts on its own thread after the new owner answers) takes input the same way: it is
//! listed as adopting but has no live surface yet, and its input was refused as `unknown
//! terminal`, so keys typed during an update were lost. Input for it is queued once an adoption
//! of the id runs; the adoption's end ([`Mux::finish_adopting_input`]) writes the queue to the
//! adopted terminal in order, or gives it back (`reason: "failed"`) when no live terminal has
//! the id. Its queue waits for that end, by the rule above: an update's new owner adopted for
//! 48 s at 320 terminals on a loaded Mac.

use super::*;
use crate::input_ids::{InputIds, UncertainWrite};
use cmux_scope::ThreadBuilderExt as _;
use std::ops::ControlFlow;

/// The most bytes queued for one creating terminal; more is refused (`input.overflow`).
pub(crate) const CREATING_INPUT_LIMIT: usize = 64 * 1024;
/// How long other input waits for a queue being written, and how long a cancelled creation that
/// committed refuses input by its id. No queue is given back at this time (see
/// [`INPUT_QUEUE_BACKSTOP`]).
const CREATING_INPUT_EXPIRY: Duration = Duration::from_secs(10);
/// A queue (a creation's or an adoption's) is written or given back when its operation ends;
/// this gives it back (`reason: "expired"`) only when the operation has not ended this long
/// after the first queued byte, so it only bounds one that never ends. 2.5 times the slowest
/// operation measured (an adoption of 48 s: 320 terminals, load 4-6 times the cores). The queue
/// holds at most [`CREATING_INPUT_LIMIT`] bytes meanwhile.
const INPUT_QUEUE_BACKSTOP: Duration = Duration::from_secs(120);
/// Test hook: a shorter [`CREATING_INPUT_EXPIRY`] in milliseconds.
const EXPIRY_OVERRIDE_ENV: &str = "CMUX_TUI_TEST_CREATING_INPUT_EXPIRY_MS";
/// Test hook (fault injection): the flush starts this many milliseconds after the commit, so a
/// test can send input by another path inside that window.
const FLUSH_DELAY_ENV: &str = "CMUX_TUI_TEST_CREATING_INPUT_FLUSH_DELAY_MS";

/// Gives one connection its queued bytes back: `(terminal_id, bytes, reason)`.
pub(crate) type UnclaimedNotice = Arc<dyn Fn(&str, &[u8], &str) + Send + Sync>;

/// A terminal-addressed send stays in a creation's FIFO until the PTY can accept it.
#[derive(Clone, Copy)]
struct TerminalInput<'a> {
    bytes: &'a [u8],
    paste: bool,
    input_id: Option<&'a str>,
}

impl TerminalInput<'_> {
    fn write(self, surface: &Surface) -> anyhow::Result<bool> {
        if !self.bytes.is_empty() {
            surface.note_input_starts();
        }
        let write = || {
            if self.bytes.is_empty() {
                Ok(())
            } else if self.paste {
                surface.write_paste(self.bytes)
            } else {
                surface.write_bytes(self.bytes)
            }
        };
        if let Some(id) = self.input_id {
            let Surface::Pty(pty) = surface else {
                anyhow::bail!("browser surface does not accept terminal input");
            };
            pty.input_port.input_ids.run(id, || {
                write().map_err(|error| crate::input_ids::write_error(error.into(), false))
            })
        } else {
            write()?;
            Ok(false)
        }
    }
}

struct QueuedInput {
    input_id: Option<String>,
    client: u64,
    bytes: Vec<u8>,
    paste: bool,
    notice: UnclaimedNotice,
}

struct CreatingTerminal {
    generation: u64,
    /// The connection whose creation named the id, the only one that may cancel its input. `None`
    /// for the queue of an adoption.
    owner: Option<u64>,
    queued: Vec<QueuedInput>,
    /// An acknowledgement of queue admission can be lost before the PTY exists.
    input_ids: InputIds,
    bytes: usize,
    expiry_started: bool,
    /// The creation committed and the queue is being written; the entry stays until it is empty.
    flushing: bool,
    /// The queue belongs to the adoption of a surviving host, not to a creation: the adoption's
    /// end writes it or gives it back.
    adopting: bool,
    /// The owner cancelled the creation's input ([`Mux::cancel_creating_input`]): the queue was
    /// dropped, nothing more is written and input for the id is refused.
    cancelled: bool,
    /// A cancelled creation committed: the entry refuses input for the id until this time, then
    /// it is forgotten (by the next input for the id, the next creation or the next cancel).
    forget_at: Option<Instant>,
}

impl CreatingTerminal {
    fn new(generation: u64, owner: Option<u64>, adopting: bool) -> Self {
        Self {
            generation,
            owner,
            queued: Vec::new(),
            input_ids: InputIds::default(),
            bytes: 0,
            expiry_started: false,
            flushing: false,
            adopting,
            cancelled: false,
            forget_at: None,
        }
    }

    /// Whether a queue of this terminal can still be written: input sent by another path waits
    /// for it. A cancelled creation has none once no flush of it runs.
    fn may_write_a_queue(&self) -> bool {
        !self.cancelled || self.flushing
    }
}

/// The creating terminals of one daemon, keyed by host terminal id (32 hex).
/// The time of the queues' backstop. The daemon uses the system's; a test injects one it moves by
/// hand ([`Mux::set_input_queue_clock_for_test`]), so a backstop test waits for no real time.
pub(crate) trait InputQueueClock: Send + Sync {
    fn now(&self) -> Instant;
}

struct SystemInputQueueClock;

impl InputQueueClock for SystemInputQueueClock {
    fn now(&self) -> Instant {
        Instant::now()
    }
}

pub(crate) struct CreatingInputs {
    terminals: Mutex<HashMap<String, CreatingTerminal>>,
    /// How many terminals have a queue that can still be written (every entry of the map but a cancelled creation
    /// with no flush running), stored under its lock after each change. A key reads it with no lock and takes the
    /// lock only while a terminal is creating (R-DAEMON-STATE stage S1).
    creating: AtomicUsize,
    ended: Condvar,
    next_generation: AtomicU64,
    /// Queues given back by [`INPUT_QUEUE_BACKSTOP`] since the daemon started: each is a creation
    /// or adoption that never ended. The backstop's log line prints it.
    backstop_give_backs: AtomicU64,
    /// The backstop's time ([`InputQueueClock`]).
    clock: RwLock<Arc<dyn InputQueueClock>>,
}

impl Default for CreatingInputs {
    fn default() -> Self {
        Self {
            terminals: Mutex::default(),
            creating: AtomicUsize::default(),
            ended: Condvar::default(),
            next_generation: AtomicU64::default(),
            backstop_give_backs: AtomicU64::default(),
            clock: RwLock::new(Arc::new(SystemInputQueueClock)),
        }
    }
}

impl CreatingInputs {
    /// Adds the creating terminal `terminal_id`; the count follows, under the lock.
    fn insert(
        &self,
        terminals: &mut HashMap<String, CreatingTerminal>,
        terminal_id: &str,
        creating: CreatingTerminal,
    ) {
        terminals.insert(terminal_id.to_string(), creating);
        self.recount(terminals);
    }

    /// Stores the count of terminals whose queue can still be written; the caller holds the lock.
    fn recount(&self, terminals: &HashMap<String, CreatingTerminal>) {
        let creating = terminals.values().filter(|creating| creating.may_write_a_queue()).count();
        self.creating.store(creating, Ordering::Release);
    }

    /// Forgets the cancelled creations whose refusal time is over; the caller holds the lock.
    fn forget_cancelled(&self, terminals: &mut HashMap<String, CreatingTerminal>, now: Instant) {
        terminals.retain(|_, creating| creating.forget_at.is_none_or(|at| now < at));
        self.recount(terminals);
    }

    /// The connection that cancelled the input of `terminal_id`'s creation, when one did.
    fn cancelled_by(&self, terminal_id: &str) -> Option<u64> {
        let terminals = self.terminals.lock().unwrap_or_else(PoisonError::into_inner);
        let creating = terminals.get(terminal_id).filter(|creating| creating.cancelled)?;
        creating.owner
    }

    /// Whether input for `terminal_id` is refused: its creator cancelled the creation's input and
    /// the refusal time is not over. An entry whose time is over is forgotten here.
    fn refuses_input(
        &self,
        terminals: &mut HashMap<String, CreatingTerminal>,
        terminal_id: &str,
    ) -> bool {
        let Some(creating) = terminals.get(terminal_id) else { return false };
        if creating.forget_at.is_some_and(|at| Instant::now() >= at) {
            self.remove(terminals, terminal_id);
            return false;
        }
        creating.cancelled
    }

    /// Removes the creating terminal `terminal_id` (its queue was written or given back); the count follows, under
    /// the lock, after every byte of the queue went to the terminal.
    fn remove(
        &self,
        terminals: &mut HashMap<String, CreatingTerminal>,
        terminal_id: &str,
    ) -> Option<CreatingTerminal> {
        let removed = terminals.remove(terminal_id);
        self.recount(terminals);
        removed
    }
}

/// Where `write_terminal_input` put the bytes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum TerminalInputTarget {
    /// Kept for a creating terminal (or one whose queue is being written).
    Queued,
    /// Written to the live terminal.
    Written,
    /// A previous send with this id was queued or written.
    Duplicate,
}

/// `write_terminal_input` refused bytes that would take a creating terminal's queue over
/// [`CREATING_INPUT_LIMIT`]; nothing of the request was queued.
#[derive(Debug)]
pub(crate) struct InputOverflow {
    queued: usize,
}

impl fmt::Display for InputOverflow {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "the creating terminal already holds {} queued bytes (limit {CREATING_INPUT_LIMIT})",
            self.queued
        )
    }
}

impl std::error::Error for InputOverflow {}

/// `write_terminal_input` refused bytes for a terminal whose creator cancelled the creation's
/// input (`cancel-creating-input`); nothing was queued or written.
#[derive(Debug)]
pub(crate) struct InputCancelled;

impl fmt::Display for InputCancelled {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("the input of this terminal's creation was cancelled")
    }
}

impl std::error::Error for InputCancelled {}

/// The `error_code` of a refused input (`input.overflow`, `input.cancelled`).
pub(crate) fn error_code(error: &anyhow::Error) -> Option<String> {
    if error.downcast_ref::<InputOverflow>().is_some() {
        return Some("input.overflow".to_string());
    }
    error.downcast_ref::<InputCancelled>().map(|_| "input.cancelled".to_string())
}

/// The give-back reason of a queue whose creation or adoption did not end within the backstop.
const EXPIRED: &str = "expired";

/// [`CREATING_INPUT_EXPIRY`], or the test's shorter one.
fn creating_input_expiry() -> Duration {
    env_millis(EXPIRY_OVERRIDE_ENV).unwrap_or(CREATING_INPUT_EXPIRY)
}

fn env_millis(name: &str) -> Option<Duration> {
    std::env::var(name).ok().and_then(|ms| ms.parse().ok()).map(Duration::from_millis)
}

impl Mux {
    /// A creation that names `terminal_id` was received from connection `owner`: input for the id
    /// is queued from now on, and only `owner` may cancel it. Returns the generation the creation
    /// must end, or `None` when it does not own the id's queue: a live terminal already has the
    /// id (a refused or replayed create: input goes to it), or an earlier creation of the id is
    /// still in flight (or was cancelled a moment ago) and owns it.
    pub(crate) fn begin_creating_input(&self, terminal_id: &str, owner: u64) -> Option<u64> {
        let inputs = &self.creating_inputs;
        // The live check and the insert are one step under the creating lock. The check reads the
        // session state (lane off, or a poisoned state; lock order: creating, then state) or, on the
        // input lane, the published routes of the last finished change: a commit still in progress has
        // not made the id live, as when the old path takes the state before that commit, so every
        // answer is one the old path can give. On both arms the read ends before the insert, so a
        // commit can make the id live in between; the entry is then written to the live terminal in
        // order, by the creation's finish or by the next input on another path
        // (`wait_for_creating_input_flush`), or given back, as any queue.
        let mut terminals = inputs.terminals.lock().unwrap_or_else(PoisonError::into_inner);
        inputs.forget_cancelled(&mut terminals, Instant::now());
        if terminals.contains_key(terminal_id)
            || self.live_surface_for_terminal(terminal_id).is_some()
        {
            return None;
        }
        let generation = inputs.next_generation.fetch_add(1, Ordering::Relaxed);
        let creating = CreatingTerminal::new(generation, Some(owner), false);
        inputs.insert(&mut terminals, terminal_id, creating);
        Some(generation)
    }

    /// `cancel-creating-input`: connection `client` cancels the input of the creation of
    /// `terminal_id` that it sent. True when it owns a creation of the id that has not ended or
    /// whose queue is still being written (also when it cancelled it before). Its own queued
    /// bytes are dropped, with no notice; other connections get theirs back (`"cancelled"`).
    /// From now on the creation writes nothing and input for the id is refused
    /// ([`InputCancelled`]): the end of the creation keeps that for the expiry time when it
    /// committed. A flush that runs loses the rest of its queue; the write it is in is not
    /// recalled. False, and nothing changes, for another connection, an adoption's queue, an
    /// unknown id, and a creation whose queue was already written or given back.
    pub(crate) fn cancel_creating_input(&self, terminal_id: &str, client: u64) -> bool {
        let inputs = &self.creating_inputs;
        let mut terminals = inputs.terminals.lock().unwrap_or_else(PoisonError::into_inner);
        inputs.forget_cancelled(&mut terminals, Instant::now());
        let Some(creating) = terminals.get_mut(terminal_id) else { return false };
        if creating.owner != Some(client) {
            return false;
        }
        if creating.cancelled {
            return true;
        }
        creating.cancelled = true;
        creating.bytes = 0;
        let mut others = std::mem::take(&mut creating.queued);
        others.retain(|input| input.client != client);
        inputs.recount(&terminals);
        // The expiry of the dropped queue ends, and input that waits for a flush looks again.
        inputs.ended.notify_all();
        drop(terminals);
        give_back(terminal_id, others, "cancelled");
        true
    }

    /// Write input to the terminal with host id `terminal_id`: queued while it is being created
    /// or its queue is being written, written at once when it is live.
    pub(crate) fn write_terminal_input(
        self: &Arc<Self>,
        terminal_id: &str,
        client: u64,
        bytes: &[u8],
        paste: bool,
        notice: UnclaimedNotice,
    ) -> anyhow::Result<TerminalInputTarget> {
        self.write_terminal_input_with_id(terminal_id, client, bytes, paste, None, notice)
    }

    pub(crate) fn write_terminal_input_with_id(
        self: &Arc<Self>,
        terminal_id: &str,
        client: u64,
        bytes: &[u8],
        paste: bool,
        input_id: Option<&str>,
        notice: UnclaimedNotice,
    ) -> anyhow::Result<TerminalInputTarget> {
        let input = TerminalInput { bytes, paste, input_id };
        {
            let inputs = &self.creating_inputs;
            let mut terminals = inputs.terminals.lock().unwrap_or_else(PoisonError::into_inner);
            if inputs.refuses_input(&mut terminals, terminal_id) {
                return Err(InputCancelled.into());
            }
            if let Some(creating) = terminals.get_mut(terminal_id) {
                return self.queue_input(terminal_id, creating, client, input, notice);
            }
        }
        // Live, and no flush is pending: written outside the creating lock. Not live: queued
        // while the terminal's host adopts.
        let surface = match self.live_surface_for_terminal(terminal_id) {
            Some(surface) => surface,
            None => match self.queue_adopting_input(terminal_id, client, input, notice)? {
                ControlFlow::Continue(surface) => surface,
                ControlFlow::Break(target) => return Ok(target),
            },
        };
        if input.write(&surface)? {
            return Ok(TerminalInputTarget::Duplicate);
        }
        if !bytes.is_empty() {
            self.note_terminal_input(&surface, client);
        }
        Ok(TerminalInputTarget::Written)
    }

    /// Queue input in `creating`'s FIFO (the caller holds the creating lock), or refuse it whole
    /// past [`CREATING_INPUT_LIMIT`]. The first queued byte starts the backstop.
    fn queue_input(
        self: &Arc<Self>,
        terminal_id: &str,
        creating: &mut CreatingTerminal,
        client: u64,
        input: TerminalInput<'_>,
        notice: UnclaimedNotice,
    ) -> anyhow::Result<TerminalInputTarget> {
        // An empty identified send needs a receipt at handoff, too. Charge its marker one byte
        // so a stream of such requests cannot grow the pending FIFO unboundedly.
        let cost = input.bytes.len().max(1);
        let check_room = || {
            if creating.bytes + cost > CREATING_INPUT_LIMIT {
                return Err(InputOverflow { queued: creating.bytes }.into());
            }
            Ok(())
        };
        if let Some(id) = input.input_id {
            if creating.input_ids.run(id, check_room)? {
                return Ok(TerminalInputTarget::Duplicate);
            }
        } else {
            check_room()?;
        }
        creating.bytes += cost;
        creating.queued.push(QueuedInput {
            client,
            bytes: input.bytes.to_vec(),
            paste: input.paste,
            input_id: input.input_id.map(str::to_owned),
            notice,
        });
        if !creating.expiry_started && !creating.flushing {
            creating.expiry_started = true;
            self.start_input_queue_backstop(terminal_id, creating.generation);
        }
        Ok(TerminalInputTarget::Queued)
    }

    /// Queue the input while an adoption runs, or continue with the surface that went live
    /// meanwhile. The adoption set is read under the creating lock, and an adoption leaves it
    /// before its end takes that lock ([`Mux::finish_adopting_input`]), so every queued input
    /// will be written or given back. Lock order: creating, then the adoption set.
    fn queue_adopting_input(
        self: &Arc<Self>,
        terminal_id: &str,
        client: u64,
        input: TerminalInput<'_>,
        notice: UnclaimedNotice,
    ) -> anyhow::Result<ControlFlow<TerminalInputTarget, Arc<Surface>>> {
        let inputs = &self.creating_inputs;
        let mut terminals = inputs.terminals.lock().unwrap_or_else(PoisonError::into_inner);
        if inputs.refuses_input(&mut terminals, terminal_id) {
            return Err(InputCancelled.into());
        }
        if !terminals.contains_key(terminal_id) {
            if let Some(surface) = self.live_surface_for_terminal(terminal_id) {
                return Ok(ControlFlow::Continue(surface));
            }
            if !self.terminal_adoption_runs(terminal_id) {
                anyhow::bail!("unknown terminal {terminal_id}");
            }
            let generation = inputs.next_generation.fetch_add(1, Ordering::Relaxed);
            let adopting = CreatingTerminal::new(generation, None, true);
            inputs.insert(&mut terminals, terminal_id, adopting);
        }
        let Some(creating) = terminals.get_mut(terminal_id) else {
            anyhow::bail!("unknown terminal {terminal_id}");
        };
        self.queue_input(terminal_id, creating, client, input, notice).map(ControlFlow::Break)
    }

    /// Whether an adoption thread of `terminal_id`'s surviving host runs.
    fn terminal_adoption_runs(&self, terminal_id: &str) -> bool {
        self.terminal_adoptions.lock().unwrap_or_else(PoisonError::into_inner).contains(terminal_id)
    }

    /// The adoption of `terminal_id` ended and the id left the adoption set: input queued while
    /// it adopted goes to the adopted terminal in order, or back to its senders when no live
    /// terminal has the id (the host was lost, the terminal ended or closed).
    pub(super) fn finish_adopting_input(&self, terminal_id: &str) {
        let generation = {
            let terminals =
                self.creating_inputs.terminals.lock().unwrap_or_else(PoisonError::into_inner);
            match terminals.get(terminal_id) {
                Some(creating) if creating.adopting => creating.generation,
                _ => return,
            }
        };
        self.finish_creating_input(terminal_id, generation, None);
    }

    /// Whether `terminal_id` names a live, creating or adopting terminal.
    pub(crate) fn knows_terminal_input_target(&self, terminal_id: &str) -> bool {
        let terminals =
            self.creating_inputs.terminals.lock().unwrap_or_else(PoisonError::into_inner);
        terminals.contains_key(terminal_id)
            || self.live_surface_for_terminal(terminal_id).is_some()
            || self.terminal_adoption_runs(terminal_id)
    }

    /// Make sure no queue of live `surface`'s terminal is pending or being written, so input sent
    /// by another path follows the queued bytes. A queue that is not being written yet (the
    /// commit made the surface live but its flush has not started, or a creation that never
    /// ended left it) is written now, on this thread: the surface is live, so its creation
    /// committed. A queue being written is waited for, bounded by the expiry. Returns at once
    /// when no terminal is creating, and for a creation whose input was cancelled (it writes
    /// nothing more). The caller holds no mux lock.
    pub(crate) fn wait_for_creating_input_flush(&self, surface: &Surface) {
        let inputs = &self.creating_inputs;
        // No terminal is creating, so no queue can be ahead of this input: the count says so with no lock
        // (R-DAEMON-STATE stage S1). A queue of this surface's terminal was added before the terminal went live,
        // and the count drops to zero only after the last queue was written (Release, read here with Acquire).
        if self.input_lane.on() && inputs.creating.load(Ordering::Acquire) == 0 {
            return;
        }
        let mut terminals = inputs.terminals.lock().unwrap_or_else(PoisonError::into_inner);
        if terminals.is_empty() {
            return;
        }
        let Some(identity) = surface.terminal_host_identity() else { return };
        let deadline = Instant::now() + CREATING_INPUT_EXPIRY;
        while let Some(creating) = terminals.get(&identity.terminal_id) {
            let now = Instant::now();
            if now >= deadline || !creating.may_write_a_queue() {
                return;
            }
            if !creating.flushing {
                let generation = creating.generation;
                drop(terminals);
                self.finish_creating_input(&identity.terminal_id, generation, None);
                terminals = inputs.terminals.lock().unwrap_or_else(PoisonError::into_inner);
                continue;
            }
            terminals = inputs
                .ended
                .wait_timeout(terminals, deadline - now)
                .unwrap_or_else(PoisonError::into_inner)
                .0;
        }
    }

    /// The creation of `terminal_id` (generation `generation`) ended. Its queue goes to the live
    /// terminal in order, or back to its senders (`failure` names why; also when no live
    /// terminal has the id). A stale generation, or a flush already running, does nothing. A
    /// creation whose input was cancelled writes nothing: its entry goes when it failed, and
    /// stays for the expiry time when it committed, so input sent by the id late is refused.
    pub(crate) fn finish_creating_input(
        &self,
        terminal_id: &str,
        generation: u64,
        failure: Option<&str>,
    ) {
        let inputs = &self.creating_inputs;
        let mut terminals = inputs.terminals.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(creating) = terminals.get_mut(terminal_id) else { return };
        if creating.generation != generation || creating.flushing {
            return;
        }
        if creating.cancelled {
            // The expiry of the dropped queue is not the end of the creation, and a second end of
            // a committed creation changes nothing: the entry keeps refusing input.
            if failure == Some(EXPIRED) || creating.forget_at.is_some() {
                return;
            }
            let committed =
                failure.is_none() && self.live_surface_for_terminal(terminal_id).is_some();
            if committed {
                creating.forget_at = Some(Instant::now() + creating_input_expiry());
            } else {
                inputs.remove(&mut terminals, terminal_id);
            }
            inputs.ended.notify_all();
            return;
        }
        let live =
            if failure.is_none() { self.live_surface_for_terminal(terminal_id) } else { None };
        let Some(surface) = live else {
            let queued = inputs.remove(&mut terminals, terminal_id).map(|creating| creating.queued);
            inputs.ended.notify_all();
            drop(terminals);
            return give_back(terminal_id, queued.unwrap_or_default(), failure.unwrap_or("failed"));
        };
        creating.flushing = true;
        drop(terminals);
        if let Some(delay) = env_millis(FLUSH_DELAY_ENV) {
            std::thread::sleep(delay);
        }
        let mut clients = Vec::new();
        'flush: loop {
            let batch = {
                let mut terminals = inputs.terminals.lock().unwrap_or_else(PoisonError::into_inner);
                // A flushing entry stays until this loop removes it.
                let Some(creating) = terminals.get_mut(terminal_id) else { break };
                if creating.cancelled {
                    // Cancelled while this flush ran: the rest of the queue was dropped. The
                    // creation committed, so the entry refuses input for the expiry time.
                    creating.flushing = false;
                    creating.forget_at = Some(Instant::now() + creating_input_expiry());
                    inputs.recount(&terminals);
                    inputs.ended.notify_all();
                    break;
                }
                if creating.queued.is_empty() {
                    inputs.remove(&mut terminals, terminal_id);
                    inputs.ended.notify_all();
                    break;
                }
                creating.bytes = 0;
                std::mem::take(&mut creating.queued)
            };
            for (index, input) in batch.iter().enumerate() {
                // Cancelled while this batch is written: the bytes not yet written are not
                // written (a typed line must not get its Return). The creator's are dropped;
                // the others go back to their senders. The next turn ends the flush.
                if let Some(owner) = inputs.cancelled_by(terminal_id) {
                    let rest: Vec<_> =
                        batch.into_iter().skip(index).filter(|i| i.client != owner).collect();
                    give_back(terminal_id, rest, "cancelled");
                    continue 'flush;
                }
                // Remember the applied id on the live PTY before the queue goes away. A
                // reconnect may retry using either the terminal id or a surface placement.
                let written = TerminalInput {
                    bytes: &input.bytes,
                    paste: input.paste,
                    input_id: input.input_id.as_deref(),
                }
                .write(&surface);
                if let Err(error) = written {
                    // The terminal took the earlier bytes; the rest, and all queued since, go
                    // back to their senders. Bytes whose write may still reach the program (its
                    // wait ended during the write) are not given back: that would type them twice.
                    eprintln!(
                        "cmux-tui: queued input for terminal {terminal_id} not written: {error}"
                    );
                    let (later, cancelled_by) = {
                        let mut terminals =
                            inputs.terminals.lock().unwrap_or_else(PoisonError::into_inner);
                        let cancelled =
                            terminals.get(terminal_id).is_some_and(|creating| creating.cancelled);
                        let ended = if cancelled {
                            // Cancelled during the write that failed. The terminal can still be
                            // live, so the entry stays and refuses input for the expiry time, as
                            // after a flush that ended: a key sent late by the id is not written.
                            let owner = terminals.get_mut(terminal_id).and_then(|creating| {
                                creating.flushing = false;
                                creating.forget_at = Some(Instant::now() + creating_input_expiry());
                                creating.owner
                            });
                            inputs.recount(&terminals);
                            (Vec::new(), owner)
                        } else {
                            let creating = inputs.remove(&mut terminals, terminal_id);
                            (creating.map(|creating| creating.queued).unwrap_or_default(), None)
                        };
                        inputs.ended.notify_all();
                        ended
                    };
                    let uncertain = error.is::<UncertainWrite>()
                        || error
                            .downcast_ref::<std::io::Error>()
                            .is_some_and(crate::surface::input_may_be_written);
                    let first_given_back = if uncertain { index.saturating_add(1) } else { index };
                    let mut rest: Vec<_> = batch.into_iter().skip(first_given_back).collect();
                    rest.extend(later);
                    // The creator cancelled meanwhile: its bytes are dropped, never given back.
                    rest.retain(|input| Some(input.client) != cancelled_by);
                    return give_back(terminal_id, rest, "write-failed");
                }
                if !input.bytes.is_empty() && !clients.contains(&input.client) {
                    clients.push(input.client);
                }
            }
        }
        for client in clients {
            self.note_terminal_input(&surface, client);
        }
    }

    /// Give a creating (or adopting) terminal's input back when its creation (or adoption) has
    /// not ended [`INPUT_QUEUE_BACKSTOP`] from now: an operation that never ends.
    fn start_input_queue_backstop(self: &Arc<Self>, terminal_id: &str, generation: u64) {
        let clock =
            self.creating_inputs.clock.read().unwrap_or_else(PoisonError::into_inner).clone();
        let deadline = clock.now() + INPUT_QUEUE_BACKSTOP;
        let mux = Arc::downgrade(self);
        let terminal_id = terminal_id.to_string();
        let spawned =
            std::thread::Builder::new().name("input-queue-backstop".into()).spawn_erased(move || {
                let Some(mux) = mux.upgrade() else { return };
                let inputs = &mux.creating_inputs;
                let mut terminals = inputs.terminals.lock().unwrap_or_else(PoisonError::into_inner);
                // Wakes when any creation ends, or at the deadline: a bounded wait, not a poll.
                loop {
                    if terminals.get(&terminal_id).is_none_or(|creating| {
                        creating.generation != generation || creating.flushing || creating.cancelled
                    }) {
                        return;
                    }
                    let now = clock.now();
                    if now >= deadline {
                        break;
                    }
                    terminals = inputs
                        .ended
                        .wait_timeout(terminals, deadline - now)
                        .unwrap_or_else(PoisonError::into_inner)
                        .0;
                }
                // The loop returned when the entry was gone.
                let Some(creating) = terminals.get(&terminal_id) else { return };
                let operation = if creating.adopting { "adoption" } else { "creation" };
                let bytes = creating.bytes;
                drop(terminals);
                let total = inputs.backstop_give_backs.fetch_add(1, Ordering::Relaxed) + 1;
                eprintln!(
                    "cmux-tui: {bytes} bytes queued for terminal {terminal_id} given back: its \
                     {operation} did not end in {INPUT_QUEUE_BACKSTOP:?} ({total} given back by the \
                     backstop since start)"
                );
                mux.finish_creating_input(&terminal_id, generation, Some(EXPIRED));
            });
        if let Err(error) = spawned {
            eprintln!("cmux-tui: no backstop for queued terminal input: {error}");
        }
    }

    /// Puts `clock` in place of the system's for the backstops of queues started from now on.
    #[cfg(test)]
    pub(crate) fn set_input_queue_clock_for_test(&self, clock: Arc<dyn InputQueueClock>) {
        *self.creating_inputs.clock.write().unwrap_or_else(PoisonError::into_inner) = clock;
    }

    /// Wakes every backstop to read its clock again (a test moved its clock). Under the queues'
    /// lock, so a backstop between its check and its wait cannot miss it.
    #[cfg(test)]
    pub(crate) fn wake_input_queue_backstops_for_test(&self) {
        let _terminals =
            self.creating_inputs.terminals.lock().unwrap_or_else(PoisonError::into_inner);
        self.creating_inputs.ended.notify_all();
    }

    /// Queues the backstop gave back since this mux started.
    #[cfg(test)]
    pub(crate) fn input_queue_backstop_give_backs_for_test(&self) -> u64 {
        self.creating_inputs.backstop_give_backs.load(Ordering::Relaxed)
    }

    /// Runs `hold` while this thread holds the creating-input lock (tests: a person's key must not wait for it).
    #[cfg(test)]
    pub(crate) fn hold_creating_inputs_for_test(&self, hold: &dyn Fn()) {
        let _held = self.creating_inputs.terminals.lock().unwrap_or_else(PoisonError::into_inner);
        hold();
    }

    /// Whether a thread holds the creating-input lock now (tests).
    #[cfg(test)]
    pub(crate) fn creating_inputs_held_for_test(&self) -> bool {
        matches!(
            self.creating_inputs.terminals.try_lock(),
            Err(std::sync::TryLockError::WouldBlock)
        )
    }

    /// The live terminal surface whose host id is `terminal_id`. The creating-input lock's holders call it under
    /// that lock; on the input lane (R-DAEMON-STATE stage S1) it reads the routes of the last finished change, so no
    /// holder waits for the session lock under it and a key that takes it never waits behind one. A commit publishes
    /// its routes before it releases the session lock, and a queue is removed only after its terminal is live, so the
    /// creation checks give the answers they gave under the session lock.
    ///
    /// On the lane, the creating-input lock is a leaf only while the state is not poisoned: on a poisoned state this
    /// takes the session lock under it (creating, then state), as the old path always does. So no code may take the
    /// creating-input lock while it holds the session lock.
    #[track_caller]
    fn live_surface_for_terminal(&self, terminal_id: &str) -> Option<Arc<Surface>> {
        // As `Mux::surface`: the routes are loaded before the poison check (poison never clears), so routes used here
        // come from a change that finished before any panic, and a poisoned state takes the old read. Unlike
        // `Mux::surface`'s, this old read recovers the poison: the creation checks answer from the state, as the old
        // path did (a create whose commit panicked has its terminal in the state, and the routes lack it until a later
        // change that recovers the poison publishes them).
        if self.input_lane.on() {
            let routes = self.state.routes();
            if !self.state.is_poisoned() {
                return routes.live_terminal(terminal_id);
            }
        }
        let state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        crate::route_table::live_terminal(
            &state.surfaces,
            &state.terminal_catalog,
            &state.terminal_catalog_by_host,
            terminal_id,
        )
        .cloned()
    }
}

/// One give-back per sending connection, with its own bytes in order.
fn give_back(terminal_id: &str, queued: Vec<QueuedInput>, reason: &str) {
    let mut senders: Vec<(u64, UnclaimedNotice, Vec<u8>)> = Vec::new();
    for input in queued.into_iter().filter(|input| !input.bytes.is_empty()) {
        match senders.iter_mut().find(|(client, _, _)| *client == input.client) {
            Some((_, _, bytes)) => bytes.extend_from_slice(&input.bytes),
            None => senders.push((input.client, input.notice, input.bytes)),
        }
    }
    for (_, notice, bytes) in senders {
        notice(terminal_id, &bytes, reason);
    }
}
