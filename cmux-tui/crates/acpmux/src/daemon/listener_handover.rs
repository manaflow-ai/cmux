//! Make-before-break for the daemon's listeners (RFD 0082, Leo 2026-11-23: "we ought to have more
//! graceful handoffs... similar to network drains"). Before this, a take-over closed the unix
//! socket and the WebSocket port with the old daemon and bound them again in the new one: in
//! between a connect was refused, and every client redialed with its backoff.
//!
//! Now the old daemon hands its listening sockets to the new one by descriptor (`SCM_RIGHTS`),
//! so the listen queue never closes:
//!
//! 1. The `--take-over` start opens a private side socket in the home ([`Side::open`]) and sends
//!    its path with the `_acpmux/shutdown` it already sends (`handListeners`). A daemon from
//!    before this ignores the key and stops as it always did: the new one then binds as before
//!    (both directions of an update interoperate; an older new daemon never sends the key).
//! 2. The old daemon, on the unix socket only, connects to that path, checks that the process
//!    listening there is the one that asked, sends a copy of each listener ([`hand`]), and only
//!    then begins its stop.
//! 3. The old daemon stops accepting at once ([`handed_to_live`]), answers the requests in
//!    flight (`server/shutdown_drain.rs`), closes its WebSockets with 1012 (service restart: redial
//!    now), and leaves the socket file in place until the new daemon replaces it atomically.
//! 4. A connect in between waits in the kernel's queue, which the new daemon's copy keeps open,
//!    and is accepted once the new daemon holds the lock and serves ([`activate`], [`drain`]).
//! 5. The connections the old daemon had accepted that hold no state go the same way, on the
//!    same side socket, late in its stop ([`hand_connections`],
//!    `server/conn_handover.rs`): their clients read no end of file and redial nothing.

use std::io;
use std::os::fd::{AsFd, AsRawFd, BorrowedFd, OwnedFd};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::time::{Duration, Instant};

/// The `_acpmux/shutdown` key that names the side socket.
pub(crate) const PARAM: &str = "handListeners";
/// The answer's key: the listeners the old daemon sent, in order.
pub(crate) const ANSWER: &str = "listenersHanded";
/// The `_acpmux/shutdown` key by which the asking start says it also takes the accepted
/// connections that hold no state (`server/conn_handover.rs`), on the same side socket after
/// the listeners. A start from before this never sends it, and the old daemon then keeps none.
pub(crate) const PARAM_CONNS: &str = "handConnections";
/// The `_acpmux/shutdown` key by which the asking start says it also takes the state of a
/// connection that said `initialize` (`server/conn_capture.rs`). A start from before this never
/// sends it, and the old daemon then ends such a connection as before.
pub(crate) const PARAM_INIT: &str = "handInitialized";
/// The take-over param that says the new daemon answers prompts still running (`prompt_carry.rs`).
pub(crate) const PARAM_PROMPTS: &str = "handPrompts";
/// A moved connection's payload.
const CONN: &[u8; 4] = b"conn";
/// A moved initialized connection's payload: its descriptor, then a state frame (a 4-byte
/// big-endian length and that many bytes of JSON).
const CONN_STATE: &[u8; 4] = b"cst1";
/// The largest state frame sent.
const STATE_MAX: usize = 256 << 10;
/// The successor takes initialized connections too.
static INITIALIZED: AtomicBool = AtomicBool::new(false);
static PROMPTS: AtomicBool = AtomicBool::new(false);
/// How long the new daemon waits for the old one's connections after it serves.
// timeout: an old daemon that never closes its side; the connections it kept end with it.
const CONNS_WITHIN: Duration = Duration::from_secs(10);
/// The side socket's file name prefix, in the home.
const SIDE_PREFIX: &str = "handover-";
/// Each message's payload: which listener its descriptor is.
const UNIX: &[u8; 4] = b"unix";
const WS: &[u8; 4] = b"ws\0\0";
const EGRESS: &[u8; 4] = b"egrs";
const MCP_GATEWAY: &[u8; 4] = b"mcpg";
/// How long either side waits on the other over the side socket.
// timeout: a peer that stops mid-handover; the new daemon then binds as before.
const SIDE_WITHIN: Duration = Duration::from_secs(3);

/// Copies of this daemon's listening sockets, kept to hand over.
static OFFERED: Mutex<Option<(OwnedFd, Option<OwnedFd>)>> = Mutex::new(None);
/// A copy of the vault egress proxy's listener (`vault/egress.rs`), offered once it is bound.
static OFFERED_EGRESS: Mutex<Option<OwnedFd>> = Mutex::new(None);
/// A copy of the MCP gateway's kept-port listener (`mcp_gateway.rs`), offered once it is bound.
static OFFERED_MCP_GATEWAY: Mutex<Option<OwnedFd>> = Mutex::new(None);
/// The MCP gateway listener this start received, kept apart: the gateway starts after the daemon
/// took the rest ([`take_received`]).
static RECEIVED_MCP_GATEWAY: Mutex<Option<std::net::TcpListener>> = Mutex::new(None);
/// The pid this daemon handed its listeners to (0: none).
static HANDED_TO: AtomicU32 = AtomicU32::new(0);
/// The listeners this start received from the daemon it took over from.
static RECEIVED: Mutex<Option<Received>> = Mutex::new(None);
/// The side socket to the daemon that takes over, kept to send it the connections.
static SUCCESSOR: Mutex<Option<UnixStream>> = Mutex::new(None);

/// Listeners received from the old daemon.
#[derive(Debug, Default)]
pub(crate) struct Received {
    pub unix: Option<std::os::unix::net::UnixListener>,
    pub ws: Option<std::net::TcpListener>,
    pub egress: Option<std::net::TcpListener>,
    pub mcp_gateway: Option<std::net::TcpListener>,
    /// The side socket, on which the old daemon sends its plain connections before it ends.
    pub conns: Option<std::sync::mpsc::Receiver<HandedConn>>,
}

/// Keep copies of the listeners this daemon serves, to hand to a successor.
pub(crate) fn offer(unix: BorrowedFd<'_>, ws: Option<BorrowedFd<'_>>) {
    let copy = |fd: BorrowedFd<'_>| fd.try_clone_to_owned();
    let Ok(unix) = copy(unix) else { return };
    let ws = ws.and_then(|fd| copy(fd).ok());
    *OFFERED.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = Some((unix, ws));
}

/// Keep a copy of the MCP gateway's kept-port listener to hand to a successor, so it never waits
/// for this daemon to exit to bind the port the harnesses dial (RFD 0082 path 5: the old carrier's
/// hand-over waits for the next daemon's registration, which came only after that bind).
pub(crate) fn offer_mcp_gateway(listener: BorrowedFd<'_>) {
    let Ok(listener) = listener.try_clone_to_owned() else { return };
    *OFFERED_MCP_GATEWAY.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = Some(listener);
}

/// The MCP gateway listener the daemon this start took over from handed it, once.
pub(crate) fn take_mcp_gateway() -> Option<std::net::TcpListener> {
    RECEIVED_MCP_GATEWAY.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take()
}

/// Keep a copy of the vault egress proxy's listener to hand to a successor.
pub(crate) fn offer_egress(egress: BorrowedFd<'_>) {
    let Ok(egress) = egress.try_clone_to_owned() else { return };
    *OFFERED_EGRESS.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = Some(egress);
}

/// Bind a web listener again in place of the dead one at `bound` (`server/ws_listener_health.rs`),
/// as one step under the offer's lock, so a take-over (`hand`, `offered_for_keeper`) never finds the copy
/// gone and the address not yet bound again. The copies kept of the dead listener (this offer and
/// a restart exec's, `handoff.rs`) are closed first, so the kernel socket is closed and its address
/// free; `bind` runs; the new listener is kept in their place when there were copies (now, or at
/// an earlier attempt: `restore`). Returns the bind's result and whether copies were closed now.
pub(crate) fn replace_ws<L: AsFd>(
    bound: std::net::SocketAddr,
    restore: bool,
    bind: impl FnOnce() -> io::Result<L>,
) -> (io::Result<L>, bool) {
    let mut offered = OFFERED.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let matches = |fd: &OwnedFd| crate::server::ws_listener_local_addr(fd.as_fd()) == Some(bound);
    let mut closed = false;
    if let Some((_, ws)) = offered.as_mut()
        && ws.as_ref().is_some_and(matches)
    {
        *ws = None;
        closed = true;
    }
    closed |= super::handoff::replace_ws_copy(bound, None);
    let bound_again = bind();
    if let (Ok(listener), true) = (&bound_again, restore || closed) {
        if let Some((_, ws)) = offered.as_mut()
            && ws.is_none()
        {
            *ws = listener.as_fd().try_clone_to_owned().ok();
        }
        super::handoff::replace_ws_copy(bound, Some(listener.as_fd()));
    }
    (bound_again, closed)
}

/// A re-bound unix socket replaces the copy kept to hand over (`daemon/socket_rebind.rs`).
pub(crate) fn offer_unix(unix: BorrowedFd<'_>) {
    let Ok(unix) = unix.try_clone_to_owned() else { return };
    let mut offered = OFFERED.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let ws = offered.take().and_then(|(_, ws)| ws);
    *offered = Some((unix, ws));
}

/// Whether this daemon handed its listeners to a process that still runs: it then stops accepting
/// and leaves the socket file, which that process serves.
pub(crate) fn handed_to_live() -> bool {
    let pid = HANDED_TO.load(Ordering::SeqCst);
    pid != 0 && alive(pid)
}

/// A keeper (`daemon/listener_keeper.rs`) holds copies of the listeners for the next daemon.
static KEPT: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
/// The keeper holds the unix listener too: the socket file is the next daemon's.
static KEPT_UNIX: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// A keeper holds this daemon's listeners; `unix`: the unix listener among them.
pub(crate) fn mark_kept(unix: bool) {
    KEPT.store(true, Ordering::SeqCst);
    KEPT_UNIX.store(unix, Ordering::SeqCst);
}

/// Whether a keeper holds this daemon's unix listener for the next daemon: this one stops
/// accepting and leaves the socket file, whose queue the keeper keeps open.
pub(crate) fn unix_kept() -> bool {
    KEPT_UNIX.load(Ordering::SeqCst)
}

/// Whether another process holds this daemon's listening sockets for the next daemon: a live
/// successor it handed them to, or a keeper. A shutdown of the socket would stop that process's
/// copy too (Linux stops a listening socket on `shutdown`, whatever copies remain).
pub(crate) fn listeners_live_on() -> bool {
    KEPT.load(Ordering::SeqCst) || handed_to_live()
}

fn alive(pid: u32) -> bool {
    cmux_process::pid::alive(pid)
}

/// The old daemon's side: send copies of its listeners to the side socket at `path`, which must
/// be in `home`, named as [`Side::open`] names it, and listened on by `asker` (the pid of the unix
/// socket peer that asked). The kinds sent, in order.
pub(crate) fn hand(
    home: &Path,
    path: &Path,
    asker: u32,
    conns: bool,
) -> Result<Vec<&'static str>, String> {
    let name = path.file_name().and_then(|n| n.to_str()).unwrap_or_default();
    if path.parent() != Some(home) || !name.starts_with(SIDE_PREFIX) || !name.ends_with(".sock") {
        return Err(format!("{} is not a handover socket of this home", path.display()));
    }
    let offered = OFFERED.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let Some((unix, ws)) = offered.as_ref() else {
        return Err("no listener to hand over".into());
    };
    let stream = UnixStream::connect(path).map_err(|e| format!("{}: {e}", path.display()))?;
    let _ = stream.set_write_timeout(Some(SIDE_WITHIN));
    if peer_pid(&stream) != Some(asker) {
        return Err(format!("{} is not served by the asking pid {asker}", path.display()));
    }
    let mut sent = Vec::new();
    cmux_unix_socket::descriptor::send(&stream, UNIX, unix.as_raw_fd())
        .map_err(|e| format!("send the unix listener: {e}"))?;
    sent.push("unix");
    if let Some(ws) = ws {
        cmux_unix_socket::descriptor::send(&stream, WS, ws.as_raw_fd())
            .map_err(|e| format!("send the web listener: {e}"))?;
        sent.push("ws");
    }
    if let Some(egress) =
        OFFERED_EGRESS.lock().unwrap_or_else(std::sync::PoisonError::into_inner).as_ref()
    {
        cmux_unix_socket::descriptor::send(&stream, EGRESS, egress.as_raw_fd())
            .map_err(|e| format!("send the egress listener: {e}"))?;
        sent.push("egress");
    }
    if let Some(gateway) =
        OFFERED_MCP_GATEWAY.lock().unwrap_or_else(std::sync::PoisonError::into_inner).as_ref()
    {
        cmux_unix_socket::descriptor::send(&stream, MCP_GATEWAY, gateway.as_raw_fd())
            .map_err(|e| format!("send the mcp gateway listener: {e}"))?;
        sent.push("mcp-gateway");
    }
    HANDED_TO.store(asker, Ordering::SeqCst);
    if conns {
        *SUCCESSOR.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = Some(stream);
    }
    Ok(sent)
}

/// Copies of this daemon's listeners (the unix listener, the web listener, the egress proxy's),
/// with the kind each goes by: what a listener keeper holds across a restart
/// (`daemon/listener_keeper.rs`).
pub(crate) fn offered_for_keeper() -> Vec<(&'static [u8; 4], OwnedFd)> {
    let mut held = Vec::new();
    let offered = OFFERED.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    if let Some(unix) = offered.as_ref().and_then(|(unix, _)| unix.try_clone().ok()) {
        held.push((UNIX, unix));
    }
    if let Some(ws) = offered.as_ref().and_then(|(_, ws)| ws.as_ref()?.try_clone().ok()) {
        held.push((WS, ws));
    }
    drop(offered);
    let egress = OFFERED_EGRESS.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    if let Some(egress) = egress.as_ref().and_then(|fd| fd.try_clone().ok()) {
        held.push((EGRESS, egress));
    }
    held
}

/// The listener a kind names, as [`Side::read`] takes it.
pub(crate) fn add_received(received: &mut Received, kind: &[u8], fd: OwnedFd) {
    if kind == UNIX {
        received.unix = Some(UnixListener::from(fd));
    } else if kind == WS {
        received.ws = Some(std::net::TcpListener::from(fd));
    } else if kind == EGRESS {
        received.egress = Some(std::net::TcpListener::from(fd));
    } else if kind == MCP_GATEWAY {
        received.mcp_gateway = Some(std::net::TcpListener::from(fd));
    }
}

/// Whether a take-over start's shutdown params ask for the connections (`PARAM_CONNS`).
/// Also records whether it takes initialized ones too (`PARAM_INIT`), for [`takes_initialized`].
pub(crate) fn asked_conns(params: &serde_json::Value) -> bool {
    let on = |key| params.get(key).and_then(serde_json::Value::as_bool) == Some(true);
    let conns = on(PARAM_CONNS);
    INITIALIZED.store(conns && on(PARAM_INIT), Ordering::SeqCst);
    PROMPTS.store(conns && on(PARAM_INIT) && on(PARAM_PROMPTS), Ordering::SeqCst);
    conns
}

/// Whether the daemon that takes over takes the state of initialized connections.
pub(crate) fn takes_initialized() -> bool {
    takes_connections() && INITIALIZED.load(Ordering::SeqCst)
}

/// Whether the daemon that takes over answers prompts its connections still run (`PARAM_PROMPTS`).
pub(crate) fn takes_prompts() -> bool {
    takes_initialized() && PROMPTS.load(Ordering::SeqCst)
}

/// Whether the daemon that takes over asked for this one's plain connections too.
pub(crate) fn takes_connections() -> bool {
    handed_to_live()
        && SUCCESSOR.lock().unwrap_or_else(std::sync::PoisonError::into_inner).is_some()
}

/// The old daemon's side, at its stop: send the parked connections to the daemon that takes
/// over, and close the side socket, which tells it there are no more. How many went.
pub(crate) async fn hand_connections(parked: crate::server::conn_handover::Parked) -> usize {
    // A clone: the successor stays recorded while the connections settle and are captured, so
    // [`takes_connections`] and what reads it ([`takes_prompts`]) hold until the last is sent.
    let Some(stream) = SUCCESSOR
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .as_ref()
        .and_then(|s| s.try_clone().ok())
    else {
        return 0;
    };
    // A few bytes each into the side socket's buffer, bounded by its write timeout.
    let handed = crate::server::conn_handover::hand(parked, |fd, state| match state {
        None => cmux_unix_socket::descriptor::send(&stream, CONN, fd.as_raw_fd()),
        Some(state) => {
            use std::io::Write as _;
            let bytes = serde_json::to_vec(&state).map_err(std::io::Error::other)?;
            if bytes.len() > STATE_MAX {
                return Err(std::io::Error::other("a connection's state is too large to hand"));
            }
            cmux_unix_socket::descriptor::send(&stream, CONN_STATE, fd.as_raw_fd())?;
            let mut frame = (bytes.len() as u32).to_be_bytes().to_vec();
            frame.extend_from_slice(&bytes);
            (&stream).write_all(&frame)
        }
    })
    .await;
    // Both handles closed: the next daemon reads the end of the side socket, no more come.
    drop(SUCCESSOR.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take());
    handed
}

/// A connection the previous daemon handed over, with the state its initialized client had.
pub(crate) type HandedConn = (OwnedFd, Option<serde_json::Value>);

/// The new daemon's side, from the moment the side socket is accepted: read the connections the
/// old daemon sends on `side` until it closes it, and queue each for [`receive_connections`].
/// The descriptors are in this process before the old daemon exits, so its exit cannot end them
/// (a socket in flight read end of file on macOS once its sender was gone), and the new daemon's
/// start serves them as soon as it is ready instead of reading them then.
fn queue_connections(side: UnixStream) -> std::sync::mpsc::Receiver<HandedConn> {
    let (tx, rx) = std::sync::mpsc::channel();
    let _ = std::thread::Builder::new().name("conn-queue".into()).spawn(move || {
        let _ = side.set_read_timeout(Some(CONNS_WITHIN));
        while let Ok((kind, Some(fd))) = cmux_unix_socket::descriptor::receive(&side, 4) {
            let state = if kind.as_slice() == CONN_STATE {
                match read_state(&side) {
                    Some(state) => Some(state),
                    // The frame is unreadable, so nothing after it can be told apart: the
                    // connection is dropped (its client redials) and the rest is not read.
                    None => break,
                }
            } else if kind.as_slice() == CONN {
                None
            } else {
                continue;
            };
            if tx.send((fd, state)).is_err() {
                break;
            }
        }
    });
    rx
}

/// The new daemon's side, once it serves: give each queued connection to `serve`. A thread of its
/// own, so a daemon that stops meanwhile never waits for it.
pub(crate) fn receive_connections(
    queued: std::sync::mpsc::Receiver<HandedConn>,
    serve: impl Fn(tokio::net::UnixStream, Option<serde_json::Value>) + Send + 'static,
) {
    let runtime = tokio::runtime::Handle::current();
    let _ = std::thread::Builder::new().name("conn-handover".into()).spawn(move || {
        let mut served = 0usize;
        while let Ok((fd, state)) = queued.recv() {
            let stream = UnixStream::from(fd);
            if stream.set_nonblocking(true).is_err() {
                continue;
            }
            let _entered = runtime.enter();
            if let Ok(stream) = tokio::net::UnixStream::from_std(stream) {
                serve(stream, state);
                served += 1;
            }
        }
        if served > 0 {
            tracing::info!(served, "serving connections the previous daemon handed over");
        }
    });
}

/// One state frame after a `cst1` descriptor.
fn read_state(side: &UnixStream) -> Option<serde_json::Value> {
    use std::io::Read as _;
    let mut side = side;
    let mut len = [0u8; 4];
    side.read_exact(&mut len).ok()?;
    let len = u32::from_be_bytes(len) as usize;
    if len > STATE_MAX {
        return None;
    }
    let mut bytes = vec![0u8; len];
    side.read_exact(&mut bytes).ok()?;
    serde_json::from_slice(&bytes).ok()
}

/// The pid of the process at the other end of `stream`.
pub(crate) fn peer_pid(stream: &UnixStream) -> Option<u32> {
    let fd = stream.as_fd().as_raw_fd();
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
        let mut cred: libc::ucred = unsafe { std::mem::zeroed() };
        let mut len = size_of::<libc::ucred>() as libc::socklen_t;
        // SAFETY: a valid socket and an out buffer of the stated size.
        let rc = unsafe {
            libc::getsockopt(
                fd,
                libc::SOL_SOCKET,
                libc::SO_PEERCRED,
                (&raw mut cred).cast(),
                &raw mut len,
            )
        };
        (rc == 0).then(|| u32::try_from(cred.pid).ok()).flatten()
    }
    #[cfg(target_os = "macos")]
    {
        let mut pid: libc::pid_t = 0;
        let mut len = size_of::<libc::pid_t>() as libc::socklen_t;
        // SAFETY: a valid socket and an out buffer of the stated size.
        let rc = unsafe {
            libc::getsockopt(
                fd,
                libc::SOL_LOCAL,
                libc::LOCAL_PEERPID,
                (&raw mut pid).cast(),
                &raw mut len,
            )
        };
        (rc == 0).then(|| u32::try_from(pid).ok()).flatten()
    }
    #[cfg(not(any(target_os = "linux", target_os = "android", target_os = "macos")))]
    {
        let _ = fd;
        None
    }
}

/// The new daemon's side socket, open while it asks the old daemon to hand over.
pub(crate) struct Side {
    listener: UnixListener,
    path: PathBuf,
}

impl Side {
    /// A side socket in `home`, owner-only. `None` when it cannot be made (a home path too long
    /// for a socket): the take-over then goes on as before.
    pub(crate) fn open(home: &Path) -> Option<Side> {
        let path = home.join(format!("{SIDE_PREFIX}{}.sock", std::process::id()));
        if !cmux_unix_socket::fits(&path) {
            return None;
        }
        let _ = crate::home_fs::remove_file(&path);
        let listener = match UnixListener::bind(&path) {
            Ok(l) => l,
            Err(e) => {
                tracing::warn!("no listener handover: {}: {e}", path.display());
                return None;
            }
        };
        use std::os::unix::fs::PermissionsExt as _;
        let _ = crate::home_fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600));
        Some(Side { listener, path })
    }

    pub(crate) fn path(&self) -> &Path {
        &self.path
    }

    /// Receive the listeners the old daemon (`from`, its pid) said it sent (`kinds`), and keep
    /// them for this start ([`take_received`]). Anything wrong keeps none: this start binds.
    pub(crate) fn receive(self, kinds: &[String], from: Option<u32>) {
        if kinds.is_empty() {
            return;
        }
        match self.read(kinds.len(), from) {
            Ok(mut received) => {
                *RECEIVED_MCP_GATEWAY.lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
                    received.mcp_gateway.take();
                tracing::info!(
                    unix = received.unix.is_some(),
                    ws = received.ws.is_some(),
                    egress = received.egress.is_some(),
                    "the daemon this start takes over from handed it its listeners"
                );
                *RECEIVED.lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
                    Some(received);
            }
            Err(e) => tracing::warn!("the listener handover failed, binding instead: {e}"),
        }
    }

    fn read(&self, count: usize, from: Option<u32>) -> io::Result<Received> {
        self.listener.set_nonblocking(true)?;
        let deadline = Instant::now() + SIDE_WITHIN;
        let stream = loop {
            match self.listener.accept() {
                Ok((stream, _)) => break stream,
                Err(e) if e.kind() == io::ErrorKind::WouldBlock && Instant::now() < deadline => {
                    std::thread::sleep(Duration::from_millis(5));
                }
                Err(e) => return Err(e),
            }
        };
        stream.set_nonblocking(false)?;
        stream.set_read_timeout(Some(SIDE_WITHIN))?;
        // macOS reads the peer pid (and takes a read timeout) only while the sender's end is open:
        // once it closed, both fail (ENOTCONN, EINVAL). `hand` keeps its end open when asked for
        // the connections too, as every take-over start asks, until `hand_connections` late in
        // its stop. This start binds as before when that end is closed first: a sender that is
        // not asked for connections (a daemon from before `handConnections`), or a stop that
        // reaches `hand_connections` before this thread runs (a stall of milliseconds here).
        if from.is_some() && peer_pid(&stream) != from {
            return Err(io::Error::other("the handover came from another process"));
        }
        let mut received = Received::default();
        for _ in 0..count {
            let (kind, fd) = cmux_unix_socket::descriptor::receive(&stream, 4)?;
            let fd = fd.ok_or_else(|| io::Error::other("a handover message without a listener"))?;
            add_received(&mut received, &kind, fd);
        }
        received.conns = Some(queue_connections(stream));
        Ok(received)
    }
}

impl Drop for Side {
    fn drop(&mut self) {
        let _ = crate::home_fs::remove_file(&self.path);
    }
}

/// Whether this start holds the main socket's listener the daemon it took over from handed it
/// (not yet taken to serve): that daemon stopped accepting on it, so this start is now the only
/// one that can answer the socket.
pub(crate) fn holds_received_unix() -> bool {
    RECEIVED
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .as_ref()
        .is_some_and(|r| r.unix.is_some())
}

/// The listeners this start received, once: the daemon serves them instead of binding.
pub(crate) fn take_received() -> Received {
    RECEIVED.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take().unwrap_or_default()
}

/// The connections already queued when we verified the previous listener and the
/// listener itself for connections made between verification and the atomic rename.
pub(super) struct Backlog {
    early: Vec<UnixStream>,
    listener: UnixListener,
}

// More than the keeper's 4096-entry backlog, with room for interrupted accepts.
// A retained descriptor must not be able to hold startup here indefinitely.
const MAX_ACCEPTS: usize = 8192;

/// What the probe of the socket's path found.
enum Probed {
    /// The path leads to the handed listener.
    Ours,
    /// Neither yes nor no: the connect hung, or the queue stayed full.
    Unanswered(anyhow::Error),
}

/// A staged listener's bound name alone identifies only its folder. Verify that a
/// connection to this specific path arrives at the handed descriptor. Bind the client
/// in the new private staging directory so it can be recognized without writing a byte.
/// The connections accepted on the way go to `early`, whatever the answer.
/// An error means the path leads elsewhere, or cannot be connected to at all.
async fn verify_path(
    listener: &UnixListener,
    socket: &Path,
    probe: &Path,
    early: &mut Vec<UnixStream>,
) -> anyhow::Result<Probed> {
    let deadline = tokio::time::Instant::now() + SIDE_WITHIN;
    // Debug builds only: a probe that gets no answer, for the take-over test
    // (`tests/durable_agents/handoff_gap.rs`): its connect hangs, or the queue stays full.
    #[cfg(debug_assertions)]
    if let Some(mode) = std::env::var_os("ACPMUX_TEST_HANDOVER_PROBE") {
        if mode == "hang" {
            if let Err(e) = tokio::time::timeout_at(deadline, std::future::pending::<()>()).await {
                return Ok(Probed::Unanswered(e.into()));
            }
        }
        return Ok(Probed::Unanswered(io::Error::from(io::ErrorKind::WouldBlock).into()));
    }
    let mut connected = None;
    let mut busy = None;
    for _ in 0..MAX_ACCEPTS {
        match listener.accept() {
            Ok((stream, address))
                if connected.is_some()
                    && address.as_pathname() == Some(probe)
                    && peer_pid(&stream) == Some(std::process::id()) =>
            {
                return Ok(Probed::Ours);
            }
            Ok((stream, _)) => {
                early.push(stream);
                busy = None;
            }
            // Drain the queue before connecting. A racing dialer can fill it again.
            // Retry a busy probe only if this listener has since yielded another client.
            Err(e) if e.kind() == io::ErrorKind::WouldBlock && connected.is_none() => {
                if let Some(e) = busy {
                    return refused_or_full(e);
                }
                let client = tokio::net::UnixSocket::new_stream()?;
                client.bind(probe)?;
                let answer = match tokio::time::timeout_at(deadline, client.connect(socket)).await {
                    Ok(answer) => answer,
                    Err(e) => return Ok(Probed::Unanswered(e.into())),
                };
                match answer {
                    Ok(stream) => connected = Some(stream),
                    Err(e)
                        if matches!(
                            e.kind(),
                            io::ErrorKind::WouldBlock | io::ErrorKind::ConnectionRefused
                        ) =>
                    {
                        crate::home_fs::remove_file(probe)?;
                        busy = Some(e);
                    }
                    Err(e) => return Err(e.into()),
                }
            }
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
            Err(e)
                if matches!(
                    e.kind(),
                    io::ErrorKind::Interrupted | io::ErrorKind::ConnectionAborted
                ) =>
            {
                continue;
            }
            Err(e) => return Err(e.into()),
        }
    }
    anyhow::bail!("{} is no longer the handed listener", socket.display())
}

/// A queue that is still full says nothing about whose it is. Linux refuses a connect only where
/// nobody listens, so there a refusal is an answer: the path does not lead to our listener.
fn refused_or_full(e: io::Error) -> anyhow::Result<Probed> {
    if e.kind() == io::ErrorKind::ConnectionRefused && !cfg!(target_os = "macos") {
        return Err(e.into());
    }
    Ok(Probed::Unanswered(e.into()))
}

/// A same-process exec already has the right kernel peer PID. Across processes the old
/// listener still identifies its original owner or the keeper. Calling listen on that
/// descriptor again would give every copy the new daemon's identity. Instead, switch
/// the path to a new listener and drain the queued connections on the old one.
pub(super) async fn activate(
    socket: &Path,
    inherited: Option<tokio::net::UnixListener>,
    received: Option<UnixListener>,
) -> anyhow::Result<(tokio::net::UnixListener, Option<Backlog>)> {
    if let Some(listener) = inherited {
        return Ok((listener, None));
    }
    if let Some(listener) = received {
        match usable(listener, socket) {
            Ok(old) => {
                if !cfg!(any(target_os = "linux", target_os = "android", target_os = "macos")) {
                    return Ok((tokio::net::UnixListener::from_std(old)?, None));
                }
                if let Some(stage) = crate::server::replace_daemon_unix(socket)? {
                    let mut early = Vec::new();
                    match verify_path(&old, socket, &stage.probe(), &mut early).await? {
                        Probed::Ours => {
                            return Ok((stage.publish()?, Some(Backlog { early, listener: old })));
                        }
                        // The daemon before this one has stopped: ending here would leave nobody
                        // serving. Dials to the handed listener still name the process that made it.
                        Probed::Unanswered(why) => {
                            tracing::warn!(
                                "the probe of {} got no answer ({why:#}); keeping the handed listener",
                                socket.display()
                            );
                            let listener = old.try_clone()?;
                            return Ok((
                                tokio::net::UnixListener::from_std(old)?,
                                Some(Backlog { early, listener }),
                            ));
                        }
                    }
                }
                tracing::warn!(
                    "no room to stage {}, keeping the handed listener",
                    socket.display()
                );
                return Ok((tokio::net::UnixListener::from_std(old)?, None));
            }
            Err(why) => {
                tracing::warn!("the handed-over listener is not served ({why}); binding instead")
            }
        }
    }
    // Close an invalid copy before binding so it cannot answer the live socket check.
    Ok((crate::server::bind_daemon_unix(socket, listener_is_ours_or_gone).await?, None))
}

/// The path already names our fresh socket. Take only the old, nonblocking queue, using
/// the same peer checks as the ordinary accept loop for each connection.
pub(super) fn drain(backlog: Backlog, mut serve: impl FnMut(tokio::net::UnixStream)) {
    let Backlog { listener, early } = backlog;
    let mut register = |stream: UnixStream| match stream
        .set_nonblocking(true)
        .and_then(|()| tokio::net::UnixStream::from_std(stream))
    {
        Ok(stream) => serve(stream),
        Err(e) => tracing::warn!("registering a queued connection after handover: {e}"),
    };
    for stream in early {
        register(stream);
    }
    for _ in 0..MAX_ACCEPTS {
        let stream = match listener.accept() {
            Ok((s, _)) => s,
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => return,
            Err(e)
                if matches!(
                    e.kind(),
                    io::ErrorKind::Interrupted | io::ErrorKind::ConnectionAborted
                ) =>
            {
                continue;
            }
            Err(e) => {
                tracing::warn!("accepting a queued connection after handover: {e}");
                return;
            }
        };
        register(stream);
    }
    tracing::warn!("stopped draining an unusually large handed listener queue");
}

/// The received unix listener, ready to serve `socket`; else why not.
pub(crate) fn usable(listener: UnixListener, socket: &Path) -> Result<UnixListener, String> {
    if !serves_path(&listener, socket) {
        let bound =
            listener.local_addr().map(|a| format!("{a:?}")).unwrap_or_else(|e| e.to_string());
        return Err(format!("it is bound at {bound}, not {}", socket.display()));
    }
    if !socket.exists() {
        return Err(format!("{} is gone", socket.display()));
    }
    listener.set_nonblocking(true).map_err(|e| format!("set_nonblocking: {e}"))?;
    Ok(listener)
}

/// A received unix listener serves `socket` when it is bound at that path, or at the staging name
/// `server::bind_unix` binds it at before it renames it into place (`<dir>/.b<hex>/s`, `dir` the
/// socket's own folder): the kernel keeps the name a socket was bound at, so every listener the
/// daemon bound that way names its staging path. Comparing only the bound name refused every
/// handed listener, and the start that took over then bound again, met its own copy at the socket
/// and exited with "another acpmux daemon owns" (18 of 19 daemon deaths in one home, 11-24 to
/// 11-27).
pub(crate) fn serves_path(listener: &UnixListener, socket: &Path) -> bool {
    listener
        .local_addr()
        .ok()
        .and_then(|a| a.as_pathname().map(Path::to_path_buf))
        .is_some_and(|bound| super::same_path(&bound, socket) || staged_for(&bound, socket))
}

/// Whether `bound` is a staging name of `socket`: `s` in a `.b<hex>` folder beside it.
fn staged_for(bound: &Path, socket: &Path) -> bool {
    fn name(p: Option<&Path>) -> Option<&str> {
        p.and_then(Path::file_name).and_then(|n| n.to_str())
    }
    let stage = bound.parent();
    let hex = |n: &str| {
        n.strip_prefix(".b")
            .is_some_and(|h| !h.is_empty() && h.bytes().all(|b| b.is_ascii_hexdigit()))
    };
    name(Some(bound)) == Some("s")
        && name(stage).is_some_and(hex)
        && stage
            .and_then(Path::parent)
            .zip(socket.parent())
            .is_some_and(|(dir, want)| super::same_path(dir, want))
}

/// The pid of the daemon this start asked to hand over (0: none). Its listener may still answer a
/// connect for a moment after it gave up the lock, and that is no other daemon
/// (`server::bind_daemon_unix`).
static TOOK_OVER_FROM: AtomicU32 = AtomicU32::new(0);

pub(crate) fn note_took_over_from(pid: u32) {
    TOOK_OVER_FROM.store(pid, Ordering::SeqCst);
}

/// Whether the process listening behind a connect to this daemon's socket is no other daemon: this
/// process (a handed copy), the daemon it took over from (stopped: this start holds the lock), or
/// a process that no longer runs (a copy something else kept open).
pub(crate) fn listener_is_ours_or_gone(pid: u32) -> bool {
    pid == std::process::id() || pid == TOOK_OVER_FROM.load(Ordering::SeqCst) || !alive(pid)
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "listener_handover_tests.rs"]
mod tests;
