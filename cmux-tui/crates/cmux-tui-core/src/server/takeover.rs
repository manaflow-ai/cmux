//! Warm takeover of the session socket (RFD 0082 path 4).
//!
//! A replacement owner (`--take-over-from PID:GENERATION`) binds a private
//! side socket next to the session socket and sends the fenced
//! `shutdown-daemon` with `hand_listener_to: <side>`. Once the handoff
//! commits, the old owner connects to the side socket and sends a duplicate
//! of its listening descriptor (`b"unix"`). From then on:
//!
//! - the socket file stays: the old owner never removes it (`cleanup`), so a
//!   client never finds the socket missing or refused;
//! - the new owner accepts on the same listener and parks connections until
//!   its session is restored (`restoring.rs`);
//! - a connection the old owner's accept loop takes while the takeover is
//!   pending (between `shutdown-daemon` and the hand-over) waits unread, and
//!   one it takes after goes to the new owner over the side socket
//!   (`b"conn"`), never served by the old one, which would only refuse it
//!   (the pending handoff refuses every request); a takeover that is cancelled
//!   or whose listener could not be sent serves the waiting ones here;
//! - a connection it accepted before that has sent no request yet is not told
//!   of the shutdown nor closed: its first request waits for the outcome and
//!   then goes to the new owner with the bytes already read (`b"read"`), the
//!   way `restoring.rs` replays what it read while restoring;
//! - when the old owner has released the session lease it says so
//!   (`b"free"`), and the new owner opens the session at once instead of
//!   waiting for the old process to be reaped.
//!
//! An older owner ignores `hand_listener_to` and exits as before; the new
//! owner sees it go and binds the socket itself, so old and new interoperate.
//!
//! Trust: the side socket is in the session socket's private directory, the
//! old owner sends only to a path in that directory, and each end checks
//! the other is this user and signed as cmux (`cmux_link::caller::verify`);
//! the new owner also checks the sender is the pid it fenced.

use std::collections::{HashMap, HashSet};
use std::io::{BufRead as _, BufReader, Read as _, Write as _};
use std::os::fd::{AsRawFd as _, OwnedFd, RawFd};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, LazyLock, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use cmux_unix_socket::descriptor;

use crate::mux::Mux;
use crate::platform::transport;

const LISTENER_TAG: &[u8] = b"unix";
const CONNECTION_TAG: &[u8] = b"conn";
const RELEASED_TAG: &[u8] = b"free";
/// A connection with the bytes the old owner already read from it: the tag
/// and descriptor, then the byte count (`u32`, big-endian) and the bytes.
const READ_CONNECTION_TAG: &[u8] = b"read";
const TAG_LEN: usize = 4;

/// The most a handed-over connection may carry already read: one JSON line
/// past the daemon's limit is refused there anyway.
const MAX_HANDED_READ: usize = 16 << 20;

/// How long a connection's first request waits for a pending takeover's
/// outcome before this owner answers it (its refusal).
const FIRST_LINE_WITHIN: Duration = Duration::from_secs(5);

/// How often a first request that came while a handoff is reserved but has
/// no target yet looks again.
const RESERVED_STEP: Duration = Duration::from_millis(2);

/// How long the handed shutdown waits for the first requests this owner is
/// answering before it tells their connections.
const ASKED_WITHIN: Duration = Duration::from_secs(1);

/// How long an owner that handed its listener stays, at its exit, for the
/// fresh connections to send their first request.
const FRESH_WITHIN: Duration = Duration::from_secs(2);

/// How long the new owner waits for the old one to send its listener, and
/// how long either end waits on one side-socket write.
pub const SIDE_WITHIN: Duration = Duration::from_secs(3);

/// How long the new owner waits for the old one to release the session.
pub const RELEASE_WITHIN: Duration = Duration::from_secs(30);

/// The `--take-over-from` value: the fenced identity of the owner to replace.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TakeOver {
    pub pid: u32,
    pub generation: String,
}

impl std::str::FromStr for TakeOver {
    type Err = String;

    fn from_str(value: &str) -> Result<Self, Self::Err> {
        let (pid, generation) =
            value.split_once(':').ok_or_else(|| "expected PID:GENERATION".to_string())?;
        let pid = pid.parse().map_err(|_| format!("bad pid {pid:?}"))?;
        if generation.is_empty() {
            return Err("empty generation".into());
        }
        Ok(Self { pid, generation: generation.to_owned() })
    }
}

/// The old owner's half: a duplicate of its listener, the slot its accept
/// loop routes to, and where the takeover is.
pub(super) struct ListenerHandover {
    listener: OwnedFd,
    slot: Arc<super::restoring::SessionSlot>,
    phase: Mutex<Phase>,
    /// Signalled when `phase` leaves `Pending`.
    changed: Condvar,
    handed: AtomicBool,
    /// Local connections that have sent no request yet: once the listener
    /// is handed they are not told of the shutdown or closed; their first
    /// request goes to the new owner ([`first_line`]). Locked after `phase`.
    fresh: Mutex<HashSet<u64>>,
    /// Fresh connections whose first request this owner is answering: the
    /// shutdown tells them only after that answer ([`wait_answered`]).
    asking: Mutex<HashSet<u64>>,
    answered: Condvar,
}

enum Phase {
    /// No takeover asked: this owner serves what it accepts.
    Serving,
    /// `shutdown-daemon` asked to hand the listener to `target`: what the
    /// accept loop takes waits here, unread, for the outcome.
    Pending { target: PathBuf, waiting: Vec<Box<dyn transport::Stream>> },
    /// Handed: every connection goes to the new owner over `side`.
    Handed { side: UnixStream },
}

/// Keyed by socket path: tests run several servers in one process.
static HANDOVERS: LazyLock<Mutex<HashMap<PathBuf, Arc<ListenerHandover>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

fn entry(path: &Path) -> Option<Arc<ListenerHandover>> {
    lock(&HANDOVERS).get(path).cloned()
}

/// Make `listener` (bound at `path`, its connections routed to `slot`)
/// available to a takeover.
pub(super) fn register(
    path: &Path,
    listener: &transport::Listener,
    slot: Arc<super::restoring::SessionSlot>,
) -> Option<Arc<ListenerHandover>> {
    let listener = listener.try_clone_fd().ok()?;
    let handover = Arc::new(ListenerHandover {
        listener,
        slot,
        phase: Mutex::new(Phase::Serving),
        changed: Condvar::new(),
        handed: AtomicBool::new(false),
        fresh: Mutex::new(HashSet::new()),
        asking: Mutex::new(HashSet::new()),
        answered: Condvar::new(),
    });
    lock(&HANDOVERS).insert(path.to_owned(), handover.clone());
    Some(handover)
}

/// Whether this process handed the listener at `path` to a new owner, so it
/// must neither remove the socket file nor wake the accept loop by connecting.
pub(super) fn handed(path: &Path) -> bool {
    entry(path).is_some_and(|handover| handover.handed.load(Ordering::Acquire))
}

/// The socket path is about to be released (`server::cleanup`): when it was
/// handed, tell the new owner the session lease is free and keep the file.
/// Returns whether the file must stay.
pub(super) fn release(path: &Path) -> bool {
    let Some(handover) = entry(path) else { return false };
    if !handover.handed.load(Ordering::Acquire) {
        lock(&HANDOVERS).remove(path);
        return false;
    }
    if let Phase::Handed { side } = &*lock(&handover.phase) {
        let _ = descriptor::send(side, RELEASED_TAG, handover.listener.as_raw_fd());
    }
    // A fresh connection's descriptor closes with this process: wait
    // (bounded) for each to send its first request, which goes to the new
    // owner, so none is closed unanswered. The new owner serves already.
    let deadline = Instant::now() + FRESH_WITHIN;
    while !lock(&handover.fresh).is_empty() && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(2));
    }
    true
}

/// Record where `shutdown-daemon` asked to hand the listener (or that it did
/// not), under the handoff reservation. From here until the hand-over or a
/// cancel ([`cancelled`]) the accept loop holds what it takes.
pub(super) fn set_target(mux: &Mux, target: Option<PathBuf>) {
    let Some(path) = mux.bound_socket_path.get() else { return };
    let Some(handover) = entry(path) else { return };
    let Some(target) = target.filter(|target| target.parent() == path.parent()) else {
        return;
    };
    let mut phase = lock(&handover.phase);
    if matches!(*phase, Phase::Serving) {
        *phase = Phase::Pending { target, waiting: Vec::new() };
    }
}

/// The handoff reservation was released without a commit: serve here what
/// waited for the hand-over.
pub(crate) fn cancelled(mux: &Mux) {
    let Some(path) = mux.bound_socket_path.get() else { return };
    let Some(handover) = entry(path) else { return };
    let waiting = {
        let mut phase = lock(&handover.phase);
        if !matches!(*phase, Phase::Pending { .. }) {
            return;
        }
        match std::mem::replace(&mut *phase, Phase::Serving) {
            Phase::Pending { waiting, .. } => waiting,
            _ => Vec::new(),
        }
    };
    handover.changed.notify_all();
    serve_here(&handover, waiting);
}

fn serve_here(handover: &ListenerHandover, streams: Vec<Box<dyn transport::Stream>>) {
    for stream in streams {
        if let Some((session, stream)) = handover.slot.route(stream) {
            session.serve(stream);
        }
    }
}

/// After the handoff committed: send the listener to the requested side
/// socket, then every connection that waited for it. On any failure the old
/// owner serves those and shuts down as before (the new owner then binds the
/// socket itself).
pub(super) fn hand_listener(mux: &Mux) -> bool {
    let Some(path) = mux.bound_socket_path.get() else { return false };
    let Some(handover) = entry(path) else { return false };
    // Held through the send: the accept loop forwards nothing until the
    // listener and the waiting connections are on the side socket, in order.
    let mut phase = lock(&handover.phase);
    let (target, waiting) = match std::mem::replace(&mut *phase, Phase::Serving) {
        Phase::Pending { target, waiting } => (target, waiting),
        other => {
            *phase = other;
            return false;
        }
    };
    match send_listener(&handover, &target) {
        Ok(side) => {
            let unsent: Vec<_> =
                waiting.into_iter().filter_map(|stream| send_connection(&side, stream)).collect();
            *phase = Phase::Handed { side };
            handover.handed.store(true, Ordering::Release);
            drop(phase);
            handover.changed.notify_all();
            serve_here(&handover, unsent);
            true
        }
        Err(error) => {
            drop(phase);
            handover.changed.notify_all();
            eprintln!("cmux-tui: takeover: listener not handed to {}: {error}", target.display());
            serve_here(&handover, waiting);
            false
        }
    }
}

fn send_listener(handover: &ListenerHandover, target: &Path) -> std::io::Result<UnixStream> {
    let side = UnixStream::connect(target)?;
    cmux_link::caller::verify(&side)?;
    side.set_write_timeout(Some(SIDE_WITHIN))?;
    descriptor::send(&side, LISTENER_TAG, handover.listener.as_raw_fd())?;
    Ok(side)
}

/// Send one accepted connection to the new owner; gives it back when that
/// failed, so this owner answers it instead of dropping it unanswered.
fn send_connection(
    side: &UnixStream,
    stream: Box<dyn transport::Stream>,
) -> Option<Box<dyn transport::Stream>> {
    let Some(fd) = stream.raw_fd() else { return Some(stream) };
    match descriptor::send(side, CONNECTION_TAG, fd) {
        Ok(()) => None,
        Err(error) => {
            eprintln!("cmux-tui: takeover: a connection not handed over: {error}");
            Some(stream)
        }
    }
}

/// A local connection was registered: until its first request it may go to
/// a new owner. False when no takeover can take this listener.
pub(super) fn fresh(mux: &Mux, client: u64) -> bool {
    let Some(path) = mux.bound_socket_path.get() else { return false };
    let Some(handover) = entry(path) else { return false };
    lock(&handover.fresh).insert(client);
    true
}

/// The connection `client` is gone or served here for good.
pub(super) fn forget(mux: &Mux, client: u64) {
    let Some(path) = mux.bound_socket_path.get() else { return };
    if let Some(handover) = entry(path) {
        lock(&handover.fresh).remove(&client);
        answered_on(&handover, client);
    }
}

/// The first request of `client`, served here, has its answer queued.
pub(super) fn answered(mux: &Mux, client: u64) {
    let Some(path) = mux.bound_socket_path.get() else { return };
    if let Some(handover) = entry(path) {
        answered_on(&handover, client);
    }
}

fn answered_on(handover: &ListenerHandover, client: u64) {
    if lock(&handover.asking).remove(&client) {
        handover.answered.notify_all();
    }
}

/// At the handed shutdown, before the connections are told: wait (bounded)
/// until each first request this owner is answering, other than the
/// shutdown's own, has its answer queued, so the answer goes before the
/// notice instead of the connection closing unanswered.
pub(super) fn wait_answered(mux: &Mux, requesting_client: u64) {
    let Some(path) = mux.bound_socket_path.get() else { return };
    let Some(handover) = entry(path) else { return };
    let deadline = Instant::now() + ASKED_WITHIN;
    let mut asking = lock(&handover.asking);
    while asking.iter().any(|client| *client != requesting_client) {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return;
        }
        asking = handover
            .answered
            .wait_timeout(asking, left)
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .0;
    }
}

/// At the shutdown that handed the listener: `client` has sent no request,
/// so it is neither told of the shutdown nor closed; its first request goes
/// to the new owner.
pub(super) fn keeps(mux: &Mux, client: u64) -> bool {
    let Some(path) = mux.bound_socket_path.get() else { return false };
    let Some(handover) = entry(path) else { return false };
    let phase = lock(&handover.phase);
    matches!(*phase, Phase::Handed { .. }) && lock(&handover.fresh).contains(&client)
}

/// The first request of the fresh connection `client` (descriptor `fd`,
/// `read` the bytes read from it so far): while a takeover is pending it
/// waits for the outcome (bounded); once the listener is handed the
/// connection and `read` go to the new owner, after `releasing` (this owner
/// must then never shut the socket down). True when it was handed: this
/// owner closes its descriptors and answers nothing. False: it is served
/// here.
pub(super) fn first_line(
    mux: &Mux,
    client: u64,
    fd: RawFd,
    read: &[u8],
    releasing: impl FnOnce(),
) -> bool {
    let Some(path) = mux.bound_socket_path.get() else { return false };
    let Some(handover) = entry(path) else { return false };
    let deadline = Instant::now() + FIRST_LINE_WITHIN;
    let mut phase = lock(&handover.phase);
    // Also the moment between the handoff's reservation and its target
    // (`cmd_server.rs` `shutdown_daemon`): checked again every few ms.
    let reserved = |phase: &Phase| {
        matches!(phase, Phase::Serving)
            && mux.daemon_handoff_in_progress()
            && !mux.daemon_handoff_committed()
    };
    while matches!(*phase, Phase::Pending { .. }) || reserved(&phase) {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            break;
        }
        let step =
            if matches!(*phase, Phase::Pending { .. }) { left } else { left.min(RESERVED_STEP) };
        phase = handover
            .changed
            .wait_timeout(phase, step)
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .0;
    }
    let handed = match &*phase {
        Phase::Handed { side } if read.len() <= MAX_HANDED_READ => {
            releasing();
            match send_read_connection(side, fd, read) {
                Ok(()) => true,
                Err(error) => {
                    eprintln!("cmux-tui: takeover: a request not handed over: {error}");
                    false
                }
            }
        }
        _ => false,
    };
    if !handed {
        lock(&handover.fresh).remove(&client);
        lock(&handover.asking).insert(client);
    }
    handed
}

fn send_read_connection(side: &UnixStream, fd: RawFd, read: &[u8]) -> std::io::Result<()> {
    descriptor::send(side, READ_CONNECTION_TAG, fd)?;
    let len = u32::try_from(read.len()).map_err(std::io::Error::other)?;
    let mut writer = side;
    writer.write_all(&len.to_be_bytes())?;
    writer.write_all(read)
}

fn receive_read(side: &UnixStream) -> std::io::Result<Vec<u8>> {
    let mut reader = side;
    let mut len = [0u8; 4];
    reader.read_exact(&mut len)?;
    let len = u32::from_be_bytes(len) as usize;
    if len > MAX_HANDED_READ {
        return Err(std::io::Error::other("a handed connection carried too much"));
    }
    let mut read = vec![0u8; len];
    reader.read_exact(&mut read)?;
    Ok(read)
}

/// In the accept loop: while a takeover is pending, hold `stream` for its
/// outcome; once handed, send it to the new owner instead of serving it here.
/// Gives the stream back when this owner serves it.
pub(super) fn forward(
    handover: Option<&ListenerHandover>,
    stream: Box<dyn transport::Stream>,
) -> Option<Box<dyn transport::Stream>> {
    let Some(handover) = handover else { return Some(stream) };
    match &mut *lock(&handover.phase) {
        Phase::Serving => Some(stream),
        Phase::Pending { waiting, .. } => {
            waiting.push(stream);
            None
        }
        Phase::Handed { side } => send_connection(side, stream),
    }
}

/// The new owner's half: the side stream from the old owner and whether the
/// old owner released the session.
pub(super) struct Received {
    released: Mutex<bool>,
    changed: Condvar,
}

impl Received {
    fn mark_released(&self) {
        *lock(&self.released) = true;
        self.changed.notify_all();
    }

    /// Wait until the old owner released the session lease (or exited).
    pub(super) fn wait_released(&self, within: Duration) -> bool {
        let deadline = Instant::now() + within;
        let mut released = lock(&self.released);
        while !*released {
            let now = Instant::now();
            if now >= deadline {
                return false;
            }
            released = self
                .changed
                .wait_timeout(released, deadline - now)
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .0;
        }
        true
    }
}

/// Receive the old owner's forwarded connections and its release, routing
/// each connection as if this owner had accepted it.
pub(super) fn spawn_side_loop(
    side: UnixStream,
    slot: Arc<super::restoring::SessionSlot>,
) -> std::io::Result<Arc<Received>> {
    let received = Arc::new(Received { released: Mutex::new(false), changed: Condvar::new() });
    let state = received.clone();
    let _ = side.set_read_timeout(None);
    std::thread::Builder::new().name("mux-takeover".into()).spawn(move || {
        loop {
            match descriptor::receive(&side, TAG_LEN) {
                Ok((tag, Some(fd))) if tag == CONNECTION_TAG => {
                    if let Ok(stream) = transport::stream_from_fd(fd)
                        && let Some((session, stream)) = slot.route(stream)
                    {
                        session.serve(stream);
                    }
                }
                Ok((tag, Some(fd))) if tag == READ_CONNECTION_TAG => {
                    let Ok(read) = receive_read(&side) else { break };
                    if let Ok(stream) = transport::stream_from_fd(fd)
                        && let Some((session, stream)) =
                            slot.route(super::restoring::hand_over(stream, read))
                    {
                        session.serve(stream);
                    }
                }
                Ok((tag, _)) if tag == RELEASED_TAG => state.mark_released(),
                Ok(_) => {}
                // The old owner exited: its lease is gone with it.
                Err(_) => break,
            }
        }
        state.mark_released();
    })?;
    Ok(received)
}

/// Ask the owner `from` to hand its listener at `path` to this process.
/// `Ok(None)` when it shut down without handing it (an older owner): the
/// caller binds the socket itself once that owner is gone.
pub(super) fn receive_listener(
    path: &Path,
    is_derived: bool,
    from: &TakeOver,
) -> anyhow::Result<Option<(transport::Listener, UnixStream)>> {
    let dir = path.parent().ok_or_else(|| anyhow::anyhow!("socket path has no directory"))?;
    let side_path = dir.join(format!(".takeover-{}.sock", std::process::id()));
    let _ = std::fs::remove_file(&side_path);
    let side_listener = UnixListener::bind(&side_path)?;
    let _remove = RemoveOnDrop(side_path.clone());
    crate::platform::restrict_file(&side_path)?;
    side_listener.set_nonblocking(true)?;

    let mut control = super::connect_session_socket(path, is_derived)?;
    control.set_read_timeout(Some(Duration::from_secs(30)))?;
    let request = serde_json::json!({
        "id": 1,
        "cmd": "shutdown-daemon",
        "pid": from.pid,
        "generation": from.generation,
        "restart": true,
        "hand_listener_to": side_path,
    });
    let mut line = serde_json::to_vec(&request)?;
    line.push(b'\n');
    control.write_all(&line)?;
    control.flush()?;
    let mut reply = String::new();
    BufReader::new(control.try_clone_box()?).read_line(&mut reply)?;
    let reply: serde_json::Value = serde_json::from_str(reply.trim())
        .map_err(|error| anyhow::anyhow!("shutdown-daemon reply: {error}"))?;
    if reply.get("ok").and_then(serde_json::Value::as_bool) != Some(true) {
        anyhow::bail!(
            "the owner refused the takeover: {}",
            reply.get("error").and_then(serde_json::Value::as_str).unwrap_or("no reason")
        );
    }

    let deadline = Instant::now() + SIDE_WITHIN;
    let side = loop {
        match side_listener.accept() {
            Ok((side, _)) => break side,
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                // An older owner never connects: stop waiting once it is gone.
                if Instant::now() >= deadline || !crate::computer_use_reaper::pid_alive(from.pid) {
                    return Ok(None);
                }
                std::thread::sleep(Duration::from_millis(1));
            }
            Err(error) => return Err(error.into()),
        }
    };
    side.set_nonblocking(false)?;
    cmux_link::caller::verify(&side)?;
    if let Some(sender) = cmux_link::caller::peer_pid(side.as_raw_fd())?
        && sender != from.pid
    {
        anyhow::bail!("takeover: the listener came from pid {sender}, not {}", from.pid);
    }
    side.set_read_timeout(Some(SIDE_WITHIN))?;
    let (tag, fd) = descriptor::receive(&side, TAG_LEN)?;
    let fd = fd
        .filter(|_| tag == LISTENER_TAG)
        .ok_or_else(|| anyhow::anyhow!("takeover: the old owner sent no listener"))?;
    drop(control);
    Ok(Some((transport::Listener::from_fd(fd), side)))
}

/// Wait (bounded) for process `pid` to be gone.
pub(super) fn wait_gone(pid: u32, within: Duration) -> bool {
    let deadline = Instant::now() + within;
    while crate::computer_use_reaper::pid_alive(pid) {
        if Instant::now() >= deadline {
            return false;
        }
        std::thread::sleep(Duration::from_millis(2));
    }
    true
}

struct RemoveOnDrop(PathBuf);

impl Drop for RemoveOnDrop {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn take_over_parses_pid_and_generation() {
        let parsed: TakeOver = "42:gen-a:b".parse().unwrap();
        assert_eq!(parsed, TakeOver { pid: 42, generation: "gen-a:b".into() });
        assert!("42".parse::<TakeOver>().is_err());
        assert!("x:g".parse::<TakeOver>().is_err());
        assert!("42:".parse::<TakeOver>().is_err());
    }
}
