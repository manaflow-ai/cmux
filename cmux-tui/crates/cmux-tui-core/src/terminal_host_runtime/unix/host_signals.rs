//! Termination signals sent to a terminal host (cx-6so.49, L0).
//!
//! A terminal host is the only process that holds its terminal's PTY
//! master: when it ends, the kernel hangs up the shell and its foreground
//! job. A host is therefore ended only by its owner's `Terminate` frame or
//! by its child's exit, never by a stray signal. `SIGTERM`, `SIGHUP`,
//! `SIGINT` and `SIGQUIT` (a plain `kill PID`, a `pkill -f` that matches the
//! bundle path, a cleanup sweep, a hangup of a former session), and the
//! other catchable signals whose default action ends or stops a process
//! ([`SURVIVED_SIGNALS`]), are recorded and otherwise ignored. `SIGKILL` cannot be caught; the owner then names
//! the loss from the missing exit record and these breadcrumbs.
//!
//! In a build with an orphan grace (tagged DEV, staging, debug; cx-t2sqm
//! D1), an orphaned host honors a plain `SIGTERM` from any sender
//! (cx-hostorphan): when no client stream is attached (its owner daemon is
//! gone and none adopted it), the host ends its terminal through the same
//! path as an owner's `Terminate`, so a throwaway build's host does not hold
//! its PTY until reboot. A normal install's host (no orphan grace) and a
//! host its daemon still serves keep the rule above: quitting or updating
//! cmux, a cleanup script or a `pkill` never ends a user's terminal
//! (cx-t2sqm.17).
//!
//! One sender is always honored: a `SIGTERM` from PID 1, the service manager
//! (launchd at logout, systemd stopping the unit or the machine, a container
//! init). The session is going away around the host, so the host ends its
//! terminal through the same bounded path as an owner's `Terminate` and
//! writes the exit record, instead of delaying the shutdown until the
//! manager's `SIGKILL` (systemd's stop timeout, 90 s by default).
//!
//! The handler is async-signal-safe: it stores the signal, the sender PID
//! (`SA_SIGINFO`) and the wall-clock time in a fixed table and writes one
//! byte to a non-blocking pipe. A writer thread appends each recorded signal
//! as one JSON line to `<terminal-id>.signals` next to the host's discovery
//! record once the host knows that path. The table is bounded
//! ([`MAX_RECORDED_SIGNALS`]); later signals are counted, not stored.
//!
//! The PTY child does not inherit any of this: handlers reset to the default
//! on `exec`, and `cmux_pty` resets these dispositions and the signal mask
//! before it execs the shell.

use cmux_scope::ThreadBuilderExt as _;
use std::fs::OpenOptions;
use std::io::Write;
use std::os::unix::fs::OpenOptionsExt;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicI64, AtomicU32, AtomicUsize, Ordering};
use std::sync::{Mutex, OnceLock};

/// The signals a host records and survives: every catchable signal whose
/// default action ends or stops the process (cx-0tgl LB), plus, on Linux,
/// the real-time signals ([`survived_signals`]). `SIGPIPE` stays ignored (the
/// Rust runtime's disposition), so a broken client socket fills no slot.
/// `SIGSEGV`, `SIGBUS`, `SIGILL`, `SIGFPE`, `SIGABRT`, `SIGTRAP` and `SIGSYS`
/// stay fatal: they report a bug in the host and must leave a crash report.
pub(crate) const SURVIVED_SIGNALS: [libc::c_int; 14] = [
    libc::SIGTERM,
    libc::SIGHUP,
    libc::SIGINT,
    libc::SIGQUIT,
    libc::SIGUSR1,
    libc::SIGUSR2,
    libc::SIGALRM,
    libc::SIGVTALRM,
    libc::SIGPROF,
    libc::SIGXCPU,
    libc::SIGXFSZ,
    libc::SIGTSTP,
    libc::SIGTTIN,
    libc::SIGTTOU,
];

/// [`SURVIVED_SIGNALS`] plus the platform's other default-terminating
/// signals. On Linux the real-time range starts at glibc's `SIGRTMIN()`,
/// above the signals it reserves for threads.
fn survived_signals() -> Vec<libc::c_int> {
    let mut signals = SURVIVED_SIGNALS.to_vec();
    #[cfg(target_os = "linux")]
    {
        signals.extend([libc::SIGIO, libc::SIGPWR, libc::SIGSTKFLT]);
        signals.extend(libc::SIGRTMIN()..=libc::SIGRTMAX());
    }
    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd"))]
    signals.push(libc::SIGEMT);
    signals
}

/// Recorded signals per host process; later ones are only counted.
pub(crate) const MAX_RECORDED_SIGNALS: usize = 32;

struct Slot {
    signal: AtomicI32,
    sender_pid: AtomicI32,
    /// The sender's real user id: still true after the sender exited.
    sender_uid: AtomicU32,
    at_ms: AtomicI64,
    /// Set last by the handler: the slot is complete.
    ready: AtomicI32,
}

static SLOTS: [Slot; MAX_RECORDED_SIGNALS] = [const {
    Slot {
        signal: AtomicI32::new(0),
        sender_pid: AtomicI32::new(0),
        sender_uid: AtomicU32::new(u32::MAX),
        at_ms: AtomicI64::new(0),
        ready: AtomicI32::new(0),
    }
}; MAX_RECORDED_SIGNALS];
static NEXT_SLOT: AtomicUsize = AtomicUsize::new(0);
static WAKE_WRITER: AtomicI32 = AtomicI32::new(-1);
static BREADCRUMBS: OnceLock<Breadcrumbs> = OnceLock::new();
static INSTALLED: OnceLock<()> = OnceLock::new();

struct Breadcrumbs {
    path: PathBuf,
    terminal_id: String,
    incarnation: String,
}

/// Where the next slot to append starts; guarded so one writer runs at once.
static WRITTEN: Mutex<usize> = Mutex::new(0);
/// Ends the host's terminal (an owner `Terminate`), once the host runs one.
static TERMINATE: OnceLock<Box<dyn Fn() + Send + Sync>> = OnceLock::new();
/// Set by the handler on a `SIGTERM` from PID 1, outside the slot table, so
/// a service-manager stop is honored after the table is full.
static SERVICE_STOP: AtomicBool = AtomicBool::new(false);
/// The terminal was asked to end for the service-manager stop.
static STOP_ACTED: AtomicBool = AtomicBool::new(false);
/// Set by the handler on any `SIGTERM`; the writer thread ends the
/// terminal when the host is orphaned ([`on_orphan_check`]).
static TERM_PENDING: AtomicBool = AtomicBool::new(false);
/// The terminal was asked to end for a `SIGTERM` to an orphaned host.
static ORPHAN_TERM_ACTED: AtomicBool = AtomicBool::new(false);
/// The slot of the `SIGTERM` that ended an orphaned host (`usize::MAX`:
/// none), so only that breadcrumb says `ended`.
static ORPHAN_TERM_SLOT: AtomicUsize = AtomicUsize::new(usize::MAX);
/// True when no client stream is attached (the owner daemon is gone).
static ORPHANED: OnceLock<Box<dyn Fn() -> bool + Send + Sync>> = OnceLock::new();
/// Dropped signals already summarized in the breadcrumb file.
static DROPPED_REPORTED: AtomicUsize = AtomicUsize::new(0);
/// A breadcrumb append failed (for example `EFBIG` past `RLIMIT_FSIZE`): stop
/// writing, so a failing write cannot raise `SIGXFSZ` again in a loop.
static BREADCRUMBS_FAILED: AtomicBool = AtomicBool::new(false);

/// A service-manager stop (`SIGTERM` from PID 1) ends the host; every other
/// recorded signal is survived.
pub(crate) fn honors(signal: libc::c_int, sender_pid: libc::pid_t) -> bool {
    signal == libc::SIGTERM && sender_pid == 1
}

/// What the signals thread runs when a descriptor it also waits on is
/// readable. True ends that wait.
pub(crate) type OnReadable = Box<dyn FnMut() -> bool + Send>;

/// One more descriptor the signals thread waits on, so a host's other
/// fd-only wait (its record directory watch) needs no thread of its own:
/// every open tab runs a host, so each host thread is paid a thousand
/// times (goal infinite-items-flat).
static ALSO_WATCHED: Mutex<Option<(libc::c_int, OnReadable)>> = Mutex::new(None);

/// Wait on `fd` on the signals thread: `on_readable` runs there each time
/// `fd` is readable (it must not block) until it returns true. `Err` gives
/// `on_readable` back when this process runs no signals thread (not a
/// host) or the one extra wait is taken; the caller then waits itself.
/// `fd` must stay open until `on_readable` returns true or the process
/// ends.
pub(crate) fn also_wait_on(fd: libc::c_int, on_readable: OnReadable) -> Result<(), OnReadable> {
    if INSTALLED.get().is_none() {
        return Err(on_readable);
    }
    {
        let mut watched = ALSO_WATCHED.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if watched.is_some() {
            return Err(on_readable);
        }
        *watched = Some((fd, on_readable));
    }
    // Wake the thread so its next poll includes `fd`. A wake with no
    // signal recorded acts on nothing (every action is flag-gated).
    let writer = WAKE_WRITER.load(Ordering::Acquire);
    if writer >= 0 {
        // SAFETY: one byte from a live buffer to the host's wake pipe.
        let _ = unsafe { libc::write(writer, [0u8].as_ptr().cast(), 1) };
    }
    Ok(())
}

/// The signals thread: acts on recorded signals when the handler wakes
/// it, and runs [`also_wait_on`]'s callback when that descriptor is
/// readable.
fn run_signal_thread(reader: libc::c_int) {
    let mut buffer = [0u8; 64];
    loop {
        let watched_fd = ALSO_WATCHED
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .as_ref()
            .map_or(-1, |(fd, _)| *fd);
        // A negative descriptor is skipped by poll.
        let mut fds = [
            libc::pollfd { fd: reader, events: libc::POLLIN, revents: 0 },
            libc::pollfd { fd: watched_fd, events: libc::POLLIN, revents: 0 },
        ];
        // SAFETY: two pollfds in a live array, no timeout.
        let ready = unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as libc::nfds_t, -1) };
        if ready < 0 {
            if std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            return;
        }
        if fds[1].revents != 0 {
            let mut watched =
                ALSO_WATCHED.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            if let Some((fd, on_readable)) = watched.as_mut()
                && *fd == watched_fd
            {
                // An error or a closed descriptor would report forever:
                // end that wait rather than spin.
                let broken = fds[1].revents & (libc::POLLERR | libc::POLLNVAL) != 0;
                if broken || on_readable() {
                    *watched = None;
                }
            }
        }
        if fds[0].revents == 0 {
            continue;
        }
        // SAFETY: reader is owned by this thread for the process lifetime.
        let count = unsafe { libc::read(reader, buffer.as_mut_ptr().cast(), buffer.len()) };
        if count == 0 {
            return;
        }
        if count < 0 && std::io::Error::last_os_error().kind() != std::io::ErrorKind::Interrupted {
            return;
        }
        // A service-manager stop first: naming senders reads /proc.
        act_on_service_manager_stop();
        act_on_orphan_term();
        flush();
    }
}

/// Register how the host ends its terminal on a service-manager stop.
pub(crate) fn on_service_manager_stop(terminate: Box<dyn Fn() + Send + Sync>) {
    let _ = TERMINATE.set(terminate);
    act_on_service_manager_stop();
}

/// Register how the host learns it is orphaned (no client stream). A
/// `SIGTERM` then ends its terminal.
pub(crate) fn on_orphan_check(orphaned: Box<dyn Fn() -> bool + Send + Sync>) {
    let _ = ORPHANED.set(orphaned);
}

/// A `SIGTERM` to an orphaned host ends its terminal; one to a host its
/// daemon serves is only recorded. Runs on the writer thread.
fn act_on_orphan_term() {
    if !TERM_PENDING.swap(false, Ordering::AcqRel) {
        return;
    }
    if ORPHANED.get().is_some_and(|orphaned| orphaned())
        && let Some(terminate) = TERMINATE.get()
        && !ORPHAN_TERM_ACTED.swap(true, Ordering::AcqRel)
    {
        // The newest recorded SIGTERM is the one acted on.
        let recorded = NEXT_SLOT.load(Ordering::Acquire).min(MAX_RECORDED_SIGNALS);
        if let Some(index) = (0..recorded).rev().find(|index| {
            SLOTS.get(*index).is_some_and(|slot| {
                slot.ready.load(Ordering::Acquire) == 1
                    && slot.signal.load(Ordering::Relaxed) == libc::SIGTERM
            })
        }) {
            ORPHAN_TERM_SLOT.store(index, Ordering::Release);
        }
        super::super::shared::host_state::mark_owner_gone();
        terminate();
    }
}

fn act_on_service_manager_stop() {
    if !SERVICE_STOP.load(Ordering::Acquire) {
        return;
    }
    match TERMINATE.get() {
        Some(terminate) if !STOP_ACTED.swap(true, Ordering::AcqRel) => terminate(),
        Some(_) => {}
        // A host with no terminal yet (standby, launching) just ends.
        // crash-allow: a service-manager stop of a host with no terminal.
        None if BREADCRUMBS.get().is_none() => std::process::exit(0),
        // A terminal is starting: act once its terminate is registered.
        None => {}
    }
}

/// The sender's real user id from an `SA_SIGINFO` record.
#[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd"))]
unsafe fn siginfo_uid(info: *mut libc::siginfo_t) -> u32 {
    // SAFETY: the caller passes the kernel's non-null siginfo.
    unsafe { (*info).si_uid }
}

/// The sender's real user id from an `SA_SIGINFO` record.
#[cfg(not(any(target_os = "macos", target_os = "ios", target_os = "freebsd")))]
unsafe fn siginfo_uid(info: *mut libc::siginfo_t) -> u32 {
    // SAFETY: the caller passes the kernel's non-null siginfo.
    unsafe { (*info).si_uid() }
}

#[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd"))]
unsafe fn errno_location() -> *mut libc::c_int {
    // SAFETY: returns this thread's errno slot.
    unsafe { libc::__error() }
}

#[cfg(not(any(target_os = "macos", target_os = "ios", target_os = "freebsd")))]
unsafe fn errno_location() -> *mut libc::c_int {
    // SAFETY: returns this thread's errno slot.
    unsafe { libc::__errno_location() }
}

extern "C" fn record_signal(
    signal: libc::c_int,
    info: *mut libc::siginfo_t,
    _context: *mut libc::c_void,
) {
    // SAFETY: only async-signal-safe calls follow (atomics, clock_gettime,
    // write); errno is restored before returning.
    unsafe {
        let errno = errno_location();
        let saved = *errno;
        let sender = if info.is_null() { 0 } else { (*info).si_pid() };
        let sender_uid = if info.is_null() { u32::MAX } else { siginfo_uid(info) };
        if honors(signal, sender) {
            SERVICE_STOP.store(true, Ordering::Release);
        } else if signal == libc::SIGTERM {
            TERM_PENDING.store(true, Ordering::Release);
        }
        let index = NEXT_SLOT.fetch_add(1, Ordering::AcqRel);
        if let Some(slot) = SLOTS.get(index) {
            let mut now = libc::timespec { tv_sec: 0, tv_nsec: 0 };
            libc::clock_gettime(libc::CLOCK_REALTIME, &mut now);
            let at_ms = now.tv_sec.saturating_mul(1000) + now.tv_nsec / 1_000_000;
            slot.signal.store(signal, Ordering::Relaxed);
            slot.sender_pid.store(sender, Ordering::Relaxed);
            slot.sender_uid.store(sender_uid, Ordering::Relaxed);
            slot.at_ms.store(at_ms, Ordering::Relaxed);
            slot.ready.store(1, Ordering::Release);
        }
        let writer = WAKE_WRITER.load(Ordering::Acquire);
        if writer >= 0 {
            let byte = 1u8;
            let _ = libc::write(writer, (&byte as *const u8).cast(), 1);
        }
        *errno = saved;
    }
}

fn cloexec_pipe() -> std::io::Result<(libc::c_int, libc::c_int)> {
    let mut fds = [-1; 2];
    // SAFETY: fds has room for the two descriptors pipe(2) returns.
    if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    for fd in fds {
        // SAFETY: fd was just returned by pipe(2) and is owned here.
        if unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) } == -1 {
            let error = std::io::Error::last_os_error();
            // SAFETY: both descriptors are owned here and closed once.
            unsafe {
                libc::close(fds[0]);
                libc::close(fds[1]);
            }
            return Err(error);
        }
    }
    // A full pipe must never block the handler.
    // SAFETY: fds[1] is owned here.
    unsafe {
        let flags = libc::fcntl(fds[1], libc::F_GETFL);
        libc::fcntl(fds[1], libc::F_SETFL, flags | libc::O_NONBLOCK);
    }
    Ok((fds[0], fds[1]))
}

/// Install the host's signal guard. Call once, in the host process, after
/// inherited descriptors are closed and before the PTY child starts.
pub(crate) fn install() -> anyhow::Result<()> {
    if INSTALLED.get().is_some() {
        return Ok(());
    }
    let (reader, writer) = cloexec_pipe()?;
    WAKE_WRITER.store(writer, Ordering::Release);
    std::thread::Builder::new()
        .name("terminal-host-signals".into())
        .stack_size(crate::terminal_host_runtime::shared::LIGHT_HOST_THREAD_STACK_BYTES)
        .spawn_erased(move || run_signal_thread(reader))?;
    // SAFETY: a zeroed sigaction with a valid SA_SIGINFO handler and an
    // empty mask; the signals are platform constants.
    unsafe {
        let mut action = std::mem::zeroed::<libc::sigaction>();
        action.sa_sigaction = record_signal as *const () as libc::sighandler_t;
        action.sa_flags = libc::SA_SIGINFO | libc::SA_RESTART;
        if libc::sigemptyset(&mut action.sa_mask) != 0 {
            return Err(std::io::Error::last_os_error().into());
        }
        for signal in survived_signals() {
            if libc::sigaction(signal, &action, std::ptr::null_mut()) != 0 {
                return Err(std::io::Error::last_os_error().into());
            }
        }
        // Whatever the launcher left, a host survives `SIGPIPE`; the PTY
        // child gets the default back before it execs.
        libc::signal(libc::SIGPIPE, libc::SIG_IGN);
    }
    let _ = INSTALLED.set(());
    Ok(())
}

/// Name the breadcrumb file once the host knows its identity, and write any
/// signal recorded before that.
pub(crate) fn set_breadcrumb_path(path: PathBuf, terminal_id: String, incarnation: String) {
    super::super::shared::host_crash::install(
        path.with_extension("crash"),
        &terminal_id,
        &incarnation,
    );
    let _ = BREADCRUMBS.set(Breadcrumbs { path, terminal_id, incarnation });
    flush();
}

fn flush() {
    let Some(breadcrumbs) = BREADCRUMBS.get() else { return };
    if BREADCRUMBS_FAILED.load(Ordering::Acquire) {
        return;
    }
    let mut written = WRITTEN.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let recorded = NEXT_SLOT.load(Ordering::Acquire);
    let mut lines = String::new();
    while *written < recorded.min(MAX_RECORDED_SIGNALS) {
        let Some(slot) = SLOTS.get(*written) else { break };
        if slot.ready.load(Ordering::Acquire) == 0 {
            break;
        }
        let sender_pid = slot.sender_pid.load(Ordering::Relaxed);
        let at_ms = slot.at_ms.load(Ordering::Relaxed);
        let sender_uid = slot.sender_uid.load(Ordering::Relaxed);
        let line = serde_json::json!({
            "terminal_id": breadcrumbs.terminal_id,
            "incarnation": breadcrumbs.incarnation,
            "signal": slot.signal.load(Ordering::Relaxed),
            "sender_pid": sender_pid,
            // Who sent it (cx-0tgl LA), read while the sender usually still
            // runs: an external killer is named in the loss line.
            "sender": u32::try_from(sender_pid).ok().and_then(|pid| {
                crate::process_identity::describe_sender(pid, u64::try_from(at_ms).unwrap_or(0))
            }),
            "sender_uid": (sender_uid != u32::MAX).then_some(sender_uid),
            "at_ms": at_ms,
            "action": if honors(
                slot.signal.load(Ordering::Relaxed),
                slot.sender_pid.load(Ordering::Relaxed),
            ) || ORPHAN_TERM_SLOT.load(Ordering::Acquire) == *written
            {
                "ended"
            } else {
                "ignored"
            },
        });
        lines.push_str(&line.to_string());
        lines.push('\n');
        *written += 1;
    }
    let dropped = recorded.saturating_sub(MAX_RECORDED_SIGNALS);
    let reported = DROPPED_REPORTED.load(Ordering::Acquire);
    if *written == MAX_RECORDED_SIGNALS && dropped > 0 && dropped >= reported.saturating_mul(2) {
        // Counted, not stored. A summary line each time the count doubles,
        // so frequent signals (a profiling timer, SIGXCPU) cannot grow the
        // file without bound.
        DROPPED_REPORTED.store(dropped, Ordering::Release);
        let line = serde_json::json!({
            "terminal_id": breadcrumbs.terminal_id,
            "incarnation": breadcrumbs.incarnation,
            "dropped": dropped,
        });
        lines.push_str(&line.to_string());
        lines.push('\n');
    }
    if lines.is_empty() {
        return;
    }
    if let Ok(mut file) = OpenOptions::new()
        .create(true)
        .append(true)
        .mode(0o600)
        .custom_flags(libc::O_CLOEXEC | libc::O_NOFOLLOW)
        .open(&breadcrumbs.path)
        && file.write_all(lines.as_bytes()).is_err()
    {
        BREADCRUMBS_FAILED.store(true, Ordering::Release);
    }
}

#[cfg(test)]
#[path = "host_signals_tests.rs"]
mod tests;
