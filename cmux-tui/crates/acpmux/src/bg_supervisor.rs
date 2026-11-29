//! `__bg-supervisor`: every background task of one acpmux build on this machine, run by one
//! process on one thread. Leo, 2026-11-29: "fuck man you guys are part of the fucking cause. you
//! have 21 subagents and 33 bg commands" and "we need to improve cmux". A coordinator with 33
//! background commands had 33 `acpmux __bg-run` runners, each with four threads (a signal waiter,
//! a stop FIFO reader, an output reader and a blocking `waitid`) and a fifth per stop: the
//! process count, threads and memory grew with every task while each runner sat idle.
//!
//! What a task is stays [`bg_run`]'s: its lock, stop FIFO, output segments, record, mark, shell,
//! session and stop are the same files and the same steps, so the daemon's side (`hub/bg_tasks.rs`,
//! `hub/bg_notify.rs`'s lock watcher, `bg_registry.rs`) and every reader are unchanged. Only who
//! holds them changed: this process holds every task's lock and FIFO, reads every task's output
//! pipe and learns every leader's exit from one event loop (a tokio current-thread runtime):
//!
//! - Output: each task's pipe read end is non-blocking, readiness from epoll or kqueue.
//! - Exits: one SIGCHLD stream; each SIGCHLD has every running task look at its own leader with
//!   `waitid(WNOWAIT | WNOHANG)`, so a leader stays unreaped (its pid keeps the group id the
//!   task's) until the task's pipe ended, as before.
//! - Stops: a stop line on the FIFO, SIGTERM or SIGINT to this process (every task), or a start
//!   whose answer failed. The grace and SIGKILL are timers of the loop, not threads; only the
//!   process-tree reads (`tree::descendants`, `tree::marked`, which run `ps`) go to the blocking
//!   pool, and only while a stop runs.
//!
//! The daemon reaches it on a Unix socket beside its own ([`socket_for`]), named by the runner
//! binary (path, size and mtime), so a new build starts its own supervisor for new tasks while the
//! previous one keeps the tasks it runs and exits once it has none ([`IDLE`]). A start is one JSON
//! [`Spec`] line; the answer `{"pid": N}` comes once the task runs and its record is written, as
//! the runner's did. Where tasks move into scopes (Linux, `agent_host::scope`), the task starts
//! behind a gate (`Spec::gate`): its shell waits for one byte before it runs the command, the
//! daemon places the pid and writes `go`, so nothing the task starts escapes its scope; the
//! runner got the same by being placed before it read its spec.
//!
//! The supervisor leads a session of its own and outlives the daemon, as each runner did. The
//! daemon starts it when no supervisor answers, under the socket's lock (two starts race to one
//! listener; the loser says ready and exits). A start that cannot reach a supervisor, a socket
//! path past the Unix limit, or `ACPMUX_BG_SUPERVISOR=0` runs the task under its own `__bg-run`
//! as before ([`Unreached`]); `__bg-run` itself runs this same engine for its one task
//! ([`run_one`]), so a daemon of an older build that starts one still gets every step above.

use crate::bg_run::{self, GRACE, Record, Spec, Spool, TASK_MARK};
use anyhow::{Context as _, anyhow};
use std::cell::Cell;
use std::fs::File;
use std::io::Read as _;
use std::os::fd::{AsRawFd, OwnedFd};
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::time::Duration;
use tokio::io::unix::AsyncFd;
use tokio::sync::watch;

pub const SUPERVISE_ARG: &str = "__bg-supervisor";
/// How long a supervisor with no task and no start waits before it exits.
pub const IDLE: Duration = Duration::from_secs(60);
/// How often a stop's grace looks whether the task already ended.
const GRACE_LOOK: Duration = Duration::from_millis(20);
/// How long a start waits for its spec line, and for the daemon's `go` behind a gate.
const SPEC_WAIT: Duration = Duration::from_secs(10);
/// The most bytes a Unix socket path holds here (macOS: 104 with its NUL; Linux: 108).
const SOCKET_PATH_MAX: usize = 100;
/// The exit of a gated task whose gate closed before its `go`: the command never ran.
const GATE_CLOSED: i32 = 125;

/// What every task's loop hears: each SIGCHLD (a count), and a stop of every task.
#[derive(Clone)]
pub(crate) struct Wakes {
    chld: watch::Receiver<u64>,
    stop_all: watch::Receiver<bool>,
}

/// A task that runs: what its loop holds until it ended.
pub(crate) struct Started {
    spec: Spec,
    mark: String,
    lock: File,
    control: OwnedFd,
    spool: Spool,
    reader: OwnedFd,
    child: std::process::Child,
    record: Record,
    /// The gate's write end (`Spec::gate`): one byte lets the command run, closing it ends the
    /// task before it ran anything.
    gate: Option<OwnedFd>,
}

impl Started {
    pub(crate) fn pid(&self) -> u32 {
        self.child.id()
    }
    /// Let a gated task's command run.
    pub(crate) fn open_gate(&mut self) {
        if let Some(gate) = self.gate.take() {
            let mut file = File::from(gate);
            let _ = std::io::Write::write_all(&mut file, b"g");
        }
    }
    /// Close a gated task's gate unopened: its shell exits [`GATE_CLOSED`] without the command.
    pub(crate) fn close_gate(&mut self) {
        self.gate = None;
    }
}

fn set_nonblocking(fd: &impl AsRawFd) -> std::io::Result<()> {
    // SAFETY: fcntl on a descriptor the caller owns.
    unsafe {
        let flags = libc::fcntl(fd.as_raw_fd(), libc::F_GETFL);
        if flags < 0 || libc::fcntl(fd.as_raw_fd(), libc::F_SETFL, flags | libc::O_NONBLOCK) < 0 {
            return Err(std::io::Error::last_os_error());
        }
    }
    Ok(())
}

/// Hold the task's lock, make its FIFO and first segment, start its shell (behind a gate when
/// `spec.gate`) and write its record: `bg_run`'s start, step for step. A start that fails leaves
/// nothing behind but the lock it held.
pub(crate) fn start(spec: Spec, mark: String) -> anyhow::Result<Started> {
    use std::os::unix::process::CommandExt;
    let (dir, id) = (spec.dir.clone(), spec.id.clone());
    let lock = crate::home_fs::create_file(bg_run::lock_path(&dir, &id))?;
    // SAFETY: flock on a descriptor this process owns (close-on-exec: the task never holds it).
    if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        anyhow::bail!("task {id} already runs");
    }
    let ctl = bg_run::ctl_path(&dir, &id);
    let undo = || {
        let _ = crate::home_fs::remove_file(&ctl);
        let _ = crate::home_fs::remove_file(bg_run::segment_path(&dir, &id, 0));
    };
    let setup = || -> anyhow::Result<Started> {
        let _ = crate::home_fs::remove_file(&ctl);
        let c = std::ffi::CString::new(ctl.as_os_str().as_encoded_bytes())?;
        // SAFETY: mkfifo on a path this function owns.
        if unsafe { libc::mkfifo(c.as_ptr(), 0o600) } != 0 {
            return Err(std::io::Error::last_os_error().into());
        }
        // Read and write: the FIFO never reads as closed, and a stop's open finds a reader.
        let control: OwnedFd =
            crate::home_fs::OpenOptions::new().read(true).write(true).open(&ctl)?.into();
        let spool = Spool::create_with_retention(&dir, &id, spec.segment, spec.retain_all)?;
        let (reader, writer) = std::io::pipe()?;
        let shell = ["/bin/bash", "/bin/sh"].into_iter().find(|s| Path::new(s).exists());
        let shell = shell.unwrap_or("/bin/sh");
        let gate = if spec.gate { Some(std::io::pipe()?) } else { None };
        let mut cmd = match &gate {
            None => {
                let mut cmd = std::process::Command::new(shell);
                cmd.arg("-c").arg(&spec.command);
                cmd
            }
            // The gate's shell waits for its byte on fd 3, then becomes the task's shell (same
            // pid, so the record's pid and the group are the task's from the start).
            Some(_) => {
                let mut cmd = std::process::Command::new("/bin/sh");
                cmd.arg("-c")
                    .arg(format!(
                        "IFS= read -r _g <&3; [ $? -le 1 ] && [ -n \"$_g\" ] || exit {GATE_CLOSED}; \
                         unset _g; exec 3<&-; exec \"$0\" -c \"$1\""
                    ))
                    .arg(shell)
                    .arg(&spec.command);
                cmd
            }
        };
        // Exactly the env the daemon built (the agent's), never this process's own on top of
        // it, plus the task's mark.
        cmd.current_dir(&spec.cwd).env_clear().envs(&spec.env);
        cmd.env(TASK_MARK, &mark);
        cmd.stdin(std::process::Stdio::null()).stdout(writer.try_clone()?).stderr(writer);
        let gate_fd = gate.as_ref().map(|(r, _)| r.as_raw_fd());
        // SAFETY: setsid, signal, sigprocmask, dup2 and fcntl are async-signal-safe. The task
        // leads its own session and group, with SIGPIPE and SIGHUP at their defaults and no
        // signal blocked; a gate's read end lands on fd 3, open across the exec.
        unsafe {
            cmd.pre_exec(move || {
                if libc::setsid() < 0 {
                    return Err(std::io::Error::last_os_error());
                }
                libc::signal(libc::SIGPIPE, libc::SIG_DFL);
                libc::signal(libc::SIGHUP, libc::SIG_DFL);
                let empty: libc::sigset_t = std::mem::zeroed();
                libc::sigprocmask(libc::SIG_SETMASK, &empty, std::ptr::null_mut());
                if let Some(fd) = gate_fd {
                    if fd == 3 {
                        libc::fcntl(3, libc::F_SETFD, 0);
                    } else if libc::dup2(fd, 3) < 0 {
                        return Err(std::io::Error::last_os_error());
                    }
                }
                Ok(())
            });
        }
        let child = cmd.spawn()?;
        let gate = gate.map(|(_read, write)| OwnedFd::from(write));
        let pid = child.id();
        let record = Record {
            id: id.clone(),
            session_id: spec.session_id.clone(),
            command: spec.command.clone(),
            cwd: spec.cwd.to_string_lossy().into_owned(),
            pid,
            started_at: crate::store::now_ms(),
            generation: spec.generation.clone(),
            description: spec.description.clone(),
            notify: spec.notify,
            result_line: spec.result_line,
            subagent: spec.subagent.clone(),
            tool_call_id: spec.tool_call_id.clone(),
            ..Record::default()
        };
        let reader = OwnedFd::from(reader);
        set_nonblocking(&reader)?;
        set_nonblocking(&control)?;
        let mut started = Started {
            spec: spec.clone(),
            mark: mark.clone(),
            lock: lock.try_clone()?,
            control,
            spool,
            reader,
            child,
            record,
            gate,
        };
        if let Err(e) = bg_run::write_record(&dir, &started.record) {
            // Unrecorded, nothing could find it: it never runs its command (a gate closed), or
            // it is stopped at once by its caller.
            started.close_gate();
            return Err(anyhow!(e).context("write the task's record")).inspect_err(|_| {
                let _ = kill_unstarted(&mut started);
            });
        }
        Ok(started)
    };
    setup().inspect_err(|_| undo())
}

/// A start that failed after its shell ran: SIGKILL its group and reap it.
fn kill_unstarted(started: &mut Started) -> std::io::Result<()> {
    // SAFETY: the leader is this process's unreaped child, so its group id is the task's.
    unsafe { libc::killpg(started.pid() as i32, libc::SIGKILL) };
    started.child.wait().map(drop)
}

/// The task's tree outside its group, as `bg_run` signals it: what still runs under its leader
/// and what carries its mark (a process whose parent exited).
fn signal_tree(leader: u32, mark: &str, signal: libc::c_int) {
    use crate::agent_host::tree;
    let mut procs = tree::descendants(&[leader]);
    for p in tree::marked(TASK_MARK, mark) {
        if !procs.iter().any(|q| q.pid() == p.pid()) {
            procs.push(p);
        }
    }
    tree::signal_still_running(&procs, signal);
}

/// Whether no process carrying the task's mark still runs but its unreaped leader.
fn signal_tree_empty(leader: u32, mark: &str) -> bool {
    crate::agent_host::tree::marked(TASK_MARK, mark).iter().all(|p| p.pid() == leader)
}

async fn blocking<T: Send + 'static>(f: impl FnOnce() -> T + Send + 'static) -> Option<T> {
    tokio::task::spawn_blocking(f).await.ok()
}

/// Where a stop is.
enum Phase {
    Running,
    /// SIGTERM sent; SIGKILL at `deadline`, or once the task ended.
    Term {
        deadline: tokio::time::Instant,
    },
    /// SIGKILL sent; the wait for a pipe still held ends at `deadline`.
    Kill {
        deadline: tokio::time::Instant,
    },
    /// SIGKILL sent and nothing left to wait for but the leader's exit.
    Killed,
}

/// The task's loop: its output to its spool, its stop lines, its leader's exit, a stop and its
/// grace, then the reap and the record's end. `stop_now`: its start's answer failed.
pub(crate) async fn supervise(started: Started, mut wakes: Wakes, stop_now: bool) {
    let Started { spec, mark, lock, control, mut spool, reader, mut child, mut record, gate } =
        started;
    drop(gate);
    let (dir, id, own) = (spec.dir.clone(), spec.id.clone(), spec.generation.clone());
    let pid = child.id();
    let mut reader = match AsyncFd::new(reader) {
        Ok(fd) => Some(fd),
        Err(e) => {
            tracing::warn!("bg task {id}: output not watched: {e}");
            None
        }
    };
    let control = AsyncFd::new(control).ok();
    let mut buf = vec![0u8; 64 << 10];
    let mut line: Vec<u8> = Vec::new();
    let mut pipe_ended = reader.is_none();
    let mut failed = false;
    // The leader cannot be waited for: its group id is not known to be the task's, so nothing
    // signals it from here on.
    let mut unsignalable = false;
    let mut exited = match bg_run::leader_state(pid) {
        Ok(e) => e,
        Err(()) => {
            unsignalable = true;
            true
        }
    };
    let mut phase = Phase::Running;
    let mut stop_wanted = stop_now || *wakes.stop_all.borrow_and_update();
    loop {
        if stop_wanted {
            stop_wanted = false;
            if matches!(phase, Phase::Running) {
                record.stopped = true;
                let _ = bg_run::write_record(&dir, &record);
                if !unsignalable {
                    // SAFETY: the leader is unreaped (the reap waits for this stop), so the
                    // group is the task's.
                    unsafe { libc::killpg(pid as i32, libc::SIGTERM) };
                }
                let m = mark.clone();
                blocking(move || signal_tree(pid, &m, libc::SIGTERM)).await;
                phase = Phase::Term { deadline: tokio::time::Instant::now() + GRACE };
            }
        }
        // Up to the grace, and no longer than the task takes to end: once the leader exited, the
        // pipe ended and nothing of its tree still runs, SIGKILL goes at once.
        let kill_now = match phase {
            Phase::Term { deadline } => {
                tokio::time::Instant::now() >= deadline
                    || (pipe_ended && exited && {
                        let m = mark.clone();
                        blocking(move || signal_tree_empty(pid, &m)).await.unwrap_or(false)
                    })
            }
            _ => false,
        };
        if kill_now {
            if !unsignalable {
                // SAFETY: as for the SIGTERM above.
                unsafe { libc::killpg(pid as i32, libc::SIGKILL) };
            }
            let m = mark.clone();
            blocking(move || signal_tree(pid, &m, libc::SIGKILL)).await;
            phase = if pipe_ended {
                Phase::Killed
            } else {
                Phase::Kill { deadline: tokio::time::Instant::now() + GRACE }
            };
        }
        let give_up =
            matches!(phase, Phase::Kill { deadline } if tokio::time::Instant::now() >= deadline);
        let done = match phase {
            Phase::Running | Phase::Killed => exited && pipe_ended,
            Phase::Kill { .. } => exited && (pipe_ended || give_up),
            Phase::Term { .. } => false,
        };
        if done {
            break;
        }
        let wake_at = match phase {
            Phase::Term { deadline } => {
                Some(deadline.min(tokio::time::Instant::now() + GRACE_LOOK))
            }
            Phase::Kill { deadline } => Some(deadline),
            _ => None,
        };
        tokio::select! {
            ready = async { reader.as_ref().expect("reader while the pipe runs").readable().await },
                if !pipe_ended =>
            {
                let Ok(mut guard) = ready else {
                    pipe_ended = true;
                    continue;
                };
                loop {
                    let fd = guard.get_inner().as_raw_fd();
                    // SAFETY: read into a buffer this function owns from a descriptor it holds.
                    let n = unsafe { libc::read(fd, buf.as_mut_ptr().cast(), buf.len()) };
                    if n > 0 {
                        // A spool that fails is said in the record; the pipe is still read, so
                        // the task never blocks on it.
                        let data = buf.get(..n as usize).unwrap_or_default();
                        if !failed && let Err(e) = spool.write(data) {
                            failed = true;
                            record.output_error = Some(e.to_string());
                            let _ = bg_run::write_record(&dir, &record);
                        }
                        continue;
                    }
                    let err = std::io::Error::last_os_error();
                    if n < 0 && err.kind() == std::io::ErrorKind::Interrupted {
                        continue;
                    }
                    if n < 0 && err.kind() == std::io::ErrorKind::WouldBlock {
                        guard.clear_ready();
                    } else {
                        pipe_ended = true;
                    }
                    break;
                }
                if pipe_ended {
                    reader = None;
                    if matches!(phase, Phase::Kill { .. }) {
                        phase = Phase::Killed;
                    }
                }
            }
            ready = async { control.as_ref().expect("control fifo").readable().await },
                if control.is_some() =>
            {
                let Ok(mut guard) = ready else { continue };
                let mut small = [0u8; 256];
                loop {
                    let fd = guard.get_inner().as_raw_fd();
                    // SAFETY: as for the output read.
                    let n = unsafe { libc::read(fd, small.as_mut_ptr().cast(), small.len()) };
                    if n <= 0 {
                        let err = std::io::Error::last_os_error();
                        if n < 0 && err.kind() == std::io::ErrorKind::Interrupted {
                            continue;
                        }
                        guard.clear_ready();
                        break;
                    }
                    for &b in small.get(..n as usize).unwrap_or_default() {
                        if b != b'\n' {
                            // Bounded: an overlong line is dropped whole.
                            if line.len() <= bg_run::STOP_LINE_MAX {
                                line.push(b);
                            }
                            continue;
                        }
                        // Only a stop for this task's own folder generation stops it.
                        if !own.is_empty() && line == own.as_bytes() {
                            stop_wanted = true;
                        }
                        line.clear();
                    }
                }
            }
            changed = wakes.chld.changed(), if !exited => {
                if changed.is_err() {
                    // No SIGCHLD stream: look on a short timer instead.
                    tokio::time::sleep(GRACE_LOOK).await;
                }
                match bg_run::leader_state(pid) {
                    Ok(e) => exited = e,
                    Err(()) => {
                        unsignalable = true;
                        exited = true;
                    }
                }
            }
            changed = wakes.stop_all.changed() => {
                if changed.is_ok() && *wakes.stop_all.borrow_and_update() {
                    stop_wanted = true;
                } else if changed.is_err() {
                    std::future::pending::<()>().await;
                }
            }
            () = async {
                match wake_at {
                    Some(at) => tokio::time::sleep_until(at).await,
                    None => std::future::pending().await,
                }
            } => {}
        }
    }
    drop(reader);
    drop(control);
    let status = child.wait().ok();
    {
        use std::os::unix::process::ExitStatusExt;
        record.ended_at = Some(crate::store::now_ms());
        record.exit_code = status.and_then(|s| s.code());
        record.signal = status.and_then(|s| s.signal());
    }
    let _ = bg_run::write_record(&dir, &record);
    let _ = crate::home_fs::remove_file(bg_run::ctl_path(&dir, &id));
    drop(lock);
}

/// Every task's shared wakes: SIGCHLD counted, SIGTERM or SIGINT stops every task. SIGHUP is
/// taken and ignored (a task's shell gets it back at its default).
fn wakes() -> anyhow::Result<(Wakes, watch::Sender<bool>)> {
    use tokio::signal::unix::{SignalKind, signal};
    let (chld_tx, chld) = watch::channel(0u64);
    let (stop_tx, stop_all) = watch::channel(false);
    let mut sigchld = signal(SignalKind::child())?;
    let mut term = signal(SignalKind::terminate())?;
    let mut int = signal(SignalKind::interrupt())?;
    let mut hup = signal(SignalKind::hangup())?;
    tokio::task::spawn_local(async move {
        while sigchld.recv().await.is_some() {
            chld_tx.send_modify(|n| *n = n.wrapping_add(1));
        }
    });
    let stop = stop_tx.clone();
    tokio::task::spawn_local(async move {
        loop {
            tokio::select! {
                _ = term.recv() => { let _ = stop.send(true); }
                _ = int.recv() => { let _ = stop.send(true); }
                _ = hup.recv() => {}
            }
        }
    });
    Ok((Wakes { chld, stop_all }, stop_tx))
}

fn runtime() -> anyhow::Result<tokio::runtime::Runtime> {
    // One thread runs every task; the blocking pool serves only a stop's tree reads.
    Ok(tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .max_blocking_threads(2)
        .thread_keep_alive(Duration::from_secs(5))
        .build()?)
}

fn ignore_sigpipe_default_sigchld() {
    // A closed pipe is an error to see, never a death (the task gets SIGPIPE back, `start`).
    // SIGCHLD at its default, whatever was inherited: an ignored SIGCHLD would reap a leader by
    // itself and free its group id while this process still signals it.
    // SAFETY: setting signal dispositions before any thread starts.
    unsafe {
        libc::signal(libc::SIGPIPE, libc::SIG_IGN);
        libc::signal(libc::SIGCHLD, libc::SIG_DFL);
    }
}

/// `__bg-run`: one task, read as a spec line on stdin, answered on stdout, then supervised by
/// the same loop as the supervisor's tasks; the process ends with its task.
pub fn run_one() -> anyhow::Result<()> {
    use std::io::{BufRead, Write};
    let mut line = String::new();
    std::io::stdin().lock().read_line(&mut line)?;
    let mut spec: Spec = serde_json::from_str(&line)?;
    // A runner is placed before it reads its spec: it has no gate to open.
    spec.gate = false;
    ignore_sigpipe_default_sigchld();
    let mark = format!("{}-{}", std::process::id(), crate::store::now_ms());
    let rt = runtime()?;
    let local = tokio::task::LocalSet::new();
    local.block_on(&rt, async move {
        // Before the task starts, SIGTERM or SIGINT ends this runner (their default); from here
        // on they stop the task.
        let (mut wakes, _stop) = wakes()?;
        wakes.chld.borrow_and_update();
        let started = start(spec, mark)?;
        let answered = {
            let mut out = std::io::stdout().lock();
            writeln!(out, "{}", serde_json::json!({"pid": started.pid()}))
                .and_then(|()| out.flush())
        };
        supervise(started, wakes, answered.is_err()).await;
        anyhow::Ok(())
    })?;
    // crash-allow: the runner process ends with its task
    std::process::exit(0)
}

/// `__bg-supervisor SOCKET`: serve starts on SOCKET until no task runs for [`IDLE`].
pub fn main(args: &[String]) -> anyhow::Result<()> {
    use std::io::Write;
    let socket = PathBuf::from(args.get(1).context("usage: __bg-supervisor SOCKET")?);
    ignore_sigpipe_default_sigchld();
    let lock = crate::home_fs::create_file(socket.with_extension("lock"))?;
    // SAFETY: flock on a descriptor this process owns.
    if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        // Another supervisor of this build serves the socket, or is about to.
        println!("ready");
        return Ok(());
    }
    let _ = std::fs::remove_file(&socket);
    let listener = std::os::unix::net::UnixListener::bind(&socket)
        .with_context(|| format!("bind {}", socket.display()))?;
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&socket, std::fs::Permissions::from_mode(0o600))?;
    }
    listener.set_nonblocking(true)?;
    {
        let mut out = std::io::stdout().lock();
        writeln!(out, "ready")?;
        out.flush()?;
    }
    // The daemon's answer pipe closes now; nothing is printed after.
    if let Ok(null) = std::fs::OpenOptions::new().write(true).open("/dev/null") {
        // SAFETY: dup2 onto stdout, a descriptor this process owns.
        unsafe { libc::dup2(null.as_raw_fd(), 1) };
    }
    let rt = runtime()?;
    let local = tokio::task::LocalSet::new();
    local.block_on(&rt, serve(listener, &socket))?;
    let _ = std::fs::remove_file(&socket);
    drop(lock);
    Ok(())
}

async fn serve(listener: std::os::unix::net::UnixListener, socket: &Path) -> anyhow::Result<()> {
    let listener = tokio::net::UnixListener::from_std(listener)?;
    let (wakes, _stop) = wakes()?;
    let live = Rc::new(Cell::new(0usize));
    let seq = Rc::new(Cell::new(0u64));
    let mut stop_all = wakes.stop_all.clone();
    let mut stopping = false;
    loop {
        if stopping && live.get() == 0 {
            break;
        }
        let idle = live.get() == 0 && !stopping;
        tokio::select! {
            accepted = listener.accept(), if !stopping => {
                let Ok((stream, _)) = accepted else { continue };
                live.set(live.get() + 1);
                seq.set(seq.get() + 1);
                let (wakes, live, n) = (wakes.clone(), live.clone(), seq.get());
                tokio::task::spawn_local(async move {
                    serve_start(stream, wakes, n).await;
                    live.set(live.get() - 1);
                });
            }
            () = tokio::time::sleep(IDLE), if idle => break,
            changed = stop_all.changed(), if !stopping => {
                stopping = changed.is_err() || *stop_all.borrow_and_update();
            }
            // A task ended: look again whether any runs.
            () = tokio::time::sleep(Duration::from_secs(1)), if stopping || !idle => {}
        }
    }
    // Stop taking starts before the lock goes: a later start finds no listener and starts a
    // supervisor of its own.
    drop(listener);
    let _ = std::fs::remove_file(socket);
    Ok(())
}

/// One start: its spec line, the task's start, the answer, a gate's `go`, then its loop.
async fn serve_start(stream: tokio::net::UnixStream, mut wakes: Wakes, n: u64) {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt};
    let (read, mut write) = stream.into_split();
    let mut read = tokio::io::BufReader::new(read);
    let mut line = String::new();
    let spec = match tokio::time::timeout(SPEC_WAIT, read.read_line(&mut line)).await {
        Ok(Ok(_)) => serde_json::from_str::<Spec>(&line),
        _ => return,
    };
    let Ok(spec) = spec else { return };
    let mark = format!("{}-{}-{n}", std::process::id(), crate::store::now_ms());
    wakes.chld.borrow_and_update();
    let mut started = match start(spec, mark) {
        Ok(s) => s,
        Err(e) => {
            let answer = serde_json::json!({"error": format!("{e:#}")});
            let _ = write.write_all(format!("{answer}\n").as_bytes()).await;
            return;
        }
    };
    let answer = serde_json::json!({"pid": started.pid()});
    let mut answered = write.write_all(format!("{answer}\n").as_bytes()).await.is_ok();
    if started.gate.is_some() {
        line.clear();
        let go = tokio::time::timeout(SPEC_WAIT, read.read_line(&mut line)).await;
        if answered && matches!(go, Ok(Ok(_))) && line.trim() == "go" {
            started.open_gate();
        } else {
            answered = false;
            started.close_gate();
        }
    }
    drop(write);
    drop(read);
    // Unanswered, the task is stopped: nothing could find it.
    supervise(started, wakes, !answered).await;
}

/// Why a start did not reach a supervisor: the caller runs the task under its own runner.
#[derive(Debug)]
pub struct Unreached(pub anyhow::Error);

/// The supervisor's socket for tasks of `runner`: beside the daemon's own, named by the binary,
/// so each build has its own. None when it would pass the Unix limit, or `ACPMUX_BG_SUPERVISOR`
/// is `0`.
pub fn socket_for(runner: &crate::self_command::SelfCommand) -> Option<PathBuf> {
    if std::env::var("ACPMUX_BG_SUPERVISOR").is_ok_and(|v| v == "0") {
        return None;
    }
    let program = runner.program();
    let meta = std::fs::metadata(&program).ok();
    let mut key = program.as_os_str().as_encoded_bytes().to_vec();
    if let Some(meta) = &meta {
        use std::os::unix::fs::MetadataExt;
        key.extend_from_slice(&meta.len().to_le_bytes());
        key.extend_from_slice(&meta.mtime().to_le_bytes());
        key.extend_from_slice(&meta.mtime_nsec().to_le_bytes());
        key.extend_from_slice(&meta.ino().to_le_bytes());
    }
    let digest = ring::digest::digest(&ring::digest::SHA256, &key);
    let name: String = digest.as_ref()[..6].iter().map(|b| format!("{b:02x}")).collect();
    let path = crate::config::socket_path().with_file_name(format!("acpmux.bg-{name}.sock"));
    (path.as_os_str().len() <= SOCKET_PATH_MAX).then_some(path)
}

/// One supervisor start at a time from this daemon.
static LAUNCH: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

/// Start a supervisor on `socket` and wait for its `ready`.
async fn launch(runner: &crate::self_command::SelfCommand, socket: &Path) -> anyhow::Result<()> {
    use tokio::io::AsyncBufReadExt;
    let mut cmd = tokio::process::Command::from(
        runner.command(&[std::ffi::OsStr::new(SUPERVISE_ARG), socket.as_os_str()]),
    );
    cmd.stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(false);
    // SAFETY: setsid is async-signal-safe. The supervisor leads its own session, so it outlives
    // the daemon and is in no harness's group.
    unsafe {
        cmd.pre_exec(|| {
            if libc::setsid() < 0 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let mut child = cmd
        .spawn()
        .with_context(|| format!("start the task supervisor ({})", runner.program().display()))?;
    if let Some(pid) = child.id() {
        // Its own scope, as each runner had: a stop of the daemon's unit never ends it.
        crate::agent_host::scope::place_in(pid, None, crate::session_budget::TaskClass::Task).await;
    }
    let stdout = child.stdout.take().context("supervisor stdout")?;
    let mut ready = String::new();
    let read = tokio::time::timeout(
        Duration::from_secs(5),
        tokio::io::BufReader::new(stdout).read_line(&mut ready),
    )
    .await;
    tokio::spawn(async move {
        let _ = child.wait().await;
    });
    match read {
        Ok(Ok(_)) if ready.trim() == "ready" => Ok(()),
        Ok(Ok(_)) => Err(anyhow!("the task supervisor did not start")),
        Ok(Err(e)) => Err(e.into()),
        Err(_) => Err(anyhow!("the task supervisor did not answer in time")),
    }
}

async fn connect(socket: &Path) -> std::io::Result<tokio::net::UnixStream> {
    tokio::net::UnixStream::connect(socket).await
}

/// Reach this build's supervisor, starting it when none answers.
async fn reach(
    runner: &crate::self_command::SelfCommand,
    socket: &Path,
) -> Result<tokio::net::UnixStream, Unreached> {
    if let Ok(stream) = connect(socket).await {
        return Ok(stream);
    }
    let _one = LAUNCH.lock().await;
    if let Ok(stream) = connect(socket).await {
        return Ok(stream);
    }
    launch(runner, socket).await.map_err(Unreached)?;
    // A start that lost the race to another says ready before the winner listens.
    let mut last = None;
    for _ in 0..40 {
        match connect(socket).await {
            Ok(stream) => return Ok(stream),
            Err(e) => last = Some(e),
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    Err(Unreached(anyhow!(
        "no task supervisor at {}: {}",
        socket.display(),
        last.map(|e| e.to_string()).unwrap_or_default()
    )))
}

/// Start `spec`'s task on this build's supervisor: Ok once it runs and its record is written
/// (behind a gate, once placed in its scope); `Err(Ok(Unreached))` when no supervisor took it
/// (the caller runs it under its own runner), `Err(Err(e))` when one took it and it failed.
pub async fn start_on_supervisor(
    runner: &crate::self_command::SelfCommand,
    spec: &Spec,
    class: crate::session_budget::TaskClass,
    wait: Duration,
) -> Result<(), Result<Unreached, anyhow::Error>> {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt};
    let socket =
        socket_for(runner).ok_or_else(|| Ok(Unreached(anyhow!("no supervisor socket here"))))?;
    let mut spec = spec.clone();
    spec.gate = crate::agent_host::scope::moves();
    let line = serde_json::to_string(&spec).map_err(|e| Err(e.into()))?;
    // A supervisor that exits idle as this start reaches it closes the start unread: one more
    // try, with a supervisor of its own.
    for attempt in 0..2 {
        let stream = reach(runner, &socket).await.map_err(Ok)?;
        let (read, mut write) = stream.into_split();
        let mut read = tokio::io::BufReader::new(read);
        let mut answer = String::new();
        let exchange = tokio::time::timeout(wait, async {
            write.write_all(format!("{line}\n").as_bytes()).await?;
            read.read_line(&mut answer).await?;
            anyhow::Ok(())
        })
        .await;
        let unread = matches!(exchange, Ok(Ok(()))) && answer.is_empty();
        if unread
            && attempt == 0
            && bg_run::read_record(&spec.dir, &spec.id).is_none()
            && !matches!(
                crate::agent_host::liveness_of(&bg_run::lock_path(&spec.dir, &spec.id)),
                crate::agent_host::Liveness::Live
            )
        {
            continue;
        }
        match exchange {
            Ok(Ok(())) => {}
            Ok(Err(e)) => return Err(Err(e)),
            Err(_) => return Err(Err(anyhow!("the task supervisor did not answer in time"))),
        }
        let value: serde_json::Value = serde_json::from_str(answer.trim())
            .map_err(|_| Err(anyhow!("the task did not start")))?;
        if let Some(e) = value.get("error").and_then(|e| e.as_str()) {
            return Err(Err(anyhow!("{e}")));
        }
        let Some(pid) = value.get("pid").and_then(serde_json::Value::as_u64) else {
            return Err(Err(anyhow!("the task did not start")));
        };
        if spec.gate {
            // The task's scope joins its session's slice, which holds the session's total
            // (`session_total.rs`); the hosts slice when that is off or not made.
            let slice =
                crate::session_total::ensure(&spec.session_id, Duration::from_secs(2)).await;
            crate::agent_host::scope::place_in(pid as u32, slice, class).await;
            write.write_all(b"go\n").await.map_err(|e| Err(e.into()))?;
        }
        return Ok(());
    }
    Err(Ok(Unreached(anyhow!("the task supervisor closed the start unread"))))
}

#[cfg(test)]
#[path = "bg_supervisor_tests.rs"]
mod tests;
