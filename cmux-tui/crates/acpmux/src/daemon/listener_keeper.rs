//! The daemon's listeners outlive a restart that stops it and starts the next one (2026-11-25: a
//! self-update's `systemctl --user restart acpmux.service` refused the vault egress proxy's port
//! for about 3 s, and four Claude Code subagents whose requests went through it died mid-turn;
//! RFD 0082 path 8: `acpmux daemon restart` removed the unix socket, and every client dial until
//! the next daemon bound it again failed with no such file, about 7 per restart).
//!
//! `daemon/listener_handover.rs` keeps the listen queues open across a `--take-over` start, which
//! overlaps the two daemons. A restart through systemd or launchd does not: the manager stops the
//! old daemon, then starts the new one, and nothing holds the ports in between. So a daemon that
//! stops for a restart without having handed its listeners on ([`start_for_next`]):
//!
//! 1. starts a keeper, `acpmux __hold-listeners`, with copies of the unix listener, the web
//!    listener and the egress proxy's listener as inherited descriptors. On Linux in a user service it starts under
//!    `systemd-run --user --scope`, so the unit's stop does not end it with the daemon (as agent
//!    hosts leave it, `agent_host/scope.rs`); elsewhere it is in its own session;
//! 2. stops accepting on the unix socket at once and stops as before, while the keeper starts; it
//!    reads that the keeper holds them inside its stop budget, before it closes any listener (at
//!    most [`READY_WITHIN`]; a keeper that has not said so by then is stopped), and leaves the
//!    socket file: the path stays bound to the same listening socket through the whole restart;
//! 3. a connect from then on waits in the kernel's queue, which the keeper's copy keeps open;
//! 4. the next daemon, holding the lock, takes them from the keeper's socket in the home
//!    ([`take_held`]) before it binds, adopts the unix listener (no unlink, no bind), and accepts
//!    what queued. A client that finds a keeper and no daemon holding the lock starts the next
//!    daemon at once instead of dialing into the queue ([`holds`]). The keeper then ends, or
//!    after [`HOLD_FOR`] with no daemon to take them: its copies close, it removes the socket
//!    file it kept (when that is still the one it held), and a connect fails, as before.
//!
//! The keeper only holds: `accept()` keeps no state, so nothing the daemon serves moves out of it.
//! A daemon that cannot start the keeper stops as before.

use std::ffi::OsString;
use std::io::{self, BufRead as _};
use std::os::fd::{AsFd as _, AsRawFd, FromRawFd as _, OwnedFd, RawFd};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use super::listener_handover::{self, Received};

/// The keeper's argument: `acpmux __hold-listeners HOME KIND=FD...`.
pub(crate) const HOLD_ARG: &str = "__hold-listeners";
/// The keeper's socket, in the home.
const HELD: &str = "listeners-held.sock";
/// How long a keeper holds the listeners for the next daemon.
// timeout: no daemon comes back (a `systemctl stop`, a failed start); its copies then close.
const HOLD_FOR: Duration = Duration::from_secs(30);
/// How long the stopping daemon waits for its keeper to hold.
// timeout: a keeper that never starts; the daemon then stops as before.
const READY_WITHIN: Duration = Duration::from_secs(2);
/// How long the next daemon waits on the keeper's socket.
// timeout: a keeper that stops mid-handover; the daemon then binds as before.
const TAKE_WITHIN: Duration = Duration::from_secs(3);
/// What the keeper prints once it holds.
const READY: &str = "held";

fn held_path(home: &Path) -> PathBuf {
    home.join(HELD)
}

/// Whether a keeper holds listeners for the next daemon of `home` now.
pub(crate) fn holds(home: &Path) -> bool {
    held_path(home).exists()
}

/// A keeper started for the next daemon, not yet known to hold ([`start_for_next`]).
pub(crate) struct Starting {
    child: cmux_process::Child,
    stdout: std::process::ChildStdout,
    kinds: Vec<&'static str>,
    unix: bool,
    started: Instant,
}

/// The stopping daemon's side: start a keeper with copies of its listeners, without waiting for
/// it. Whether it holds is read later, inside the stop's own budget ([`Starting::held`]): the
/// keeper starts while the stop runs, instead of before it (2026-12-12, lab run 48918490358: a
/// restart took 2717 ms against 2 s, every SIGTERM stop on the lab VM took 1.8-2.4 s with this
/// wait ahead of the stop, outside its 1 s budget).
pub(crate) fn start_for_next(home: &Path) -> Option<Starting> {
    let held = listener_handover::offered_for_keeper();
    if held.is_empty() || !cmux_unix_socket::fits(&held_path(home)) {
        return None;
    }
    let started = Instant::now();
    match start_keeper(home, &held, &crate::config::socket_path()) {
        Ok((child, stdout)) => Some(Starting {
            child,
            stdout,
            kinds: held.iter().map(|(kind, _)| kind_name(kind)).collect(),
            unix: held.iter().any(|(kind, _)| *kind == &UNIX),
            started,
        }),
        Err(e) => {
            tracing::warn!("no listener keeper, the ports close with this daemon: {e}");
            None
        }
    }
}

impl Starting {
    /// Whether it holds the unix listener (once it says so).
    pub(crate) fn offers_unix(&self) -> bool {
        self.unix
    }

    /// The kinds the keeper holds once it says so, by `deadline` (at most [`READY_WITHIN`] after
    /// it started); none when it did not, and then it is stopped: a keeper that said so after
    /// this daemon closed its listeners would hand dead ones to the next daemon.
    pub(crate) async fn held(self, deadline: tokio::time::Instant) -> Vec<&'static str> {
        let Starting { mut child, stdout, kinds, unix, started } = self;
        let left = deadline
            .saturating_duration_since(tokio::time::Instant::now())
            .min(READY_WITHIN.saturating_sub(started.elapsed()));
        let said = tokio::task::spawn_blocking(move || read_ready(stdout, left))
            .await
            .unwrap_or_else(|e| Err(io::Error::other(e)));
        let ms = started.elapsed().as_millis();
        match said {
            Ok(()) => {
                // The keeper (or `systemd-run`, which execs it) is reaped by whoever outlives
                // this daemon.
                child.detach("the keeper holds the listeners across this daemon's stop");
                listener_handover::mark_kept(unix);
                tracing::info!(
                    ?kinds,
                    ms,
                    "a listener keeper holds this daemon's ports for the next one"
                );
                kinds
            }
            Err(e) => {
                drop(child);
                tracing::warn!(ms, "no listener keeper, the ports close with this daemon: {e}");
                Vec::new()
            }
        }
    }
}

/// Waits up to `within` for the keeper's first line; Ok when it says it holds.
fn read_ready(stdout: std::process::ChildStdout, within: Duration) -> io::Result<()> {
    let mut pfd = libc::pollfd { fd: stdout.as_raw_fd(), events: libc::POLLIN, revents: 0 };
    let ms = i32::try_from(within.as_millis()).unwrap_or(i32::MAX);
    // SAFETY: one valid pollfd on a descriptor `stdout` keeps open for the call.
    let ready = unsafe { libc::poll(&mut pfd, 1, ms) };
    if ready <= 0 {
        return Err(io::Error::other("the keeper did not hold in time"));
    }
    let mut line = String::new();
    let _ = io::BufReader::new(stdout).read_line(&mut line);
    match line.trim() {
        READY => Ok(()),
        said => Err(io::Error::other(format!("the keeper said {said:?}"))),
    }
}

/// The unix listener's kind (`listener_handover::UNIX`).
const UNIX: [u8; 4] = *b"unix";

fn kind_name(kind: &[u8; 4]) -> &'static str {
    match kind {
        b"egrs" => "egress",
        b"ws\0\0" => "ws",
        _ => "unix",
    }
}

fn start_keeper(
    home: &Path,
    held: &[(&'static [u8; 4], OwnedFd)],
    socket: &Path,
) -> io::Result<(cmux_process::Child, std::process::ChildStdout)> {
    let exe = keeper_exe()?;
    let mut args: Vec<OsString> = vec![HOLD_ARG.into(), home.as_os_str().to_owned()];
    for (kind, fd) in held {
        args.push(format!("{}={}", kind_name(kind), fd.as_raw_fd()).into());
    }
    // The socket file the unix listener is bound at: the keeper removes it when no daemon came.
    // A keeper of an earlier build skips the word.
    if held.iter().any(|(kind, _)| *kind == &UNIX) {
        let mut word = OsString::from("socket=");
        word.push(socket.as_os_str());
        args.push(word);
    }
    let prefix = scope_prefix();
    let mut cmd = match prefix.as_deref().and_then(<[_]>::split_first) {
        Some((program, rest)) => {
            let mut cmd = cmux_process::Command::new(program);
            cmd.args(rest).arg(&exe);
            cmd
        }
        None => cmux_process::Command::new(&exe),
    };
    cmd.args(&args)
        .stdin(cmux_process::Stdio::null())
        .stdout(cmux_process::Stdio::piped())
        .stderr(cmux_process::Stdio::null())
        .new_session();
    // Each held descriptor reaches the keeper at the number its argument names.
    for (_, fd) in held {
        cmd.inherit_fd(fd.as_fd(), fd.as_raw_fd())?;
    }
    let mut child = cmd.spawn()?;
    let stdout = child.stdout.take().ok_or_else(|| io::Error::other("no keeper stdout"))?;
    Ok((child, stdout))
}

/// The binary the keeper runs: this daemon's own, even when an update replaced the file.
fn keeper_exe() -> io::Result<PathBuf> {
    #[cfg(target_os = "linux")]
    return Ok(PathBuf::from(format!("/proc/{}/exe", std::process::id())));
    #[cfg(not(target_os = "linux"))]
    std::env::current_exe()
}

/// `systemd-run --user --scope …` when this daemon runs in a user service unit, whose stop would
/// otherwise end the keeper with it.
fn scope_prefix() -> Option<Vec<OsString>> {
    #[cfg(target_os = "linux")]
    {
        let cgroup = std::fs::read_to_string("/proc/self/cgroup").ok()?;
        if !crate::agent_host::scope::in_user_service(&cgroup) {
            return None;
        }
        let runner = crate::session_scope::scope_runner()?;
        Some(vec![
            runner.into(),
            "--user".into(),
            "--scope".into(),
            "--quiet".into(),
            "--collect".into(),
            format!("--slice={}", crate::agent_host::scope::HOST_SLICE).into(),
            format!("--unit=acpmux-listener-keeper-{}.scope", std::process::id()).into(),
            "--".into(),
        ])
    }
    #[cfg(not(target_os = "linux"))]
    None
}

/// The next daemon's side: the listeners a keeper holds for this home, if one does.
pub(crate) fn take_held(home: &Path) -> Received {
    let path = held_path(home);
    let mut received = Received::default();
    if !path.exists() {
        return received;
    }
    let stream = match UnixStream::connect(&path) {
        Ok(stream) => stream,
        Err(_) => return received,
    };
    let _ = stream.set_read_timeout(Some(TAKE_WITHIN));
    while let Ok((kind, fd)) = cmux_unix_socket::descriptor::receive(&stream, 4) {
        if let Some(fd) = fd {
            listener_handover::add_received(&mut received, &kind, fd);
        }
    }
    tracing::info!(
        unix = received.unix.is_some(),
        ws = received.ws.is_some(),
        egress = received.egress.is_some(),
        "took the listeners a keeper held across the restart"
    );
    received
}

/// The keeper process: `acpmux __hold-listeners HOME KIND=FD...`.
pub fn main(args: &[OsString]) -> anyhow::Result<()> {
    let home = PathBuf::from(args.first().ok_or_else(|| anyhow::anyhow!("no home"))?);
    let mut held = Vec::new();
    let mut socket = None;
    for arg in args.get(1..).unwrap_or_default() {
        if let Some(path) = arg.as_encoded_bytes().strip_prefix(b"socket=") {
            // SAFETY: the bytes after an ASCII prefix of an OsStr's own encoding.
            socket =
                Some(PathBuf::from(unsafe { std::ffi::OsStr::from_encoded_bytes_unchecked(path) }));
            continue;
        }
        let arg = arg.to_string_lossy();
        let Some((kind, fd)) = arg.split_once('=') else { continue };
        let kind: &'static [u8; 4] = match kind {
            "egress" => b"egrs",
            "ws" => b"ws\0\0",
            "unix" => &UNIX,
            _ => continue,
        };
        let fd: RawFd = fd.parse()?;
        anyhow::ensure!(is_socket(fd), "descriptor {fd} is not a socket");
        // SAFETY: the daemon passed this descriptor to this process for it alone.
        let fd = unsafe { OwnedFd::from_raw_fd(fd) };
        // SAFETY: a valid descriptor this process owns.
        unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_SETFD, libc::FD_CLOEXEC) };
        widen_backlog(&fd);
        held.push((kind, fd));
    }
    // The socket file as the stopped daemon left it: removed at the end only while it is still
    // that one (a daemon that bound its own since owns the path).
    let kept_socket = socket
        .filter(|_| held.iter().any(|(kind, _)| *kind == &UNIX))
        .and_then(|path| file_id(&path).map(|id| (path, id)));
    let path = held_path(&home);
    let listener = bind_held(&path)?;
    {
        use std::io::Write as _;
        let mut out = io::stdout().lock();
        writeln!(out, "{READY}")?;
        out.flush()?;
    }
    // Nothing reads stdout any more: the daemon that read it has stopped.
    // SAFETY: closing this process's own stdout once, with nothing writing to it later.
    unsafe { libc::close(1) };
    let taken = serve(&listener, &held, HOLD_FOR);
    let _ = std::fs::remove_file(&path);
    if !taken
        && let Some((socket, id)) = kept_socket
        && file_id(&socket) == Some(id)
    {
        let _ = std::fs::remove_file(&socket);
    }
    Ok(())
}

/// Nothing accepts while the listener is held, so every connect of the handover waits in its
/// backlog; std binds with 128, which a busy few seconds can fill (a full backlog drops SYNs, and
/// the client retries for a second or more). Listening again on a listening socket only resizes
/// its queue, up to the kernel's somaxconn.
fn widen_backlog(fd: &OwnedFd) {
    // SAFETY: listen on a valid socket this process holds.
    unsafe { libc::listen(fd.as_raw_fd(), libc::SOMAXCONN.max(4096)) };
}

fn is_socket(fd: RawFd) -> bool {
    // SAFETY: fstat into a zeroed buffer of the right type.
    let mut stat: libc::stat = unsafe { std::mem::zeroed() };
    (unsafe { libc::fstat(fd, &raw mut stat) }) == 0
        && stat.st_mode & libc::S_IFMT == libc::S_IFSOCK
}

/// The file at `path` (not following a link), by device and inode.
fn file_id(path: &Path) -> Option<(u64, u64)> {
    use std::os::unix::fs::MetadataExt as _;
    std::fs::symlink_metadata(path).ok().map(|m| (m.dev(), m.ino()))
}

fn bind_held(path: &Path) -> io::Result<UnixListener> {
    let _ = std::fs::remove_file(path);
    let listener = UnixListener::bind(path)?;
    use std::os::unix::fs::PermissionsExt as _;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))?;
    Ok(listener)
}

/// Hand the held listeners to the first process that connects within `within`. Whether one did.
fn serve(listener: &UnixListener, held: &[(&'static [u8; 4], OwnedFd)], within: Duration) -> bool {
    let deadline = Instant::now() + within;
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return false;
        }
        let mut poll = libc::pollfd { fd: listener.as_raw_fd(), events: libc::POLLIN, revents: 0 };
        let ms = i32::try_from(left.as_millis()).unwrap_or(i32::MAX).max(1);
        // SAFETY: one valid pollfd.
        if unsafe { libc::poll(&raw mut poll, 1, ms) } <= 0 {
            continue;
        }
        let Ok((stream, _)) = listener.accept() else { continue };
        let _ = stream.set_write_timeout(Some(TAKE_WITHIN));
        for (kind, fd) in held {
            if cmux_unix_socket::descriptor::send(&stream, *kind, fd.as_raw_fd()).is_err() {
                break;
            }
        }
        return true;
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "listener_keeper_tests.rs"]
mod tests;
