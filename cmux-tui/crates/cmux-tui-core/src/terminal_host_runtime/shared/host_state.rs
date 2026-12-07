//! Host-side state of the terminal-host runtime that does not touch the OS
//! (cx-ko2e table A): host timeouts and limits, PTY geometry, the
//! kitty-graphics ceiling check, viewer-size arbitration, the exit
//! publication claim, per-client output taps (`HostTap`, over the
//! `sys::HostStream` seam), the smart-renderer raw stream and the parser
//! command queue with its byte budget. `HostShared` follows once its OS
//! fields sit behind seams.

use crate::panic_free::RecoverPoison;
use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::mpsc::{Sender, SyncSender};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use cmux_pty::PtySize;
use ghostty_vt::Terminal;

use super::super::sys::HostStream;
use super::super::*;
use super::codec::encode_hex;

/// How long an explicit Terminate (closing a terminal tab) gives the
/// terminal's programs to exit after SIGHUP before it sends SIGTERM. Long
/// enough for an editor to write its swap file or an agent to flush its
/// transcript, short enough that a closed tab's processes do not linger.
const HOST_HANGUP_GRACE_MS: u64 = 2_000;
pub(crate) const HOST_HANGUP_GRACE: Duration = Duration::from_millis(HOST_HANGUP_GRACE_MS);
/// How long programs that outlived SIGHUP get after SIGTERM before SIGKILL.
const HOST_SIGTERM_GRACE_MS: u64 = 1_000;
pub(crate) const HOST_SIGTERM_GRACE: Duration = Duration::from_millis(HOST_SIGTERM_GRACE_MS);
// Match the remote PTY bridge's bounded outstanding-write precedent.
// This protects the local control-response waiter table from an unbounded
// burst of durable API input without serializing every receipt.
pub(crate) const MAX_PENDING_INPUT_ACKS: usize = 256;
// Keep the total outstanding receipted payload bounded too. Using the
// existing frame-payload ceiling preserves admission for one maximum-sized
// legal Input while preventing 256 such frames from accumulating.
pub(crate) const MAX_PENDING_INPUT_ACK_BYTES: usize = MAX_FRAME_PAYLOAD;
const HOST_KILL_WAIT_MS: u64 = 2_000;
pub(crate) const HOST_KILL_WAIT: Duration = Duration::from_millis(HOST_KILL_WAIT_MS);
const HOST_PTY_DRAIN_GRACE_MS: u64 = 250;
pub(crate) const HOST_PTY_DRAIN_GRACE: Duration = Duration::from_millis(HOST_PTY_DRAIN_GRACE_MS);
const HOST_FORCED_DRAIN_WINDOW_MS: u64 = 100;
pub(crate) const HOST_FORCED_DRAIN_WINDOW: Duration =
    Duration::from_millis(HOST_FORCED_DRAIN_WINDOW_MS);
/// The longest a host's Terminate sequence can take (`terminate_and_wait`):
/// the SIGHUP and SIGTERM graces, the session and child waits after SIGKILL,
/// and the PTY drain windows.
const HOST_TERMINATE_BOUND_MS: u64 = HOST_HANGUP_GRACE_MS
    + HOST_SIGTERM_GRACE_MS
    + 2 * HOST_KILL_WAIT_MS
    + HOST_PTY_DRAIN_GRACE_MS
    + 2 * HOST_FORCED_DRAIN_WINDOW_MS;
/// How long an owner waits for a host it asked to end: the host's whole
/// Terminate sequence plus slack for its exit receipt.
pub(crate) const HOST_TERMINATE_WAIT: Duration =
    Duration::from_millis(HOST_TERMINATE_BOUND_MS + 2_000);
pub(crate) const HOST_LAUNCH_ROLLBACK_WAIT: Duration = HOST_TERMINATE_WAIT;
pub(crate) const HOST_LAUNCH_OWNER_TIMEOUT: Duration = Duration::from_secs(5);
/// How long a host serves no client before it ends its terminal, in the
/// builds that have an orphan grace at all (cx-hostorphan, cx-t2sqm D1).
///
/// Normal installs (NIGHTLY, release, RC, a standalone release cmux-tui)
/// have NO orphan grace: a terminal lives until the user closes it, so
/// quitting or updating cmux never ends it (Lawrence 2026-10-14). Tagged DEV
/// and staging builds and debug builds (tests, local runs) give their hosts
/// this grace, so throwaway builds do not leave PTYs allocated for days. The
/// daemon decides ([`set_dev_host_orphan_grace`]) and passes the grace to
/// the hosts it spawns in [`HOST_ORPHAN_GRACE_ENV`]; a host reads only that.
pub(crate) const DEV_HOST_ORPHAN_GRACE: Duration = Duration::from_secs(10 * 60);
/// The orphan grace of a host in whole seconds (at least 1). Unset: no
/// orphan grace. An explicit value in the daemon's environment wins over the
/// daemon's build policy and reaches every host it spawns; tests use a short
/// grace.
pub(crate) const HOST_ORPHAN_GRACE_ENV: &str = "CMUX_TUI_HOST_ORPHAN_GRACE_SECS";

/// The longest accepted override (30 days), so the deadline math cannot
/// overflow `Instant`.
const HOST_ORPHAN_GRACE_MAX_SECS: u64 = 30 * 24 * 60 * 60;

/// Whether this daemon gives the hosts it spawns [`DEV_HOST_ORPHAN_GRACE`].
/// Debug builds default to yes until the daemon's build policy is installed.
static DEV_ORPHAN_GRACE: AtomicBool = AtomicBool::new(cfg!(debug_assertions));

/// The daemon's build policy, set once at daemon start before any host is
/// spawned: `true` for tagged DEV and staging builds and debug builds,
/// `false` for normal installs.
pub fn set_dev_host_orphan_grace(enabled: bool) {
    DEV_ORPHAN_GRACE.store(enabled, Ordering::Release);
}

/// The variable a spawned host gets, if any: none when the daemon's own
/// environment already sets it (the host inherits that value) or when the
/// daemon's build has no orphan grace.
pub(crate) fn host_orphan_env() -> Option<(&'static str, String)> {
    if std::env::var_os(HOST_ORPHAN_GRACE_ENV).is_some()
        || !DEV_ORPHAN_GRACE.load(Ordering::Acquire)
    {
        return None;
    }
    Some((HOST_ORPHAN_GRACE_ENV, DEV_HOST_ORPHAN_GRACE.as_secs().to_string()))
}

/// The orphan grace the terminal processes this daemon starts get: an
/// explicit [`HOST_ORPHAN_GRACE_ENV`] in its environment, else
/// [`DEV_HOST_ORPHAN_GRACE`] in builds with one, else none. The holder gets
/// it too (`cmux_holder::ORPHAN_GRACE_ENV`), so holder terminals end after
/// the same grace as hosted ones.
#[cfg(unix)]
pub(crate) fn spawned_orphan_grace() -> Option<Duration> {
    if std::env::var_os(HOST_ORPHAN_GRACE_ENV).is_some() {
        return read_host_orphan_grace();
    }
    DEV_ORPHAN_GRACE.load(Ordering::Acquire).then_some(DEV_HOST_ORPHAN_GRACE)
}

/// A `SIGTERM` ends a host only after this long with no client stream, so a
/// daemon's reconnect gap (resync, lost connection) is not an orphan.
pub(crate) const HOST_SIGTERM_ORPHAN_MIN: Duration = Duration::from_secs(2);

/// The orphan grace of this host process; `None`: the host never ends its
/// terminal for lack of a client. Read once: a Unix host reads it as its
/// first step and removes the variable, so its shell (and any daemon started
/// in that shell) never inherits a DEV build's grace.
pub(crate) fn host_orphan_grace() -> Option<Duration> {
    static GRACE: std::sync::OnceLock<Option<Duration>> = std::sync::OnceLock::new();
    *GRACE.get_or_init(read_host_orphan_grace)
}

fn read_host_orphan_grace() -> Option<Duration> {
    std::env::var(HOST_ORPHAN_GRACE_ENV)
        .ok()
        .and_then(|value| value.trim().parse::<u64>().ok())
        .filter(|seconds| *seconds > 0)
        .map(|seconds| Duration::from_secs(seconds.min(HOST_ORPHAN_GRACE_MAX_SECS)))
}

/// Since when this host process (one terminal per process) has had no
/// client stream, as the accept loop last saw it.
static ORPHAN_SINCE: Mutex<Option<OrphanSince>> = Mutex::new(None);
/// The host ended its terminal because its owner was gone: its exit record
/// says [`crate::terminal_end::EXIT_OWNER_GONE`].
static OWNER_GONE: AtomicBool = AtomicBool::new(false);

pub(crate) fn set_orphan_since(since: Option<OrphanSince>) {
    *ORPHAN_SINCE.lock().recover_poison() = since;
}

/// No client stream for at least `min`.
pub(crate) fn orphaned_for(min: Duration) -> bool {
    ORPHAN_SINCE.lock().recover_poison().is_some_and(|since| since.elapsed() >= min)
}

/// When an orphan wait began, by two clocks. `Instant` is the awake clock on
/// a Mac (`CLOCK_UPTIME_RAW`): it stops while the Mac sleeps, so a laptop
/// that sleeps every night took weeks to count [`ABANDONED_HOST_GRACE`],
/// and abandoned hosts 8 to 11 days old were still running on Leo's Mac
/// (cmuxterm-hq#8377, 2026-11-21). The wall clock counts sleep; a wall clock
/// set back counts nothing, and the awake time still does.
#[derive(Debug, Clone, Copy)]
pub(crate) struct OrphanSince {
    awake: Instant,
    wall: std::time::SystemTime,
}

impl OrphanSince {
    pub(crate) fn now() -> Self {
        Self { awake: Instant::now(), wall: std::time::SystemTime::now() }
    }

    /// The longer of the awake and the wall time since the wait began.
    pub(crate) fn elapsed(&self) -> Duration {
        self.elapsed_at(Instant::now(), std::time::SystemTime::now())
    }

    pub(crate) fn elapsed_at(&self, awake: Instant, wall: std::time::SystemTime) -> Duration {
        let awake = awake.saturating_duration_since(self.awake);
        awake.max(wall.duration_since(self.wall).unwrap_or_default())
    }
}

/// The longest one orphan wait blocks: a sleep the awake clock never counts
/// is seen by the wall clock within this long of waking.
pub(crate) const ORPHAN_RECHECK: Duration = Duration::from_secs(60 * 60);

/// Record that the terminal is ended because the owner is gone.
pub(crate) fn mark_owner_gone() {
    OWNER_GONE.store(true, Ordering::Release);
}

/// The host's discovery record directory was removed (#36625): no daemon
/// can discover or adopt it again, so it ends its terminal once it has had
/// no client for [`RECORD_ROOT_REMOVED_ORPHAN_GRACE`], in every build.
static RECORD_ROOT_REMOVED: AtomicBool = AtomicBool::new(false);

/// How long a host whose record directory is gone waits with no client
/// before it ends its terminal: a live daemon's reconnect gap, not a timer
/// on a terminal anyone can still reach.
pub(crate) const RECORD_ROOT_REMOVED_ORPHAN_GRACE: Duration = Duration::from_secs(5);

pub(crate) fn mark_record_root_removed() {
    RECORD_ROOT_REMOVED.store(true, Ordering::Release);
}

pub(crate) fn record_root_removed() -> bool {
    RECORD_ROOT_REMOVED.load(Ordering::Acquire)
}

/// How long a host serves no client before it ends its terminal in every
/// build, normal installs included: no cmux has shown the terminal for a
/// week, so no daemon will adopt it again (a renamed tag's or a deleted
/// build's record directory). A running daemon keeps a stream to every host
/// it adopted. The holder's `cmux_holder::ABANDONED_GRACE` is the same week;
/// the holder builds only on Unix, so this host-side copy stands on its own.
/// Leo, 2026-11-09, on 35 terminal processes, some weeks old: "well those
/// need to get auto cleaned up...".
pub(crate) const ABANDONED_HOST_GRACE: Duration = Duration::from_secs(7 * 24 * 60 * 60);

/// Whether a stray `SIGTERM` may end an orphaned host: only in a build with
/// an orphan grace of its own, or once its record directory is gone. A
/// normal install's host survives it (cx-t2sqm.17), whatever its
/// [`ABANDONED_HOST_GRACE`].
pub(crate) fn sigterm_ends_orphan() -> bool {
    host_orphan_grace().is_some() || record_root_removed()
}

/// The orphan grace in force now: the build's grace, else
/// [`ABANDONED_HOST_GRACE`], shortened to
/// [`RECORD_ROOT_REMOVED_ORPHAN_GRACE`] once the record directory is gone.
pub(crate) fn effective_orphan_grace() -> Duration {
    orphan_grace_in_force(host_orphan_grace(), record_root_removed())
}

fn orphan_grace_in_force(build_grace: Option<Duration>, root_removed: bool) -> Duration {
    let grace = build_grace.map_or(ABANDONED_HOST_GRACE, |grace| grace.min(ABANDONED_HOST_GRACE));
    if root_removed { grace.min(RECORD_ROOT_REMOVED_ORPHAN_GRACE) } else { grace }
}

/// The exit to persist and publish: an owner-gone end is a host loss.
pub(crate) fn owner_gone_exit(exit: TerminalExit) -> TerminalExit {
    if OWNER_GONE.load(Ordering::Acquire) {
        TerminalExit::unknown(crate::terminal_end::EXIT_OWNER_GONE)
    } else {
        exit
    }
}
pub(crate) const HOST_CLIENT_WRITE_TIMEOUT: Duration = Duration::from_secs(2);
pub(crate) const HOST_HANDSHAKE_TRANSIENT_RETRIES: usize = 1;
pub(crate) const HOST_EXIT_PERSIST_RETRY_MIN: Duration = Duration::from_millis(100);
pub(crate) const HOST_EXIT_PERSIST_RETRY_MAX: Duration = Duration::from_secs(5);
pub(crate) const HOST_EXIT_PERSIST_REPORT_INTERVAL: Duration = Duration::from_secs(60);

/// The winsize for a grid. The pixel fields saturate at `u16::MAX` so a
/// grid the size clamp accepts never fails on `ws_xpixel`/`ws_ypixel`.
pub(crate) fn pty_size(cols: u16, rows: u16, cell_pixels: (u16, u16)) -> PtySize {
    let pixel_width = cols.saturating_mul(cell_pixels.0);
    let pixel_height = rows.saturating_mul(cell_pixels.1);
    PtySize { rows, cols, pixel_width, pixel_height }
}

pub(crate) fn kitty_graphics_limits_within(
    candidate: KittyGraphicsLimits,
    ceiling: KittyGraphicsLimits,
) -> bool {
    candidate.image_bytes <= ceiling.image_bytes
        && candidate.inflight_bytes <= ceiling.inflight_bytes
        && candidate.images <= ceiling.images
        && candidate.placements <= ceiling.placements
}

pub(crate) fn input_request_is_supported(selected_version: u16, request_id: u64) -> bool {
    request_id == 0 || selected_version >= INPUT_ACK_PROTOCOL_VERSION
}

pub(crate) fn persist_and_claim_host_exit_after_drain(
    child_exited: &Mutex<Option<TerminalExit>>,
    pty_drained: &AtomicBool,
    exit_published: &AtomicBool,
    persist: impl FnOnce(&TerminalExit) -> anyhow::Result<()>,
) -> anyhow::Result<Option<TerminalExit>> {
    if !pty_drained.load(Ordering::Acquire) {
        return Ok(None);
    }
    let Some(exit) = child_exited.lock().recover_poison().clone() else {
        return Ok(None);
    };
    if exit_published.load(Ordering::Acquire) {
        return Ok(None);
    }
    persist(&exit)?;
    Ok(exit_published
        .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
        .is_ok()
        .then_some(exit))
}

/// Viewer geometry reservations and the clients that negotiated
/// `FLAG_VIEWER_SIZE_PRIORITY` for the lifetime of their connection.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct ViewerSizes {
    pub(crate) sizes: HashMap<u64, (u16, u16)>,
    pub(crate) preferred: HashSet<u64>,
}

impl ViewerSizes {
    /// Per-dimension minimum over preferred sizes, or over every size when
    /// no preferred client currently reports one.
    pub(crate) fn desired(&self) -> Option<(u16, u16)> {
        let minimum =
            |left: (u16, u16), right: (u16, u16)| (left.0.min(right.0), left.1.min(right.1));
        self.sizes
            .iter()
            .filter_map(|(client, size)| self.preferred.contains(client).then_some(*size))
            .reduce(minimum)
            .or_else(|| self.sizes.values().copied().reduce(minimum))
    }

    /// ReleaseViewer drops the size but keeps priority for the connection.
    pub(crate) fn release(&mut self, client: u64) {
        self.sizes.remove(&client);
    }

    pub(crate) fn remove_client(&mut self, client: u64) {
        self.sizes.remove(&client);
        self.preferred.remove(&client);
    }
}

/// Keep viewer mutation, minimum reduction, and the resulting PTY resize
/// in one critical section. If the guard were released after reduction,
/// an older large resize could run after a newer small resize and leave
/// the host at a size that no longer matches its viewer set.
pub(crate) fn mutate_viewer_sizes(
    viewer_sizes: &Mutex<ViewerSizes>,
    mutation: impl FnOnce(&mut ViewerSizes),
    apply: impl FnOnce(Option<(u16, u16)>) -> anyhow::Result<()>,
) -> anyhow::Result<()> {
    let mut viewer_sizes = viewer_sizes.lock().recover_poison();
    let previous = viewer_sizes.clone();
    mutation(&mut viewer_sizes);
    if let Err(error) = apply(viewer_sizes.desired()) {
        *viewer_sizes = previous;
        return Err(error);
    }
    Ok(())
}

/// One client's queue of frames to write. A frame is shared (`Arc`): every
/// tap, the smart retention and the parser hold the one copy of a PTY chunk.
#[derive(Clone)]
pub(crate) struct HostTap {
    pub(crate) sender: Sender<Arc<Frame>>,
    pub(crate) queued_bytes: Arc<AtomicUsize>,
    pub(crate) queued_output_bytes: Arc<AtomicUsize>,
    pub(crate) shutdown: Arc<HostStream>,
    pub(crate) max_queued_bytes: usize,
    /// Set for the daemon's own mirror (the owner's smart admin
    /// connection): the PTY reader waits for room in this tap's output queue
    /// ([`SmartStreamState::wait_for_owner_room`]) instead of cutting it off
    /// 8 MiB behind. `None` for every other client, which keeps the cutoff.
    pub(crate) room: Option<Arc<TapRoom>>,
}

/// Wakes a PTY reader that waits for room in a backpressured tap: its
/// writer notifies after every write it releases.
#[derive(Default)]
pub(crate) struct TapRoom {
    pub(crate) lock: Mutex<()>,
    pub(crate) freed: Condvar,
}

/// The longest the PTY reader waits for the daemon's mirror to make room in
/// its 8 MiB output queue. A mirror that drains (about 100-140 MB/s under a
/// flood, 8 MiB in under 100 ms) never comes near it; one that stops for
/// longer is cut off and resyncs from a snapshot, as every client was before.
pub(crate) const OWNER_BACKPRESSURE_MAX_WAIT: Duration = Duration::from_secs(1);
/// One slice of that wait: a tap that left the map stops the wait within it.
const OWNER_BACKPRESSURE_SLICE: Duration = Duration::from_millis(5);

impl HostTap {
    pub(crate) fn new(
        sender: Sender<Arc<Frame>>,
        shutdown: Arc<HostStream>,
        max_queued_bytes: usize,
    ) -> Self {
        Self {
            sender,
            queued_bytes: Arc::new(AtomicUsize::new(0)),
            queued_output_bytes: Arc::new(AtomicUsize::new(0)),
            shutdown,
            max_queued_bytes,
            room: None,
        }
    }

    /// This tap backpressures the PTY reader instead of being cut off.
    pub(crate) fn with_backpressure(mut self) -> Self {
        self.room = Some(Arc::new(TapRoom::default()));
        self
    }

    /// True when `retained` more output bytes would not fit the output queue.
    fn output_full(&self, retained: usize) -> bool {
        self.queued_output_bytes.load(Ordering::Acquire).saturating_add(retained)
            > MAX_HOST_CLIENT_OUTPUT_QUEUED_BYTES
    }

    pub(crate) fn try_reserve(counter: &AtomicUsize, retained: usize, limit: usize) -> bool {
        let mut queued = counter.load(Ordering::Acquire);
        loop {
            let Some(next) = queued.checked_add(retained) else {
                return false;
            };
            if next > limit {
                return false;
            }
            match counter.compare_exchange_weak(queued, next, Ordering::AcqRel, Ordering::Acquire) {
                Ok(_) => return true,
                Err(actual) => queued = actual,
            }
        }
    }

    pub(crate) fn try_send(&self, frame: impl Into<Arc<Frame>>) -> bool {
        let frame = frame.into();
        let retained =
            crate::terminal_host_protocol::HEADER_LEN.saturating_add(frame.payload.len());
        if !Self::try_reserve(&self.queued_bytes, retained, self.max_queued_bytes) {
            self.close();
            return false;
        }
        let is_output = frame.kind == MessageKind::Output;
        if is_output
            && !Self::try_reserve(
                &self.queued_output_bytes,
                retained,
                MAX_HOST_CLIENT_OUTPUT_QUEUED_BYTES,
            )
        {
            self.queued_bytes.fetch_sub(retained, Ordering::AcqRel);
            self.close();
            return false;
        }
        // The byte reservations above are the queue's single admission
        // limit. The channel itself must not add a scheduler-sensitive
        // frame-count limit that disconnects a client while most of its
        // declared byte budget is still free.
        match self.sender.send(frame) {
            Ok(()) => true,
            Err(_) => {
                self.queued_bytes.fetch_sub(retained, Ordering::AcqRel);
                if is_output {
                    self.queued_output_bytes.fetch_sub(retained, Ordering::AcqRel);
                }
                self.close();
                false
            }
        }
    }

    pub(crate) fn release(&self, frame: &Frame) {
        let retained =
            crate::terminal_host_protocol::HEADER_LEN.saturating_add(frame.payload.len());
        self.queued_bytes.fetch_sub(retained, Ordering::AcqRel);
        if frame.kind == MessageKind::Output {
            self.queued_output_bytes.fetch_sub(retained, Ordering::AcqRel);
            if let Some(room) = &self.room {
                // Under the lock, so a reader between its check and its wait
                // cannot miss this wake.
                let _room = room.lock.lock().recover_poison();
                room.freed.notify_all();
            }
        }
    }

    pub(crate) fn close(&self) {
        let _ = self.shutdown.shutdown(std::net::Shutdown::Both);
    }

    pub(crate) fn close_and_wake_writer(&self) {
        self.close();
        // The receiver cannot observe channel disconnection while the
        // writer's local HostTap still owns a sender. Enqueue one private
        // sentinel so an input-side EOF always releases an otherwise-idle
        // writer. Socket shutdown releases a writer blocked in write_frame.
        let wake = Arc::new(Frame::new(MessageKind::ResyncRequired, Vec::new()));
        let retained = crate::terminal_host_protocol::HEADER_LEN;
        self.queued_bytes.fetch_add(retained, Ordering::AcqRel);
        if self.sender.send(wake).is_err() {
            self.queued_bytes.fetch_sub(retained, Ordering::AcqRel);
        }
    }

    pub(crate) fn wake_writer(&self) {
        // The source-ordered DetachAck is already queued. This private
        // sentinel closes the writer loop after it writes that receipt,
        // without shutting the socket before the receipt is drained.
        let wake = Arc::new(Frame::new(MessageKind::ResyncRequired, Vec::new()));
        let retained = crate::terminal_host_protocol::HEADER_LEN;
        self.queued_bytes.fetch_add(retained, Ordering::AcqRel);
        if self.sender.send(wake).is_err() {
            self.queued_bytes.fetch_sub(retained, Ordering::AcqRel);
        }
    }
}

/// Source-ordered raw terminal stream used only by negotiated smart
/// renderers. Its cursor is deliberately independent of the legacy
/// parser-ordered CMTH stream: publishing raw PTY bytes must not wait for
/// the authoritative Ghostty parser, while legacy renderers keep their
/// normalized Output + coupled Colors contract unchanged.
pub(crate) struct SmartStreamState {
    pub(crate) broadcast_lock: Mutex<()>,
    pub(crate) taps: Mutex<HashMap<u64, HostTap>>,
    pub(crate) source_cursor: AtomicU64,
    pub(crate) applied_cursor: AtomicU64,
    pub(crate) retained: Mutex<SmartRetention>,
    pub(crate) successor_hold: SuccessorHold,
}

/// The longest a host holds its PTY reader for a successor owner that has
/// not subscribed yet; past it the host reads on, as before the hold.
pub(crate) const SUCCESSOR_HOLD_MAX: Duration = Duration::from_secs(5);

/// Set by a daemon's `Detach` for a successor ([`DETACH_FOR_SUCCESSOR`]):
/// the PTY reader waits before publishing until the next owner mirror
/// subscribes, so the bytes between the old owner's fence and the new
/// owner's subscribe stay in the PTY and reach the new owner as output.
#[derive(Default)]
pub(crate) struct SuccessorHold {
    until: Mutex<Option<Instant>>,
    released: Condvar,
}

impl SuccessorHold {
    pub(crate) fn hold(&self) {
        *self.until.lock().recover_poison() = Some(Instant::now() + SUCCESSOR_HOLD_MAX);
    }

    pub(crate) fn release(&self) {
        if self.until.lock().recover_poison().take().is_some() {
            self.released.notify_all();
        }
    }

    pub(crate) fn is_held(&self) -> bool {
        let mut until = self.until.lock().recover_poison();
        match *until {
            Some(deadline) if Instant::now() < deadline => true,
            Some(_) => {
                *until = None;
                false
            }
            None => false,
        }
    }

    /// Block until released or the bound passes.
    pub(crate) fn wait(&self) {
        let mut until = self.until.lock().recover_poison();
        while let Some(deadline) = *until {
            let now = Instant::now();
            if now >= deadline {
                *until = None;
                break;
            }
            until = self.released.wait_timeout(until, deadline - now).recover_poison().0;
        }
    }
}

impl SmartStreamState {
    pub(crate) fn new() -> Self {
        Self {
            broadcast_lock: Mutex::new(()),
            taps: Mutex::new(HashMap::new()),
            source_cursor: AtomicU64::new(0),
            applied_cursor: AtomicU64::new(0),
            retained: Mutex::new(SmartRetention::default()),
            successor_hold: SuccessorHold::default(),
        }
    }

    /// Publish before parsing. The returned source cursor is marked
    /// applied only after the authoritative parser has consumed the same
    /// transition.
    pub(crate) fn publish(&self, frame: Frame) -> u64 {
        self.publish_shared(frame).0
    }

    /// [`Self::publish`], also returning the published frame: the retention,
    /// every tap and the caller share its one payload.
    pub(crate) fn publish_shared(&self, mut frame: Frame) -> (u64, Arc<Frame>) {
        let _broadcast = self.broadcast_lock.lock().recover_poison();
        let cursor = self.source_cursor.fetch_add(1, Ordering::AcqRel) + 1;
        frame.sequence = cursor;
        let frame = Arc::new(frame);
        self.retained.lock().recover_poison().push(frame.clone());
        self.taps.lock().recover_poison().retain(|_, tap| tap.try_send(frame.clone()));
        (cursor, frame)
    }

    /// Called by the PTY reader before it publishes `retained` bytes of
    /// Output, holding no lock: waits until every backpressured tap (the
    /// daemon's mirror) has room for them, so the reader drains the PTY at
    /// the mirror's pace instead of cutting the mirror off 8 MiB behind and
    /// losing the bytes in between. Each such tap then holds at most
    /// `MAX_HOST_CLIENT_OUTPUT_QUEUED_BYTES` of output, as before. The wait
    /// ends after [`OWNER_BACKPRESSURE_MAX_WAIT`]; the publish that follows
    /// then cuts the tap off as it does every other client. Only the PTY
    /// reader publishes Output, so the room it waited for is still there.
    pub(crate) fn wait_for_owner_room(&self, retained: usize) {
        self.wait_for_owner_room_until(retained, Instant::now() + OWNER_BACKPRESSURE_MAX_WAIT);
    }

    pub(crate) fn wait_for_owner_room_until(&self, retained: usize, deadline: Instant) {
        loop {
            let full = self.taps.lock().recover_poison().values().find_map(|tap| {
                tap.room
                    .as_ref()
                    .filter(|_| tap.output_full(retained))
                    .map(|room| (tap.clone(), room.clone()))
            });
            let Some((tap, room)) = full else { return };
            let now = Instant::now();
            if now >= deadline {
                return;
            }
            let slice = deadline.saturating_duration_since(now).min(OWNER_BACKPRESSURE_SLICE);
            let guard = room.lock.lock().recover_poison();
            if tap.output_full(retained) {
                let _ = room.freed.wait_timeout(guard, slice).recover_poison();
            }
        }
    }

    pub(crate) fn publish_after_targeted(
        &self,
        targeted: &HostTap,
        targeted_frame: Frame,
        mut frame: Frame,
    ) -> (u64, bool) {
        let _broadcast = self.broadcast_lock.lock().recover_poison();
        let targeted_queued = targeted.try_send(targeted_frame);
        let cursor = self.source_cursor.fetch_add(1, Ordering::AcqRel) + 1;
        frame.sequence = cursor;
        let frame = Arc::new(frame);
        self.retained.lock().recover_poison().push(frame.clone());
        self.taps.lock().recover_poison().retain(|_, tap| tap.try_send(frame.clone()));
        (cursor, targeted_queued)
    }

    pub(crate) fn mark_applied(&self, cursor: u64) {
        let prior = self.applied_cursor.fetch_max(cursor, Ordering::AcqRel);
        debug_assert!(prior <= cursor, "smart parser cursor moved backwards");
        // A subscriber replays only frames after the applied boundary (it
        // snapshots the rest), so applied frames are never read again: drop
        // them. Before, every host kept up to 8 MiB / 4096 frames of raw
        // output it had already parsed for its whole life.
        self.retained.lock().recover_poison().drop_through(cursor.max(prior));
    }

    pub(crate) fn close_failed_transition(&self, source_cursor: Option<u64>) {
        if source_cursor.is_none() {
            return;
        }
        let cursor = self.publish(Frame::new(MessageKind::ResyncRequired, Vec::new()));
        // The failed marker is closed by an explicit applied boundary.
        // New clients snapshot after it; connected clients restart the
        // handshake instead of waiting forever for an unapplied cursor.
        self.mark_applied(cursor);
    }

    /// Called while the terminal parser lock is held. It queues retained
    /// frames before inserting the tap, all under the source publication
    /// lock, so the caller may release its parser lock and perform socket
    /// writes without opening an attach race.
    pub(crate) fn subscribe(&self, client: u64, tap: HostTap) -> Result<u64, SmartReplayGap> {
        let _broadcast = self.broadcast_lock.lock().recover_poison();
        let boundary = self.applied_cursor.load(Ordering::Acquire);
        let backlog = self.retained.lock().recover_poison().after(boundary)?;
        for frame in backlog {
            if !tap.try_send(frame) {
                return Err(SmartReplayGap::SubscriberQueueOverflow { boundary });
            }
        }
        self.taps.lock().recover_poison().insert(client, tap);
        Ok(boundary)
    }

    pub(crate) fn remove(&self, client: u64) {
        self.taps.lock().recover_poison().remove(&client);
    }

    #[cfg(test)]
    pub(crate) fn is_empty(&self) -> bool {
        self.taps.lock().recover_poison().is_empty()
    }
}

#[derive(Default)]
pub(crate) struct SmartRetention {
    pub(crate) frames: VecDeque<Arc<Frame>>,
    pub(crate) bytes: usize,
    pub(crate) dropped_through: u64,
}

impl SmartRetention {
    pub(crate) fn push(&mut self, frame: Arc<Frame>) {
        let retained = retained_frame_bytes(&frame);
        self.bytes = self.bytes.saturating_add(retained);
        self.frames.push_back(frame);
        while self.bytes > MAX_SMART_RETAINED_BYTES || self.frames.len() > MAX_SMART_RETAINED_FRAMES
        {
            let Some(frame) = self.frames.pop_front() else { break };
            self.bytes = self.bytes.saturating_sub(retained_frame_bytes(&frame));
            self.dropped_through = frame.sequence;
        }
    }

    /// Drops the frames up to `cursor` (the applied boundary). A replay
    /// asked for from before it reports a retention gap, as for frames the
    /// bounds dropped, so a racing subscriber resnapshots instead of
    /// silently missing frames.
    pub(crate) fn drop_through(&mut self, cursor: u64) {
        while self.frames.front().is_some_and(|frame| frame.sequence <= cursor) {
            let Some(frame) = self.frames.pop_front() else { break };
            self.bytes = self.bytes.saturating_sub(retained_frame_bytes(&frame));
            self.dropped_through = self.dropped_through.max(frame.sequence);
        }
        if self.frames.is_empty() {
            self.frames.shrink_to(64);
        }
    }

    pub(crate) fn after(&self, cursor: u64) -> Result<Vec<Arc<Frame>>, SmartReplayGap> {
        if cursor < self.dropped_through {
            return Err(SmartReplayGap::Retention {
                requested_after: cursor,
                retained_after: self.dropped_through,
            });
        }
        Ok(self.frames.iter().filter(|frame| frame.sequence > cursor).cloned().collect())
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum SmartReplayGap {
    Retention { requested_after: u64, retained_after: u64 },
    SubscriberQueueOverflow { boundary: u64 },
}

impl SmartReplayGap {
    pub(crate) fn encode(self) -> Vec<u8> {
        let (requested_after, retained_after, reason) = match self {
            Self::Retention { requested_after, retained_after } => {
                (requested_after, retained_after, 0)
            }
            Self::SubscriberQueueOverflow { boundary } => (boundary, boundary, 1),
        };
        let mut payload = Vec::with_capacity(17);
        payload.extend_from_slice(&requested_after.to_le_bytes());
        payload.extend_from_slice(&retained_after.to_le_bytes());
        payload.push(reason);
        payload
    }
}

pub(crate) fn retained_frame_bytes(frame: &Frame) -> usize {
    crate::terminal_host_protocol::HEADER_LEN.saturating_add(frame.payload.len())
}

pub(crate) enum ParserCommand {
    Output {
        /// The published Output frame; the parser reads its payload.
        frame: Arc<Frame>,
        source_cursor: u64,
        accounted_bytes: usize,
    },
    /// Boxed, as ClearHistory: the bounded queue allocates every slot at the
    /// size of its largest command when the host starts, so a rare large
    /// command would make all 256 slots large (parser_queue_memory test).
    Resize(Box<ParserResize>),
    SetDefaults {
        colors: Box<DefaultColors>,
        source_cursor: u64,
        response: SyncSender<()>,
    },
    ClearHistory(Box<ParserClearHistory>),
    /// Answers one deferred clipboard read; `None` refuses it.
    ClipboardReadComplete {
        token: u64,
        text: Option<Vec<u8>>,
    },
    /// Answers once every earlier command is applied (metric_commits.rs).
    Barrier(SyncSender<()>),
    Drain,
}

pub(crate) struct ParserResize {
    pub(crate) cols: u16,
    pub(crate) rows: u16,
    pub(crate) cell_pixels: (u16, u16),
    pub(crate) source_cursor: Option<u64>,
    pub(crate) acknowledge_with_replay: bool,
    pub(crate) targeted_ack: Option<(u64, HostTap)>,
    /// The PTY already holds the new size (the program got SIGWINCH when the
    /// command was queued); restore this size if the grid cannot follow.
    pub(crate) pty_previous: Option<PtySize>,
    pub(crate) response: SyncSender<ParserResizeResult>,
}

pub(crate) struct ParserClearHistory {
    pub(crate) fallback_key: Option<KeyInput>,
    pub(crate) response: SyncSender<Result<ParserClearHistoryResult, String>>,
}

#[derive(Debug, Clone)]
pub(crate) struct ParserResizeResult {
    pub(crate) acknowledgement_queued: Result<bool, String>,
    pub(crate) changed: bool,
    pub(crate) applied: (u16, u16),
}

pub(crate) enum ParserClearHistoryResult {
    Cleared(Vec<u8>),
    Blocked,
    EncodedFallback(Vec<u8>),
    Noop,
}

pub(crate) enum ClearHistoryAckDisposition {
    Pending,
    Queued,
    ConnectionClosed,
}

pub(crate) struct ParserBudget {
    pub(crate) queued_bytes: Mutex<usize>,
    pub(crate) available: Condvar,
    pub(crate) max_bytes: usize,
}

impl ParserBudget {
    pub(crate) fn new(max_bytes: usize) -> Self {
        Self { queued_bytes: Mutex::new(0), available: Condvar::new(), max_bytes }
    }

    pub(crate) fn reserve(&self, bytes: usize) {
        debug_assert!(bytes <= self.max_bytes);
        let queued = self.queued_bytes.lock().recover_poison();
        let mut queued = self
            .available
            .wait_while(queued, |queued| queued.saturating_add(bytes) > self.max_bytes)
            .recover_poison();
        *queued += bytes;
    }

    pub(crate) fn release(&self, bytes: usize) {
        let mut queued = self.queued_bytes.lock().recover_poison();
        *queued = queued.checked_sub(bytes).unwrap_or_else(|| {
            eprintln!("cmux: terminal-host parser budget released more bytes than reserved");
            0
        });
        self.available.notify_all();
    }
}

pub(crate) fn enqueue_parser_output(
    parser_commands: &SyncSender<ParserCommand>,
    parser_budget: &ParserBudget,
    smart: &SmartStreamState,
    frame: Arc<Frame>,
    source_cursor: u64,
    accounted_bytes: usize,
) -> bool {
    if parser_commands.send(ParserCommand::Output { frame, source_cursor, accounted_bytes }).is_ok()
    {
        return true;
    }

    parser_budget.release(accounted_bytes);
    smart.close_failed_transition(Some(source_cursor));
    false
}

pub(crate) fn publish_host_frames(
    broadcast_lock: &Mutex<()>,
    sequence: &AtomicU64,
    taps: &Mutex<HashMap<u64, HostTap>>,
    frames: impl IntoIterator<Item = Frame>,
) {
    let _ = publish_host_frames_and_targeted(broadcast_lock, sequence, taps, frames, None);
}

pub(crate) fn publish_host_frames_and_targeted(
    broadcast_lock: &Mutex<()>,
    sequence: &AtomicU64,
    taps: &Mutex<HashMap<u64, HostTap>>,
    frames: impl IntoIterator<Item = Frame>,
    targeted: Option<(&HostTap, Frame)>,
) -> bool {
    // Sequence allocation and publication are one critical section;
    // otherwise concurrent output/resize/exit producers could mint N
    // then publish N+1 first, split a coupled Output/Colors pair, or place
    // a targeted acknowledgement before its canonical transition.
    let _broadcast = broadcast_lock.lock().recover_poison();
    let mut taps = taps.lock().recover_poison();
    for mut frame in frames {
        let sequence = sequence.fetch_add(1, Ordering::AcqRel) + 1;
        frame.sequence = sequence;
        let frame = Arc::new(frame);
        taps.retain(|_, tap| tap.try_send(frame.clone()));
    }
    drop(taps);
    targeted.is_none_or(|(tap, frame)| tap.try_send(frame))
}

pub(crate) fn changed_pwd_frame(
    last_pwd: &mut Option<String>,
    current_pwd: Option<String>,
) -> Option<Frame> {
    // Track only the parser's raw OSC 7 state. Folding in the spawn-CWD
    // fallback here would hide a Some -> None transition from live clients.
    if last_pwd.as_deref() == current_pwd.as_deref() {
        return None;
    }
    let payload = current_pwd.as_deref().unwrap_or_default().as_bytes().to_vec();
    *last_pwd = current_pwd;
    Some(Frame::new(MessageKind::Pwd, payload))
}

pub(crate) fn output_transition_frames(
    output: Vec<u8>,
    colors: Option<Vec<u8>>,
    pwd: Option<Frame>,
) -> Vec<Frame> {
    let mut frames = Vec::with_capacity(3);
    let mut output = Frame::new(MessageKind::Output, output);
    if let Some(colors) = colors {
        output.flags = FLAG_COLORS_FOLLOW;
        frames.push(output);
        frames.push(Frame::new(MessageKind::Colors, colors));
    } else {
        frames.push(output);
    }
    frames.extend(pwd);
    frames
}

/// Persist a local spawn path with host-authenticated provenance. A host
/// can outlive its daemon, so a raw OSC 7 URL here would become the next
/// surface's inherited spawn directory after reattachment.
pub(crate) fn snapshot_cwd(
    term: &Terminal,
    spawn_cwd: Option<&str>,
    owner_token: &CapabilityToken,
    protocol_version: u16,
) -> Option<String> {
    // OSC 7 is terminal-controlled metadata and cannot prove that a path
    // belongs to this host. Use only the authenticated spawn fallback.
    let _ = term;
    let path = spawn_cwd.and_then(crate::platform::spawn_cwd_to_local_path)?;
    // Authenticated provenance markers arrived with
    // SPAWN_CWD_MARKER_PROTOCOL_VERSION and every version this build knows
    // keeps them. Older and unknown versions get the legacy wire format, so
    // a peer never receives a marker it cannot decode.
    if !(SPAWN_CWD_MARKER_PROTOCOL_VERSION..=PROTOCOL_VERSION).contains(&protocol_version) {
        return Some(path.to_string_lossy().into_owned());
    }
    Some(format!(
        "{}{}:{}",
        crate::platform::SNAPSHOT_SPAWN_CWD_PREFIX,
        encode_hex(owner_token.as_bytes()),
        path.to_string_lossy()
    ))
}

#[cfg(test)]
#[path = "host_state_orphan_grace_tests.rs"]
mod orphan_grace_tests;
