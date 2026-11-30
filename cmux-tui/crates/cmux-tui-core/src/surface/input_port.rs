//! The terminal's own input port (R-DAEMON-STATE stage S1 step 6, handoff/rewrites/R-DAEMON-STATE/DESIGN.md
//! section 2.6.1).
//!
//! A person's key to a hosted terminal was written to the host socket on the request thread, under the terminal's
//! runtime lock and the host connection's writer. Another writer of the same terminal (a large paste, receipted
//! input, a cell-pixel change waiting for its acknowledgement) held both for its whole write, so the key waited
//! behind it, and a host that did not read its socket stalled the connection's dispatcher.
//!
//! With the stage switch on (`CMUX_TUI_RDS_INPUT`), interactive input to a hosted terminal (keys and pastes:
//! `Surface::write_bytes`, `Surface::write_paste`) goes to the terminal's port instead: one queue per terminal,
//! drained in order by the terminal's own writer thread. The request returns once the port took the bytes; it takes
//! neither the runtime lock nor the host writer.
//!
//! - The writer writes on the route of the terminal's current host connection, which the terminal publishes each
//!   time the connection changes (`PtyTerminalRuntime::replace_runtime`), so it never takes the runtime lock either.
//! - A person's key (at most 1 KB) to an idle port, with nothing queued or in flight and no reconnect wait, is written
//!   on the request's own turn when the connection's writer is free and the host socket has room for it now
//!   (`InputPort::try_write_now`: a room check, then a send with room, under the port lock): no thread hand-off,
//!   which cost each key a wake under load (#35413 A/B). Anything else (a busy writer, a full socket, an error, a
//!   frame ahead) goes to the port as below, so a key still never waits for another writer or a host that stopped
//!   reading.
//! - Once the writer takes a person's key it runs at user-interactive QoS for its life, as the connection threads
//!   that carried the key do (server/input_qos.rs); a port only automation writes to keeps the default QoS.
//! - A lost host connection is retried as `write_bytes` did (cx-6so.49): the writer waits until the terminal
//!   publishes another route ([`InputPort::route_changed`]) and writes to it, until the frame's own deadline,
//!   `HOST_INPUT_RECONNECT_WAIT` after the port took it. The old path's deadline started at the write call, so writes
//!   queued behind a host that does not come back fail together, and a later loss gives its writes their own wait.
//!   When no route will come (the reader ended or gave the host up, or the owner detaches the terminal),
//!   [`InputPort::reconnect_ended`] ends the wait at once and the frame fails then, as the old path's write did.
//! - The port lock is a leaf: no holder of it waits for another lock. So the runtime lock's holders (a route
//!   publication, a detach, the order barrier's callers) may take it.
//! - A full port refuses at once with a typed error: nothing is dropped silently and nothing waits. Each queued
//!   frame counts its bookkeeping too ([`PORT_FRAME_COST`]), so many tiny frames cannot grow the queue without bound.
//! - A connection the reader shut down (`Failed`, it keeps retrying: [`InputRoute::Failed`]) or a reader that ended
//!   takes no input: the write is refused at once, as the old path's write failed then
//!   (`Surface::enqueue_on_input_port`). A replacement's route is accepted as soon as it is installed. While a lost
//!   connection is still `Reconnecting`, input is accepted and the writer waits for the reconnect.
//! - Only the person's keys answer when the port took them ([`InputReply::Accepted`]); a key the port then could not
//!   write (the host is gone and no new one came) is lost, as a failed write was before, and the port logs it. Every
//!   other write waits for its frame's result ([`InputPort::write`]), at most [`INPUT_WRITE_REPLY_WAIT`]: a wait that
//!   ends before the writer took the frame cancels it, and one that ends during its write answers
//!   [`InputMayBeWritten`].
//! - Every other frame of the connection (viewer size, cell pixels, receipted input, clear history, Kitty limits,
//!   clipboard replies, terminate) first waits for the frames the port took before it ([`PortOrder::barrier`], at most
//!   2 s or its caller's sooner deadline). Order holds while the port drains within that bound: a frame still in its
//!   write after it (a large paste to a host that reads slowly) lets the waiting frame go. The barrier does not wait
//!   while the writer waits for a reconnect: the connection that frame goes to is gone, and the replacement is
//!   installed under the runtime lock that frame's writer may hold. The install ends the writer's wait at once.

use std::collections::VecDeque;
use std::sync::atomic::{AtomicU8, Ordering};
use std::sync::{Arc, Condvar, Mutex, PoisonError, Weak};
use std::time::{Duration, Instant};

use super::input::HOST_INPUT_RECONNECT_WAIT;
use super::{PtyTerminalRuntime, TerminalHostConnectionState};
use crate::terminal_host_protocol::{MAX_FRAME_PAYLOAD, MessageKind};
use crate::terminal_host_runtime::HostInputRoute;

/// What one queued frame costs beyond its bytes (its header and allocation), counted against the capacity.
const PORT_FRAME_COST: usize = 64;
/// The most one terminal's port holds; more is refused (`terminal.input_busy`). Two of the largest frames, with
/// their cost.
const INPUT_PORT_BYTE_CAPACITY: usize = 2 * (MAX_FRAME_PAYLOAD + PORT_FRAME_COST);
/// A port writer with nothing to write for this long ends; the next input starts a new one.
const INPUT_PORT_IDLE_EXIT: Duration = Duration::from_secs(30);
/// The writer's stack: it formats and writes one frame at a time.
const INPUT_PORT_STACK_BYTES: usize = 256 * 1024;
/// The longest a write that waits for its frame ([`InputReply::Written`]) waits for the terminal's input port: one
/// reconnect wait for the queue ahead of it, a few blocked socket writes, and slack.
pub(super) const INPUT_WRITE_REPLY_WAIT: Duration = Duration::from_secs(15);

/// The error inside a write's error when its wait ended while the port's writer was writing it: the bytes may still
/// reach the program, so a caller that gives input back must not give these back.
#[derive(Debug)]
pub(crate) struct InputMayBeWritten;

impl std::fmt::Display for InputMayBeWritten {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(
            "terminal input may have been written: the wait ended during its write to the terminal's host",
        )
    }
}

impl std::error::Error for InputMayBeWritten {}

/// Whether `error` is the error of a write that may still reach the program ([`InputMayBeWritten`]).
pub(crate) fn input_may_be_written(error: &std::io::Error) -> bool {
    error.get_ref().is_some_and(|inner| inner.is::<InputMayBeWritten>())
}

/// Where a hosted terminal's interactive input goes, published without the runtime lock.
pub(crate) enum InputRoute {
    /// The current host connection.
    Hosted(HostInputRoute),
    /// The host exited and the terminal keeps its final screen: input is dropped, as `write_bytes` drops it.
    Exited,
    /// The reader shut the host connection down and keeps retrying (`Failed`): input is refused until a
    /// replacement is installed, as the old path's write to the shut connection failed.
    Failed,
}

/// Why the port did not take a write.
#[derive(Debug)]
pub(crate) enum InputRefused {
    /// The port already holds [`INPUT_PORT_BYTE_CAPACITY`] bytes (retryable).
    Busy,
    /// One write larger than a host frame.
    TooLarge,
    /// No writer thread could start.
    NoWriter(std::io::Error),
}

impl From<InputRefused> for std::io::Error {
    fn from(refused: InputRefused) -> Self {
        match refused {
            InputRefused::Busy => std::io::Error::new(
                std::io::ErrorKind::WouldBlock,
                "terminal.input_busy: the terminal's input port is full",
            ),
            InputRefused::TooLarge => std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "terminal input is larger than one host frame",
            ),
            InputRefused::NoWriter(error) => error,
        }
    }
}

/// Where the port reports one frame's write to a writer that waits for it ([`InputReply::Written`]).
type FrameDone = std::sync::mpsc::SyncSender<std::io::Result<()>>;

/// A waited-for frame is still queued, taken by the writer to write, or cancelled by its waiter.
const FRAME_QUEUED: u8 = 0;
const FRAME_TAKEN: u8 = 1;
const FRAME_CANCELLED: u8 = 2;

/// The writer waiting for one frame's result ([`InputPort::write`]).
struct FrameWaiter {
    done: FrameDone,
    /// [`FRAME_QUEUED`], then [`FRAME_TAKEN`] (the port's writer) or [`FRAME_CANCELLED`] (the waiter gave up first).
    state: Arc<AtomicU8>,
}

impl FrameWaiter {
    /// The port's writer takes the frame to write it; false when its waiter already gave up on it.
    fn take(&self) -> bool {
        self.state
            .compare_exchange(FRAME_QUEUED, FRAME_TAKEN, Ordering::AcqRel, Ordering::Acquire)
            .is_ok()
    }
}

/// What a write to a hosted terminal's input port answers (S1.6b): the person's keys return when the port took them;
/// every other writer (a script's `send`, a resource input effect, the creating-input flush, an image paste) waits
/// for its frame's write, so its error reaches it as on the old path.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum InputReply {
    /// The port took the bytes; nothing waits (the person's keys).
    Accepted,
    /// The port wrote the bytes, or the write's error.
    Written,
}

struct PortFrame {
    kind: MessageKind,
    bytes: Vec<u8>,
    /// The end of this frame's wait for a lost connection to come back: `HOST_INPUT_RECONNECT_WAIT` after the port
    /// took it, as the old path's write waited from its call.
    reconnect_by: Instant,
    /// [`InputReply::Written`] waiter; drops with frame.
    waiter: Option<FrameWaiter>,
    /// Viewer-size frame ([`PortOrder::enqueue_after_pending`]); a newer one
    /// replaces it while last.
    control: bool,
}

impl PortFrame {
    /// Cost against [`INPUT_PORT_BYTE_CAPACITY`].
    fn cost(&self) -> usize {
        self.bytes.len().saturating_add(PORT_FRAME_COST)
    }
}

#[derive(Default)]
struct PortState {
    frames: VecDeque<PortFrame>,
    queued_bytes: usize,
    writer_running: bool,
    closed: bool,
    /// A direct writer waits until `finished` reaches `accepted` as read
    /// ([`PortOrder::barrier`], S1.6b).
    accepted: u64,
    finished: u64,
    /// Awaiting reconnect; barriers skip it: their caller may hold the install's runtime lock.
    reconnecting: bool,
    /// Bumped by [`InputPort::route_changed`] / [`InputPort::reconnect_ended`].
    route_epoch: u64,
    /// Tests: the writer waits here before it writes each frame.
    #[cfg(test)]
    paused: Option<std::sync::mpsc::Receiver<()>>,
    /// Tests: wait overrides.
    #[cfg(test)]
    reply_wait: Option<Duration>,
    #[cfg(test)]
    reconnect_wait: Option<Duration>,
    /// Tests: panic after taking a frame.
    #[cfg(test)]
    panic_after_take: bool,
    /// Tests: no inline write ([`InputPort::queue_every_write_for_test`]).
    #[cfg(all(test, unix))]
    inline_off: bool,
    /// Tests (macOS): writer QoS at its last take.
    #[cfg(all(test, target_os = "macos"))]
    writer_qos: Option<u32>,
}

#[derive(Default)]
struct PortShared {
    state: Mutex<PortState>,
    changed: Condvar,
    /// `finished` moved, reconnect wait, or close.
    finished_changed: Condvar,
}

impl PortShared {
    fn route_epoch(&self) -> u64 {
        self.state.lock().unwrap_or_else(PoisonError::into_inner).route_epoch
    }
}

/// Port order for other writers of the host connection (DESIGN 2.6.1, S1.6b):
/// a frame issued after a key the port took reaches the host after it.
#[derive(Clone)]
pub(crate) struct PortOrder(Arc<PortShared>);

impl PortOrder {
    /// Queues size frame `kind` (`ViewerSize`, `ReleaseViewer`) behind the port's frames; false if
    /// none or closed (caller writes directly). Never waits, so a size sent under the sizing lock never
    /// waits on the port (#35082 review 1, item 4). A newer size replaces a still-last queued one: no
    /// pile-up behind a stalled port.
    ///
    /// Also queues during a reconnect wait (#35375 review): a direct write would hit the lost
    /// connection, leaving a stale queued size last on the new host. Unlike the barrier, this never
    /// waits, so the install's lock is no issue.
    pub(crate) fn enqueue_after_pending(&self, kind: MessageKind, bytes: &[u8]) -> bool {
        let mut state = self.0.state.lock().unwrap_or_else(PoisonError::into_inner);
        // Frames pending: the writer runs (maybe awaiting reconnect).
        if state.closed || state.finished >= state.accepted {
            return false;
        }
        if let Some(last) = state.frames.back_mut().filter(|frame| frame.control) {
            let before = last.cost();
            last.kind = kind;
            last.bytes = bytes.to_vec();
            let after = last.cost();
            state.queued_bytes = state.queued_bytes.saturating_sub(before).saturating_add(after);
            return true;
        }
        let reconnect_by =
            Instant::now().checked_add(reconnect_wait(&state)).unwrap_or_else(Instant::now);
        let frame =
            PortFrame { kind, bytes: bytes.to_vec(), reconnect_by, waiter: None, control: true };
        // Uncapped: one tiny control frame per run.
        state.queued_bytes = state.queued_bytes.saturating_add(frame.cost());
        state.accepted = state.accepted.saturating_add(1);
        state.frames.push_back(frame);
        drop(state);
        self.0.changed.notify_one();
        true
    }

    /// Waits for frames taken before the call, until `deadline`; returns at once on
    /// reconnect wait or close.
    pub(crate) fn barrier(&self, deadline: Instant) {
        let mut state = self.0.state.lock().unwrap_or_else(PoisonError::into_inner);
        let target = state.accepted;
        while state.finished < target && !state.reconnecting && !state.closed {
            let now = Instant::now();
            if now >= deadline {
                return;
            }
            state = self
                .0
                .finished_changed
                .wait_timeout(state, deadline.saturating_duration_since(now))
                .unwrap_or_else(PoisonError::into_inner)
                .0;
        }
    }
}

/// One terminal's port; closed on drop.
#[derive(Default)]
pub(crate) struct InputPort {
    shared: Arc<PortShared>,
}

impl Drop for InputPort {
    fn drop(&mut self) {
        self.shared.state.lock().unwrap_or_else(PoisonError::into_inner).closed = true;
        self.shared.changed.notify_all();
        self.shared.finished_changed.notify_all();
    }
}

impl InputPort {
    /// Returns at once ([`InputReply::Accepted`]): written inline when idle
    /// (`try_write_now`), else by the writer thread in order.
    pub(crate) fn enqueue(
        &self,
        terminal: &Arc<PtyTerminalRuntime>,
        kind: MessageKind,
        bytes: &[u8],
    ) -> Result<(), InputRefused> {
        self.enqueue_frame(terminal, kind, bytes, None)
    }

    /// Waits up to [`Self::reply_wait`] for [`InputReply::Written`].
    /// Timeout before take: cancelled, never written; mid-write: result or [`InputMayBeWritten`].
    pub(crate) fn write(
        &self,
        terminal: &Arc<PtyTerminalRuntime>,
        kind: MessageKind,
        bytes: &[u8],
    ) -> std::io::Result<()> {
        let (done, written) = std::sync::mpsc::sync_channel(1);
        let state = Arc::new(AtomicU8::new(FRAME_QUEUED));
        let waiter = FrameWaiter { done, state: Arc::clone(&state) };
        self.enqueue_frame(terminal, kind, bytes, Some(waiter))?;
        match written.recv_timeout(self.reply_wait()) {
            Ok(result) => result,
            // Writer gone; a taken frame may be partial.
            Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => {
                if state.load(Ordering::Acquire) == FRAME_TAKEN {
                    Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, InputMayBeWritten))
                } else {
                    Err(std::io::Error::new(
                        std::io::ErrorKind::BrokenPipe,
                        "the terminal's input port stopped before it wrote the input",
                    ))
                }
            }
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
                if state
                    .compare_exchange(
                        FRAME_QUEUED,
                        FRAME_CANCELLED,
                        Ordering::AcqRel,
                        Ordering::Acquire,
                    )
                    .is_ok()
                {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::TimedOut,
                        "terminal input not written: the terminal's input port did not reach it in time",
                    ));
                }
                written.try_recv().unwrap_or_else(|_| {
                    Err(std::io::Error::new(std::io::ErrorKind::TimedOut, InputMayBeWritten))
                })
            }
        }
    }

    /// New route published (runtime lock held): reconnect waits retry now; other
    /// writers' frames wait for the port again.
    pub(crate) fn route_changed(&self) {
        let mut state = self.shared.state.lock().unwrap_or_else(PoisonError::into_inner);
        state.route_epoch = state.route_epoch.wrapping_add(1);
        state.reconnecting = false;
        drop(state);
        self.shared.changed.notify_all();
    }

    /// No connection coming (reader ended, detached): a reconnect wait fails its
    /// frame now (#35082 review 2).
    pub(crate) fn reconnect_ended(&self) {
        let mut state = self.shared.state.lock().unwrap_or_else(PoisonError::into_inner);
        state.route_epoch = state.route_epoch.wrapping_add(1);
        state.reconnecting = false;
        drop(state);
        self.shared.changed.notify_all();
    }

    fn enqueue_frame(
        &self,
        terminal: &Arc<PtyTerminalRuntime>,
        kind: MessageKind,
        bytes: &[u8],
        waiter: Option<FrameWaiter>,
    ) -> Result<(), InputRefused> {
        if bytes.len() > MAX_FRAME_PAYLOAD {
            return Err(InputRefused::TooLarge);
        }
        // Idle-port key: write inline (#35413 A/B).
        #[cfg(unix)]
        if waiter.is_none() && self.try_write_now(terminal, kind, bytes) {
            return Ok(());
        }
        // Copy unlocked so other writes don't wait.
        let bytes = bytes.to_vec();
        let mut state = self.shared.state.lock().unwrap_or_else(PoisonError::into_inner);
        let reconnect_by =
            Instant::now().checked_add(reconnect_wait(&state)).unwrap_or_else(Instant::now);
        let frame = PortFrame { kind, bytes, reconnect_by, waiter, control: false };
        let Some(total) = state
            .queued_bytes
            .checked_add(frame.cost())
            .filter(|total| *total <= INPUT_PORT_BYTE_CAPACITY)
        else {
            return Err(InputRefused::Busy);
        };
        if !state.writer_running {
            let shared = Arc::clone(&self.shared);
            let terminal = Arc::downgrade(terminal);
            std::thread::Builder::new()
                // At most 15 bytes: the length Linux keeps.
                .name("term-input-port".into())
                .stack_size(INPUT_PORT_STACK_BYTES)
                .spawn(move || run_writer(&shared, &terminal))
                .map_err(InputRefused::NoWriter)?;
            state.writer_running = true;
        }
        state.queued_bytes = total;
        state.accepted = state.accepted.saturating_add(1);
        state.frames.push_back(frame);
        drop(state);
        self.shared.changed.notify_one();
        Ok(())
    }

    /// Writes a key to an idle port inline (#35413 A/B: the writer hand-off cost +0.17 ms p95,
    /// +0.53 ms p99 under L6 load). Only if the port holds or writes no frame, no reconnect wait
    /// runs, and [`HostInputRoute::try_send_now`] sends it whole now; under the port lock, so later
    /// frames follow it. False leaves it to the port.
    #[cfg(unix)]
    fn try_write_now(
        &self,
        terminal: &Arc<PtyTerminalRuntime>,
        kind: MessageKind,
        bytes: &[u8],
    ) -> bool {
        if bytes.len() > crate::terminal_host_runtime::INLINE_FRAME_MAX {
            return false;
        }
        let mut state = self.shared.state.lock().unwrap_or_else(PoisonError::into_inner);
        if state.closed || state.reconnecting || state.finished < state.accepted {
            return false;
        }
        #[cfg(test)]
        if state.inline_off {
            return false;
        }
        let route = terminal.input_route.load();
        let Some(InputRoute::Hosted(route)) = route.as_deref() else { return false };
        if !route.try_send_now(kind, bytes) {
            return false;
        }
        // Taken and finished at once (port was idle).
        state.accepted = state.accepted.saturating_add(1);
        state.finished = state.finished.saturating_add(1);
        true
    }

    /// Tests: no inline write (for writer order, reconnect, QoS tests).
    #[cfg(all(test, unix))]
    pub(crate) fn queue_every_write_for_test(&self) {
        self.shared.state.lock().unwrap_or_else(PoisonError::into_inner).inline_off = true;
    }

    /// The port's order for the other writers of the terminal's host connection.
    pub(crate) fn order(&self) -> PortOrder {
        PortOrder(Arc::clone(&self.shared))
    }

    /// Tests: each write awaits a sent message.
    #[cfg(test)]
    pub(crate) fn pause_writes_for_test(&self) -> std::sync::mpsc::Sender<()> {
        let (resume, paused) = std::sync::mpsc::channel();
        self.shared.state.lock().unwrap_or_else(PoisonError::into_inner).paused = Some(paused);
        resume
    }

    /// Default: [`INPUT_WRITE_REPLY_WAIT`].
    pub(crate) fn reply_wait(&self) -> Duration {
        #[cfg(test)]
        if let Some(wait) =
            self.shared.state.lock().unwrap_or_else(PoisonError::into_inner).reply_wait
        {
            return wait;
        }
        INPUT_WRITE_REPLY_WAIT
    }

    /// Tests: [`Self::reply_wait`] for this port.
    #[cfg(test)]
    pub(crate) fn set_reply_wait_for_test(&self, wait: Duration) {
        self.shared.state.lock().unwrap_or_else(PoisonError::into_inner).reply_wait = Some(wait);
    }

    /// Tests: the reconnect wait ([`HOST_INPUT_RECONNECT_WAIT`]) for this port.
    #[cfg(test)]
    pub(crate) fn set_reconnect_wait_for_test(&self, wait: Duration) {
        self.shared.state.lock().unwrap_or_else(PoisonError::into_inner).reconnect_wait =
            Some(wait);
    }

    /// Tests (macOS): the writer thread's QoS class when it last took a frame.
    #[cfg(all(test, target_os = "macos"))]
    pub(crate) fn writer_qos_for_test(&self) -> Option<u32> {
        self.shared.state.lock().unwrap_or_else(PoisonError::into_inner).writer_qos
    }

    /// Tests: the writer panics after it takes its next frame.
    #[cfg(test)]
    pub(crate) fn panic_after_take_for_test(&self) {
        self.shared.state.lock().unwrap_or_else(PoisonError::into_inner).panic_after_take = true;
    }

    /// Tests: whether the writer waits for a reconnect now.
    #[cfg(test)]
    pub(crate) fn reconnecting_for_test(&self) -> bool {
        self.shared.state.lock().unwrap_or_else(PoisonError::into_inner).reconnecting
    }

    /// Tests: the frames the port took so far.
    #[cfg(test)]
    pub(crate) fn accepted_for_test(&self) -> u64 {
        self.shared.state.lock().unwrap_or_else(PoisonError::into_inner).accepted
    }

    /// Tests: the frames still queued (not yet taken by the writer).
    #[cfg(test)]
    pub(crate) fn queued_frames_for_test(&self) -> usize {
        self.shared.state.lock().unwrap_or_else(PoisonError::into_inner).frames.len()
    }

    /// Tests: idle, so a key may go inline.
    #[cfg(test)]
    pub(crate) fn idle_for_test(&self) -> bool {
        let state = self.shared.state.lock().unwrap_or_else(PoisonError::into_inner);
        state.frames.is_empty() && state.finished >= state.accepted
    }
}

/// [`HOST_INPUT_RECONNECT_WAIT`] unless a test set one. Takes the caller's guard:
/// relocking deadlocked `PortOrder::enqueue_after_pending` in tests.
fn reconnect_wait(state: &PortState) -> Duration {
    #[cfg(test)]
    if let Some(wait) = state.reconnect_wait {
        return wait;
    }
    let _ = state;
    HOST_INPUT_RECONNECT_WAIT
}

/// Frames finished: release waiting barriers.
fn finish_frames(shared: &PortShared, count: u64) {
    let mut state = shared.state.lock().unwrap_or_else(PoisonError::into_inner);
    state.finished = state.finished.saturating_add(count).min(state.accepted);
    drop(state);
    shared.finished_changed.notify_all();
}

/// Next frame; `None` on close or after [`INPUT_PORT_IDLE_EXIT`] idle (marked
/// stopped under the lock).
fn next_frame(shared: &PortShared) -> Option<PortFrame> {
    let mut state = shared.state.lock().unwrap_or_else(PoisonError::into_inner);
    let idle_until = Instant::now().checked_add(INPUT_PORT_IDLE_EXIT).unwrap_or_else(Instant::now);
    loop {
        if let Some(frame) = state.frames.pop_front() {
            state.queued_bytes = state.queued_bytes.saturating_sub(frame.cost());
            return Some(frame);
        }
        let now = Instant::now();
        if state.closed || now >= idle_until {
            state.writer_running = false;
            return None;
        }
        state = shared
            .changed
            .wait_timeout(state, idle_until.saturating_duration_since(now))
            .unwrap_or_else(PoisonError::into_inner)
            .0;
    }
}

/// On writer unwind, drops and logs the frames after the lost one (a paste without its
/// start) and marks the writer stopped so the next input starts one. Normal exits mark
/// in [`next_frame`].
struct WriterUnwind<'a>(&'a PortShared);

impl Drop for WriterUnwind<'_> {
    fn drop(&mut self) {
        if !std::thread::panicking() {
            return;
        }
        let mut state = self.0.state.lock().unwrap_or_else(PoisonError::into_inner);
        let dropped = state.frames.len();
        state.frames.clear();
        state.queued_bytes = 0;
        state.writer_running = false;
        // Dropped frames and the one it lost are finished: no barrier waits for them.
        state.finished = state.accepted;
        state.reconnecting = false;
        drop(state);
        self.0.finished_changed.notify_all();
        eprintln!(
            "cmux-tui: terminal input port writer stopped by a panic; {dropped} queued writes dropped"
        );
    }
}

fn run_writer(shared: &PortShared, terminal: &Weak<PtyTerminalRuntime>) {
    let _unwind = WriterUnwind(shared);
    while let Some(frame) = next_frame(shared) {
        // Waiter gave up (answered not written): skip.
        if frame.waiter.as_ref().is_some_and(|waiter| !waiter.take()) {
            finish_frames(shared, 1);
            continue;
        }
        // A person's key: run at user-interactive QoS like the connection threads
        // (server/input_qos.rs, thread_qos.rs; DESIGN 2.6.1); under full CPU a default-QoS
        // writer delayed keys. Automation-only ports stay default.
        if frame.waiter.is_none() && !frame.control {
            crate::thread_qos::raise_this_thread();
        }
        #[cfg(test)]
        {
            let paused = shared.state.lock().unwrap_or_else(PoisonError::into_inner).paused.take();
            if let Some(paused) = paused {
                let _ = paused.recv();
                shared.state.lock().unwrap_or_else(PoisonError::into_inner).paused = Some(paused);
            }
            #[cfg(target_os = "macos")]
            {
                shared.state.lock().unwrap_or_else(PoisonError::into_inner).writer_qos =
                    Some(crate::thread_qos::current_thread_qos());
            }
            let lost = std::mem::take(
                &mut shared.state.lock().unwrap_or_else(PoisonError::into_inner).panic_after_take,
            );
            // crash-allow: test-only panic, a writer lost after it took its frame.
            assert!(!lost, "test: the input port's writer is lost after it took its frame");
        }
        // The terminal is gone: its port closed, and nothing is left to write to.
        let Some(runtime) = terminal.upgrade() else {
            finish_frames(shared, 1);
            return;
        };
        let written = write_with_reconnect(shared, &runtime, &frame);
        finish_frames(shared, 1);
        match (written, frame.waiter) {
            // The waiting writer answers its request with the result.
            (written, Some(waiter)) => {
                let _ = waiter.done.send(written);
            }
            (Err(error), None) if frame.control => {
                eprintln!("cmux-tui: terminal host {:?} frame not written: {error}", frame.kind);
            }
            (Err(error), None) => eprintln!(
                "cmux-tui: terminal input not written ({} bytes, already accepted): {error}",
                frame.bytes.len()
            ),
            (Ok(()), None) => {}
        }
    }
}

/// Waits until the epoch passes `observed` ([`InputPort::route_changed`],
/// [`InputPort::reconnect_ended`]), close or `deadline`; true if it moved.
/// Meanwhile barriers skip the writer.
fn wait_for_route(shared: &PortShared, observed: u64, deadline: Instant) -> bool {
    let mut state = shared.state.lock().unwrap_or_else(PoisonError::into_inner);
    if state.route_epoch != observed {
        return true;
    }
    if state.closed || Instant::now() >= deadline {
        return false;
    }
    state.reconnecting = true;
    shared.finished_changed.notify_all();
    let published = loop {
        if state.route_epoch != observed {
            break true;
        }
        let now = Instant::now();
        if state.closed || now >= deadline {
            break false;
        }
        state = shared
            .changed
            .wait_timeout(state, deadline.saturating_duration_since(now))
            .unwrap_or_else(PoisonError::into_inner)
            .0;
    };
    state.reconnecting = false;
    published
}

/// `Surface::send_hosted_input`'s rule, lock-free via the published route;
/// reconnect waits end at `PortFrame::reconnect_by`.
fn write_with_reconnect(
    shared: &PortShared,
    runtime: &PtyTerminalRuntime,
    frame: &PortFrame,
) -> std::io::Result<()> {
    let mut first_error = None;
    loop {
        // Epoch first: `PtyTerminalRuntime::replace_runtime` stores route then epoch,
        // so none is missed.
        let observed = shared.route_epoch();
        let route = runtime.input_route.load_full();
        let sent = match route.as_deref() {
            Some(InputRoute::Hosted(route)) => route.send(frame.kind, &frame.bytes),
            // Exited: drop input; keep earlier error.
            Some(InputRoute::Exited) => return first_error.map_or(Ok(()), Err),
            Some(InputRoute::Failed) => {
                return Err(first_error.unwrap_or_else(|| {
                    std::io::Error::new(
                        std::io::ErrorKind::NotConnected,
                        "the terminal's host connection failed; input not written",
                    )
                }));
            }
            None => {
                return Err(first_error.unwrap_or_else(|| {
                    std::io::Error::new(
                        std::io::ErrorKind::NotConnected,
                        "terminal has no host connection for its input port",
                    )
                }));
            }
        };
        let error = match sent {
            Ok(()) => return Ok(()),
            Err(error) if super::input::host_connection_lost(&error) => error,
            Err(error) => return Err(error),
        };
        let error = first_error.take().unwrap_or(error);
        let state = TerminalHostConnectionState::from_u8(
            runtime.host_connection_state.load(Ordering::Acquire),
        );
        if matches!(
            state,
            TerminalHostConnectionState::Failed | TerminalHostConnectionState::Exited
        ) || runtime.reader_completion.is_complete()
            || runtime.owner_detaching.load(Ordering::Acquire)
            || !wait_for_route(shared, observed, frame.reconnect_by)
        {
            return Err(error);
        }
        first_error = Some(error);
    }
}
