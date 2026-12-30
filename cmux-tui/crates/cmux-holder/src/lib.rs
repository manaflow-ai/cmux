//! `cmux-holder`: one small process that holds every PTY of an install.
//!
//! The holder parses no terminal output. It keeps each PTY master in one
//! `poll` set, is the parent of each shell it starts, and keeps a byte ring
//! per terminal so a restarted daemon can catch up. The daemon keeps a dup of
//! every master (passed with `SCM_RIGHTS`), so a crash of either process
//! loses no shell: a new holder takes the masters back with [`wire::Kind::Adopt`],
//! a new daemon re-attaches from the rings. Design:
//! `plans/cmux-next/terminal-host-model-DESIGN.md`.

#![cfg(unix)]

pub mod client;
pub mod error_code;
pub mod holder;
pub mod link;
pub mod pty;
pub mod ring;
pub mod suspend;
pub mod wire;

pub use link::spawn_found_no_free_pty;
pub use pty::TEST_OPENPTY_FAILURES_ENV;

use std::io::{self, BufRead, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;

/// What the daemon asks the holder to start.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SpawnRequest {
    /// The terminal's 128-bit id.
    pub id: [u8; 16],
    pub cols: u16,
    pub rows: u16,
    pub px_w: u16,
    pub px_h: u16,
    pub cwd: Vec<u8>,
    pub argv: Vec<Vec<u8>>,
    /// `KEY=VALUE` entries; the child gets exactly these.
    pub env: Vec<Vec<u8>>,
}

impl SpawnRequest {
    /// The wire payload of a [`wire::Kind::Spawn`].
    pub fn encode(&self) -> Vec<u8> {
        let mut cap = 36usize.saturating_add(self.cwd.len());
        for arg in &self.argv {
            cap = cap.saturating_add(4).saturating_add(arg.len());
        }
        for entry in &self.env {
            cap = cap.saturating_add(4).saturating_add(entry.len());
        }
        let mut out = wire::Out::with_capacity(cap)
            .bytes(&self.id)
            .u16(self.cols)
            .u16(self.rows)
            .u16(self.px_w)
            .u16(self.px_h)
            .string(&self.cwd)
            .u32(u32::try_from(self.argv.len()).unwrap_or(u32::MAX));
        for arg in &self.argv {
            out = out.string(arg);
        }
        out = out.u32(u32::try_from(self.env.len()).unwrap_or(u32::MAX));
        for entry in &self.env {
            out = out.string(entry);
        }
        out.0
    }

    /// Decode a [`wire::Kind::Spawn`] payload.
    pub fn decode(payload: &[u8]) -> io::Result<Self> {
        let mut input = wire::In(payload);
        let id = input.array::<16>()?;
        let (cols, rows, px_w, px_h) = (input.u16()?, input.u16()?, input.u16()?, input.u16()?);
        let cwd = input.string()?.to_vec();
        let argc = (input.u32()?.min(4096)) as usize;
        let mut argv = Vec::with_capacity(argc.min(input.0.len() / 4));
        for _ in 0..argc {
            argv.push(input.string()?.to_vec());
        }
        let envc = (input.u32()?.min(65536)) as usize;
        let mut env = Vec::with_capacity(envc.min(input.0.len() / 4));
        for _ in 0..envc {
            env.push(input.string()?.to_vec());
        }
        Ok(Self { id, cols, rows, px_w, px_h, cwd, argv, env })
    }
}

/// One terminal a holder reports in its [`wire::Kind::Welcome`], with a dup
/// of its PTY master: a restarted daemon's custody copy.
#[derive(Debug)]
pub struct Listed {
    pub chan: u32,
    pub id: [u8; 16],
    pub pid: i32,
    /// Offset of the oldest output byte the holder still keeps.
    pub oldest: u64,
    /// Offset after the newest output byte.
    pub end: u64,
    pub exited: bool,
    /// The custody dup of the master (`None` from the holder's own encode).
    pub master: Option<std::os::fd::OwnedFd>,
    /// The custody dup of its output ring segment (`None` from a holder
    /// older than wire version 4, on a link below `wire::RING_VERSION` to
    /// this build's holder, or for a ring in private memory).
    pub ring: Option<std::os::fd::OwnedFd>,
}

impl Listed {
    pub(crate) fn encode(&self) -> Vec<u8> {
        wire::Out::with_capacity(37)
            .i32(self.pid)
            .u64(self.oldest)
            .u64(self.end)
            .u8(u8::from(self.exited))
            .bytes(&self.id)
            .0
    }

    /// Decode a LISTED frame; `fds` are the master, then the ring segment
    /// when its `flags` have [`wire::FLAG_RING`]. A LISTED without either
    /// one it says it passes is an error: the link is broken.
    pub(crate) fn decode(
        chan: u32,
        flags: u16,
        payload: &[u8],
        fds: Vec<std::os::fd::OwnedFd>,
    ) -> io::Result<Self> {
        let missing = || io::Error::new(io::ErrorKind::InvalidData, "a LISTED without its master");
        let mut input = wire::In(payload);
        let mut fds = fds.into_iter();
        let master = fds.next().ok_or_else(missing)?;
        let ring = if flags & wire::FLAG_RING != 0 {
            Some(fds.next().ok_or_else(|| {
                io::Error::new(io::ErrorKind::InvalidData, "a LISTED without its ring segment")
            })?)
        } else {
            None
        };
        Ok(Self {
            master: Some(master),
            ring,
            chan,
            pid: input.i32()?,
            oldest: input.u64()?,
            end: input.u64()?,
            exited: input.u8()? != 0,
            id: input.array::<16>()?,
        })
    }
}

/// How a terminal's child ended.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ExitStatus {
    Exited(i32),
    Signaled(i32),
    /// The child was adopted from a holder that died, so this holder is not
    /// its parent and cannot read its status.
    Unobserved,
}

impl ExitStatus {
    pub(crate) fn encode(self) -> (u8, i32) {
        match self {
            Self::Exited(code) => (0, code),
            Self::Signaled(signal) => (1, signal),
            Self::Unobserved => (2, 0),
        }
    }

    pub(crate) fn decode(kind: u8, code: i32) -> Self {
        match kind {
            0 => Self::Exited(code),
            1 => Self::Signaled(code),
            _ => Self::Unobserved,
        }
    }
}

/// The environment variable that carries the soft `RLIMIT_NOFILE` cmux
/// started with (the daemon raised its own): the holder gives it back to
/// every shell. The same name a spawned terminal host reads.
pub const NOFILE_SOFT_ENV: &str = "CMUX_TUI_HOST_NOFILE_SOFT";

/// The environment variable that gives a holder an orphan grace in
/// milliseconds: once no daemon was linked for that long it ends every
/// terminal (a DEV build's, debug build's or test's daemon sets it, as it
/// gives its terminal hosts one). Without it a holder takes
/// [`ABANDONED_GRACE`]. An environment variable, not an argument, so an
/// older holder that does not know it still starts.
pub const ORPHAN_GRACE_ENV: &str = "CMUX_HOLDER_ORPHAN_GRACE_MS";

/// The environment variable that names the session's `holder.token` file
/// (`<host root>/holder.token`). An orphaned holder whose file is gone or
/// names another token can never be linked again: it ends its terminals
/// after [`holder::UNADOPTABLE_GRACE`]. An environment variable, so an older
/// holder that does not know it still starts.
pub const TOKEN_FILE_ENV: &str = "CMUX_HOLDER_TOKEN_FILE";

/// A shorter [`holder::UNADOPTABLE_GRACE`] in milliseconds, for tests.
pub const UNADOPTABLE_GRACE_ENV: &str = "CMUX_HOLDER_UNADOPTABLE_GRACE_MS";

/// How long a holder or terminal host goes with no daemon before it ends its
/// terminals in every build, normal installs included. A replacement daemon
/// has this bounded window to adopt them after their owner dies. A running
/// daemon stays linked, so active terminals are unaffected. Leo, 2026-11-21:
/// dead owners must not leave terminal hosts behind for days.
pub const ABANDONED_GRACE: std::time::Duration = std::time::Duration::from_secs(10 * 60);

/// The orphan grace of a holder: [`ORPHAN_GRACE_ENV`] when set, at most
/// [`ABANDONED_GRACE`].
fn orphan_grace_from(value: Option<&str>) -> std::time::Duration {
    value
        .and_then(|value| value.trim().parse::<u64>().ok())
        .filter(|millis| *millis > 0)
        .map_or(ABANDONED_GRACE, |millis| {
            std::time::Duration::from_millis(millis).min(ABANDONED_GRACE)
        })
}

/// What `cmux-holder --version` prints: the program and the wire versions
/// it serves. A daemon starts a holder binary only when it reports this
/// shape (`cmux-holder wire MIN-MAX`) with a range it speaks. No build
/// identity, so the answer depends only on the wire range. The file itself
/// still differs between signed builds: release and nightly strip the
/// holder and re-sign it with a secure timestamp, so its SHA-256, and so its
/// content-addressed copy, is new in every signed build (a running holder
/// keeps its own locked copy; nothing breaks). Only unsigned builds of
/// unchanged holder code reuse one copy.
pub fn version_line() -> String {
    format!("cmux-holder wire {}-{}", wire::MIN_VERSION, wire::VERSION)
}

/// The wire range in a [`version_line`], `None` for any other answer.
pub fn parse_version_line(line: &str) -> Option<(u16, u16)> {
    let range = line.trim_end().strip_prefix("cmux-holder wire ")?;
    let (min, max) = range.split_once('-')?;
    let (min, max) = (min.parse().ok()?, max.parse().ok()?);
    (min <= max).then_some((min, max))
}

/// The lock file beside a content-addressed copy of the holder: each
/// process that runs the copy holds it shared, and a daemon deletes a copy
/// only when it can take it exclusively.
pub const IN_USE_LOCK: &str = "in-use.lock";

/// Run a holder process: `--socket PATH` (and `--idle-exit-ms N`, the idle
/// exit; default [`holder::IDLE_EXIT`]), the owner token as 64 hex
/// characters on stdin, `ready` on stdout once it listens. `--version`
/// prints [`version_line`]. Returns on a startup error, once it was idle
/// for its idle exit, or when launchd ends it (logout, shutdown).
pub fn serve(args: &[String]) -> io::Result<()> {
    // First, before any descriptor of the holder's own exists: nothing the
    // daemon inherited reaches a shell.
    pty::mark_inherited_close_on_exec();
    if args.first().is_some_and(|arg| arg == "--version") {
        let mut stdout = io::stdout().lock();
        writeln!(stdout, "{}", version_line())?;
        return stdout.flush();
    }
    hold_copy_in_use();
    // Key-press flow marks start here, before the first terminal (`CMUX_TRACE_FLOWS`).
    cmux_flow_trace::init();
    let mut args = args.iter().cloned();
    let mut socket = None;
    let mut idle_exit = None;
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--socket" => socket = args.next().map(PathBuf::from),
            // `<bundle>:<tag>@<daemon pid>`, as a terminal host's: only a
            // mark in the command line, so a teardown finds this tag's
            // holder after its daemon is gone (tag_teardown.py).
            "--owner" => {
                args.next().ok_or_else(|| invalid("--owner takes a value"))?;
            }
            "--idle-exit-ms" => {
                let millis = args.next().and_then(|value| value.parse::<u64>().ok());
                let millis = millis.ok_or_else(|| invalid("--idle-exit-ms takes milliseconds"))?;
                idle_exit = Some(std::time::Duration::from_millis(millis));
            }
            other => return Err(invalid(&format!("unknown argument {other}"))),
        }
    }
    let child_open_file_limit =
        std::env::var(NOFILE_SOFT_ENV).ok().and_then(|value| value.parse::<u64>().ok());
    let orphan_grace = orphan_grace_from(std::env::var(ORPHAN_GRACE_ENV).ok().as_deref());
    let token_file =
        std::env::var_os(TOKEN_FILE_ENV).filter(|value| !value.is_empty()).map(PathBuf::from);
    let socket = socket.ok_or_else(|| invalid("--socket PATH is required"))?;
    let mut line = String::new();
    io::stdin().lock().read_line(&mut line)?;
    let token = parse_token(line.trim()).ok_or_else(|| invalid("bad token on stdin"))?;

    // SAFETY: plain process-wide calls at startup, before any thread exists.
    // SIGTERM gets a handler in `Holder::new`: only launchd's ends the holder.
    unsafe {
        libc::setsid();
        for signal in [libc::SIGHUP, libc::SIGINT, libc::SIGTERM, libc::SIGPIPE, libc::SIGQUIT] {
            libc::signal(signal, libc::SIG_IGN);
        }
    }
    // A socket file nobody listens on is a dead holder's; a live one is not
    // ours to take.
    if socket.exists() {
        if UnixStream::connect(&socket).is_ok() {
            return Err(invalid("another holder serves this socket"));
        }
        std::fs::remove_file(&socket)?;
    }
    let listener = UnixListener::bind(&socket)?;
    let mut holder = holder::Holder::new(listener, token)?;
    holder.set_child_open_file_limit(child_open_file_limit);
    holder.set_orphan_grace(Some(orphan_grace));
    holder.set_token_file(token_file);
    if let Some(millis) =
        std::env::var(UNADOPTABLE_GRACE_ENV).ok().and_then(|value| value.trim().parse::<u64>().ok())
    {
        holder.set_unadoptable_grace(std::time::Duration::from_millis(millis));
    }
    if let Some(idle_exit) = idle_exit {
        holder.set_idle_exit(idle_exit);
    }
    let mut stdout = io::stdout().lock();
    stdout.write_all(b"ready\n")?;
    stdout.flush()?;
    drop(stdout);
    // Stdio no longer leads anywhere the holder needs.
    // SAFETY: replaces fds 0-2 with /dev/null at startup.
    unsafe {
        let null = libc::open(c"/dev/null".as_ptr(), libc::O_RDWR);
        if null >= 0 {
            libc::dup2(null, 0);
            libc::dup2(null, 1);
            libc::dup2(null, 2);
            if null > 2 {
                libc::close(null);
            }
        }
    }
    holder.run()
}

/// When this holder runs from a content-addressed copy (an
/// [`IN_USE_LOCK`] beside its executable), hold that lock shared for the
/// holder's whole life: the copy outlives every daemon that made it, as
/// long as a holder runs it. Best effort; the descriptor never reaches a
/// shell (close-on-exec).
fn hold_copy_in_use() {
    use std::os::unix::ffi::OsStrExt;
    let Some(lock) =
        std::env::current_exe().ok().and_then(|exe| exe.parent().map(|dir| dir.join(IN_USE_LOCK)))
    else {
        return;
    };
    let Ok(path) = std::ffi::CString::new(lock.as_os_str().as_bytes()) else { return };
    // SAFETY: opens a NUL-terminated path; the descriptor is kept open for
    // the life of the process on purpose (the lock lives with it).
    unsafe {
        let fd = libc::open(path.as_ptr(), libc::O_RDONLY | libc::O_CLOEXEC | libc::O_NOFOLLOW);
        if fd >= 0 && libc::flock(fd, libc::LOCK_SH) != 0 {
            libc::close(fd);
        }
    }
}

#[inline]
fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b.wrapping_sub(b'0')),
        b'a'..=b'f' => Some(b.wrapping_sub(b'a').wrapping_add(10)),
        b'A'..=b'F' => Some(b.wrapping_sub(b'A').wrapping_add(10)),
        _ => None,
    }
}

pub(crate) fn parse_token(hex: &str) -> Option<[u8; 32]> {
    let bytes = hex.as_bytes();
    if bytes.len() != 64 {
        return None;
    }
    let mut token = [0u8; 32];
    for (slot, pair) in token.iter_mut().zip(bytes.chunks_exact(2)) {
        let [hi_b, lo_b] = *pair else { return None };
        let hi = hex_nibble(hi_b)?;
        let lo = hex_nibble(lo_b)?;
        *slot = (hi << 4) | lo;
    }
    Some(token)
}

fn invalid(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message.to_string())
}

#[cfg(test)]
#[path = "tests.rs"]
mod tests;
