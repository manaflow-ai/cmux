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
//! - a connection the old owner's accept loop still takes goes to the new
//!   owner over the side socket (`b"conn"`), never served by the old one;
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

use std::collections::HashMap;
use std::io::{BufRead as _, BufReader, Write as _};
use std::os::fd::{AsRawFd as _, OwnedFd};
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
const TAG_LEN: usize = 4;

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

/// The old owner's half: a duplicate of its listener, where to hand it, and
/// the side stream once handed.
pub(super) struct ListenerHandover {
    listener: OwnedFd,
    target: Mutex<Option<PathBuf>>,
    side: Mutex<Option<UnixStream>>,
    handed: AtomicBool,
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

/// Make `listener` (bound at `path`) available to a takeover.
pub(super) fn register(
    path: &Path,
    listener: &transport::Listener,
) -> Option<Arc<ListenerHandover>> {
    let listener = listener.try_clone_fd().ok()?;
    let handover = Arc::new(ListenerHandover {
        listener,
        target: Mutex::new(None),
        side: Mutex::new(None),
        handed: AtomicBool::new(false),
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
    if let Some(side) = lock(&handover.side).as_ref() {
        let _ = descriptor::send(side, RELEASED_TAG, handover.listener.as_raw_fd());
    }
    true
}

/// Record where `shutdown-daemon` asked to hand the listener (or that it did
/// not), under the handoff reservation.
pub(super) fn set_target(mux: &Mux, target: Option<PathBuf>) {
    let Some(path) = mux.bound_socket_path.get() else { return };
    let Some(handover) = entry(path) else { return };
    let target = target.filter(|target| target.parent() == path.parent());
    *lock(&handover.target) = target;
}

/// After the handoff committed: send the listener to the requested side
/// socket. On any failure the old owner shuts down as before (the new owner
/// then binds the socket itself).
pub(super) fn hand_listener(mux: &Mux) -> bool {
    let Some(path) = mux.bound_socket_path.get() else { return false };
    let Some(handover) = entry(path) else { return false };
    let Some(target) = lock(&handover.target).take() else { return false };
    match send_listener(&handover, &target) {
        Ok(side) => {
            *lock(&handover.side) = Some(side);
            handover.handed.store(true, Ordering::Release);
            true
        }
        Err(error) => {
            eprintln!("cmux-tui: takeover: listener not handed to {}: {error}", target.display());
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

/// In the accept loop: once handed, send `stream` to the new owner instead of
/// serving it here. Gives the stream back when this owner still serves.
pub(super) fn forward(
    handover: Option<&ListenerHandover>,
    stream: Box<dyn transport::Stream>,
) -> Option<Box<dyn transport::Stream>> {
    let Some(handover) = handover.filter(|handover| handover.handed.load(Ordering::Acquire)) else {
        return Some(stream);
    };
    if let (Some(fd), Some(side)) = (stream.raw_fd(), lock(&handover.side).as_ref()) {
        let _ = descriptor::send(side, CONNECTION_TAG, fd);
    }
    None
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

/// The side socket's name beside the session socket: `.t<pid in hex>`, at most
/// 8 bytes for any pid a kernel hands out (Linux's largest, 4194304, is
/// `.t400000`; macOS stops below 100000), no longer than `mux.sock`, so the
/// side socket fits `sun_path` whenever the session socket does. The old
/// owner sends only to its own socket's directory, so the side socket
/// cannot move to a shorter one. The name before (`.takeover-<pid>.sock`)
/// did not fit beside a session socket near the limit (104 bytes on macOS):
/// the bind failed before the request went out, the new owner waited 30 s
/// for an old owner it never asked to stop, and the restart kept the old
/// owner.
fn side_socket_name(pid: u32) -> String {
    format!(".t{pid:x}")
}

/// Bind the private side socket at `path`, removed when the guard drops.
fn bind_side(path: &Path) -> std::io::Result<(UnixListener, RemoveOnDrop)> {
    let _ = std::fs::remove_file(path);
    let listener = UnixListener::bind(path)?;
    let remove = RemoveOnDrop(path.to_owned());
    crate::platform::restrict_file(path)?;
    listener.set_nonblocking(true)?;
    Ok((listener, remove))
}

/// Ask the owner `from` to hand its listener at `path` to this process.
/// `Ok(None)` when it shut down without handing it (an older owner, or a
/// side socket that could not be bound here: then the request is the plain
/// fenced restart and the old owner exits as before): the caller binds the
/// socket itself once that owner is gone.
pub(super) fn receive_listener(
    path: &Path,
    is_derived: bool,
    from: &TakeOver,
) -> anyhow::Result<Option<(transport::Listener, UnixStream)>> {
    let dir = path.parent().ok_or_else(|| anyhow::anyhow!("socket path has no directory"))?;
    let side_path = dir.join(side_socket_name(std::process::id()));
    let side = match bind_side(&side_path) {
        Ok(side) => Some(side),
        Err(error) => {
            eprintln!(
                "cmux-tui: takeover: no side socket at {} ({error}); restarting cold",
                side_path.display()
            );
            None
        }
    };

    let mut control = super::connect_session_socket(path, is_derived)?;
    control.set_read_timeout(Some(Duration::from_secs(30)))?;
    let mut request = serde_json::json!({
        "id": 1,
        "cmd": "shutdown-daemon",
        "pid": from.pid,
        "generation": from.generation,
        "restart": true,
    });
    if side.is_some()
        && let Some(fields) = request.as_object_mut()
    {
        fields.insert("hand_listener_to".into(), serde_json::json!(side_path));
    }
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

    let Some((side_listener, _remove)) = side else { return Ok(None) };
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
