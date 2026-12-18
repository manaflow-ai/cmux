//! The builder: `std::process::Command`'s shape, a spawn that passes on no
//! descriptor by accident.

use std::collections::BTreeMap;
use std::ffi::{OsStr, OsString};
use std::io;
#[cfg(unix)]
use std::os::fd::{BorrowedFd, OwnedFd, RawFd};
use std::path::{Path, PathBuf};
use std::process::{ExitStatus, Output};
use std::sync::mpsc;
use std::time::{Duration, Instant};

use crate::child::Child;
use crate::stdio::Stdio;

/// A process to start, as `std::process::Command`.
///
/// On macOS [`Command::spawn`] gives the child descriptors 0-2 and the ones
/// named with [`Command::inherit_fd`], and no other (the crate docs say why).
#[derive(Debug)]
pub struct Command {
    pub(crate) program: OsString,
    pub(crate) arg0: Option<OsString>,
    pub(crate) args: Vec<OsString>,
    pub(crate) env_clear: bool,
    /// `None`: removed.
    pub(crate) env: BTreeMap<OsString, Option<OsString>>,
    pub(crate) cwd: Option<PathBuf>,
    #[cfg(unix)]
    pub(crate) cwd_fd: Option<OwnedFd>,
    pub(crate) stdin: Option<Stdio>,
    /// [`Command::open_stdin_path`]: a path the child opens read-write as
    /// descriptor 0.
    pub(crate) stdin_path: Option<PathBuf>,
    pub(crate) stdout: Option<Stdio>,
    pub(crate) stderr: Option<Stdio>,
    pub(crate) process_group: Option<i32>,
    pub(crate) new_session: bool,
    /// macOS: the child is its own responsible process ([`Command::disclaim_responsibility`]).
    pub(crate) disclaim_responsibility: bool,
    #[cfg(unix)]
    pub(crate) nice_floor: Option<i32>,
    #[cfg(unix)]
    pub(crate) clear_darwin_bg: bool,
    #[cfg(unix)]
    pub(crate) reset_signals: bool,
    #[cfg(unix)]
    pub(crate) no_new_privs: bool,
    /// (descriptor, the number the child gets it at).
    #[cfg(unix)]
    pub(crate) inherit: Vec<(OwnedFd, RawFd)>,
    /// Windows process creation flags ([`Command::creation_flags`]).
    #[cfg(windows)]
    pub(crate) creation_flags: u32,
    /// Windows: the next spawn's job ends the tree when its handle closes
    /// ([`Command::spawn_owned`], `crate::job::Job::owned`).
    #[cfg(windows)]
    pub(crate) owned: bool,
}

impl Command {
    /// A command that runs `program` (a path, or a name looked up in the
    /// child's `PATH`).
    pub fn new(program: impl AsRef<OsStr>) -> Self {
        Self {
            program: program.as_ref().to_owned(),
            arg0: None,
            args: Vec::new(),
            env_clear: false,
            env: BTreeMap::new(),
            cwd: None,
            #[cfg(unix)]
            cwd_fd: None,
            stdin: None,
            stdin_path: None,
            stdout: None,
            stderr: None,
            process_group: None,
            new_session: false,
            disclaim_responsibility: false,
            #[cfg(unix)]
            nice_floor: None,
            #[cfg(unix)]
            clear_darwin_bg: false,
            #[cfg(unix)]
            reset_signals: false,
            #[cfg(unix)]
            no_new_privs: false,
            #[cfg(unix)]
            inherit: Vec::new(),
            #[cfg(windows)]
            creation_flags: 0,
            #[cfg(windows)]
            owned: false,
        }
    }

    /// Add one argument.
    pub fn arg(&mut self, arg: impl AsRef<OsStr>) -> &mut Self {
        self.args.push(arg.as_ref().to_owned());
        self
    }

    /// Add arguments.
    pub fn args<I, S>(&mut self, args: I) -> &mut Self
    where
        I: IntoIterator<Item = S>,
        S: AsRef<OsStr>,
    {
        self.args.extend(args.into_iter().map(|arg| arg.as_ref().to_owned()));
        self
    }

    /// The child's `argv[0]`, when it should differ from the program.
    pub fn arg0(&mut self, arg0: impl AsRef<OsStr>) -> &mut Self {
        self.arg0 = Some(arg0.as_ref().to_owned());
        self
    }

    /// Set one environment variable.
    pub fn env(&mut self, key: impl AsRef<OsStr>, value: impl AsRef<OsStr>) -> &mut Self {
        self.env.insert(key.as_ref().to_owned(), Some(value.as_ref().to_owned()));
        self
    }

    /// Set environment variables.
    pub fn envs<I, K, V>(&mut self, vars: I) -> &mut Self
    where
        I: IntoIterator<Item = (K, V)>,
        K: AsRef<OsStr>,
        V: AsRef<OsStr>,
    {
        for (key, value) in vars {
            self.env(key, value);
        }
        self
    }

    /// Remove one environment variable.
    pub fn env_remove(&mut self, key: impl AsRef<OsStr>) -> &mut Self {
        self.env.insert(key.as_ref().to_owned(), None);
        self
    }

    /// Start from an empty environment (the variables set after still apply).
    pub fn env_clear(&mut self) -> &mut Self {
        self.env_clear = true;
        self.env.clear();
        self
    }

    /// The child's working directory.
    pub fn current_dir(&mut self, dir: impl AsRef<Path>) -> &mut Self {
        self.cwd = Some(dir.as_ref().to_owned());
        #[cfg(unix)]
        {
            self.cwd_fd = None;
        }
        self
    }

    /// The child's working directory by open directory descriptor (zero-TOCTOU
    /// `posix_spawn_file_actions_addfchdir_np` on macOS, `fchdir` elsewhere).
    #[cfg(unix)]
    pub fn current_dir_fd(&mut self, fd: BorrowedFd<'_>) -> io::Result<&mut Self> {
        self.cwd_fd = Some(fd.try_clone_to_owned()?);
        self.cwd = None;
        Ok(self)
    }

    /// The child's stdin (default: inherit; `output` defaults to null).
    /// Replaces an earlier [`Command::open_stdin_path`].
    pub fn stdin(&mut self, stdio: impl Into<Stdio>) -> &mut Self {
        self.stdin = Some(stdio.into());
        self.stdin_path = None;
        self
    }

    /// Have the child open `path` read-write as its descriptor 0, and make
    /// its stdout and stderr copies of it (unless [`Command::stdout`] or
    /// [`Command::stderr`] set them). With [`Command::new_session`] and a
    /// terminal path (a PTY slave), that terminal becomes the child's
    /// controlling terminal: a session leader with none acquires the first
    /// terminal it opens (macOS and Linux). The shell spawn of a PTY uses it
    /// (`posix_spawn_file_actions_addopen` on 0, then `adddup2` 0 to 1 and 2
    /// on macOS). A failed open is the
    /// spawn's error. Replaces an earlier [`Command::stdin`].
    pub fn open_stdin_path(&mut self, path: impl AsRef<Path>) -> &mut Self {
        self.stdin_path = Some(path.as_ref().to_owned());
        self.stdin = None;
        self
    }

    /// The child's stdout (default: inherit; `output` defaults to piped).
    pub fn stdout(&mut self, stdio: impl Into<Stdio>) -> &mut Self {
        self.stdout = Some(stdio.into());
        self
    }

    /// The child's stderr (default: inherit; `output` defaults to piped).
    pub fn stderr(&mut self, stdio: impl Into<Stdio>) -> &mut Self {
        self.stderr = Some(stdio.into());
        self
    }

    /// Put the child in process group `pgid` (0: a new group led by the
    /// child), as `std::os::unix::process::CommandExt::process_group`.
    pub fn process_group(&mut self, pgid: i32) -> &mut Self {
        self.process_group = Some(pgid);
        self
    }

    /// Make the child the leader of a new session (`setsid`), with no
    /// controlling terminal.
    pub fn new_session(&mut self) -> &mut Self {
        self.new_session = true;
        self
    }

    /// macOS: the child becomes its own responsible process, so privacy
    /// permissions (Accessibility, Screen Recording) are checked against the
    /// child's code signature, never this process's or its launcher's
    /// (`responsibility_spawnattrs_setdisclaim`). The spawn fails when the
    /// system has no such call, rather than starting the child under this
    /// process's grants. Elsewhere it changes nothing.
    pub fn disclaim_responsibility(&mut self) -> &mut Self {
        self.disclaim_responsibility = true;
        self
    }

    /// Ensure the child starts at nice `>= min_nice` (never raising one already lower).
    /// On macOS uses `POSIX_SPAWN_START_SUSPENDED` + `setpriority` + `SIGCONT` (zero `fork`).
    #[cfg(unix)]
    pub fn nice_floor(&mut self, min_nice: i32) -> &mut Self {
        self.nice_floor = Some(min_nice);
        self
    }

    /// Clear **external** Darwin `PRIO_DARWIN_BG` (`TASK_POLICY_EXTERNAL`) before the child
    /// executes its first instruction (`POSIX_SPAWN_START_SUSPENDED` +
    /// `setpriority(PRIO_DARWIN_PROCESS, pid, 0)` + `SIGCONT`).
    ///
    /// XNU does not allow another process to clear an internal/self-set `PRIO_DARWIN_BG`
    /// (`setpriority(PRIO_DARWIN_PROCESS, 0, PRIO_DARWIN_BG)`) or an inherited `IOPOL_UTILITY`
    /// disk tier: callers that must spawn children at normal CPU/disk class must not enter
    /// self-set `PRIO_DARWIN_BG` or `IOPOL_UTILITY` before spawning them (see `agent_host::host`).
    /// No-op off macOS.
    #[cfg(unix)]
    pub fn clear_darwin_bg(&mut self) -> &mut Self {
        self.clear_darwin_bg = true;
        self
    }

    /// Reset SIGPIPE and SIGHUP to default and clear the signal mask before exec
    /// (already always done by macOS `posix_spawn` via `POSIX_SPAWN_SETSIGDEF`/`SETSIGMASK`).
    #[cfg(unix)]
    pub fn reset_signals(&mut self) -> &mut Self {
        self.reset_signals = true;
        self
    }

    /// Linux: set `PR_SET_NO_NEW_PRIVS` before exec so setuid binaries under the child gain no
    /// privileges. No-op off Linux.
    #[cfg(unix)]
    pub fn no_new_privs(&mut self) -> &mut Self {
        self.no_new_privs = true;
        self
    }

    /// Windows: the process creation flags (`CREATE_NO_WINDOW`, ...), as
    /// `std::os::windows::process::CommandExt::creation_flags`.
    #[cfg(windows)]
    pub fn creation_flags(&mut self, flags: u32) -> &mut Self {
        self.creation_flags = flags;
        self
    }

    /// Give the child a copy of `fd` at descriptor number `at` (3 or more:
    /// 0-2 are [`Command::stdin`], [`Command::stdout`], [`Command::stderr`]).
    /// The only way a descriptor other than 0-2 reaches the child.
    ///
    /// # Errors
    ///
    /// When `fd` cannot be duplicated (the builder keeps its own copy until
    /// the spawn).
    #[cfg(unix)]
    pub fn inherit_fd(&mut self, fd: BorrowedFd<'_>, at: RawFd) -> io::Result<&mut Self> {
        if at < 3 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "inherit_fd: 0-2 are set with stdin, stdout and stderr",
            ));
        }
        self.inherit.push((fd.try_clone_to_owned()?, at));
        Ok(self)
    }

    /// Start the child. Returns once it runs its program (an exec failure is
    /// this call's error). The streams and descriptors given are used up, as
    /// std does with a `Stdio` it owns.
    ///
    /// The child leads a process group of its own unless it was put in
    /// another ([`Command::process_group`] with a pgid) or this process has
    /// a controlling terminal (a command run from a shell: its children stay
    /// in the terminal's foreground group, so Ctrl-C reaches them as it
    /// reaches this process). A daemon has none, so its children lead their
    /// groups. [`Command::new_session`] makes it a leader too. A leader's
    /// drop ends what it started with it ([`Child`]).
    pub fn spawn(&mut self) -> io::Result<Child> {
        let asked = self.process_group;
        let leads_group = match asked {
            _ if self.new_session => true,
            Some(pgid) => pgid == 0,
            None if cfg!(unix) && !has_controlling_terminal() => {
                self.process_group = Some(0);
                true
            }
            None => false,
        };
        #[cfg(target_vendor = "apple")]
        let spawned = crate::spawn_apple::spawn(self);
        #[cfg(not(target_vendor = "apple"))]
        let spawned = self.spawn_std(leads_group);
        self.process_group = asked;
        let mut child = spawned?;
        child.set_leads_group(leads_group);
        Ok(child)
    }

    /// Run the child to its end with stdin null and stdout and stderr
    /// captured (unless set), as `std::process::Command::output`.
    pub fn output(&mut self) -> io::Result<Output> {
        if self.stdin.is_none() && self.stdin_path.is_none() {
            self.stdin = Some(Stdio::null());
        }
        for stream in [&mut self.stdout, &mut self.stderr] {
            if stream.is_none() {
                *stream = Some(Stdio::piped());
            }
        }
        self.spawn()?.wait_with_output()
    }

    /// Run the child to its end with every stream inherited (unless set) and
    /// return its status, as `std::process::Command::status`.
    pub fn status(&mut self) -> io::Result<ExitStatus> {
        self.spawn()?.wait()
    }

    /// [`Command::output`] with a bound: the child's status and what it wrote, or an
    /// [`io::ErrorKind::TimedOut`] error that names the program and the bound once it ran that
    /// long. At the bound the child's whole process group gets SIGTERM, then SIGKILL after
    /// [`crate::DROP_GRACE`], and is reaped off this thread (the [`Child`] drop). After the
    /// child exits, its output gets [`OUTPUT_DRAIN`] more to reach its end; a process it left
    /// behind that still holds a pipe is ended with the group, and the call fails naming it,
    /// so nothing the child started can hold this call either. The child leads a process
    /// group of its own unless [`Command::process_group`] put it in another.
    pub fn output_within(&mut self, limit: Duration) -> io::Result<Output> {
        if self.stdin.is_none() && self.stdin_path.is_none() {
            self.stdin = Some(Stdio::null());
        }
        for stream in [&mut self.stdout, &mut self.stderr] {
            if stream.is_none() {
                *stream = Some(Stdio::piped());
            }
        }
        let mut child = self.spawn_leading()?;
        let started = Instant::now();
        let (tx, rx) = mpsc::channel();
        let mut readers = 0;
        if let Some(pipe) = child.stdout.take() {
            read_to_end_on_thread(pipe, true, tx.clone());
            readers += 1;
        }
        if let Some(pipe) = child.stderr.take() {
            read_to_end_on_thread(pipe, false, tx.clone());
            readers += 1;
        }
        drop(tx);
        if !child.exited_within(limit)? {
            drop(child);
            return Err(self.past_bound(limit, "ran past its bound; its process group was ended"));
        }
        let (mut stdout, mut stderr) = (Vec::new(), Vec::new());
        let drain_end = Instant::now() + OUTPUT_DRAIN;
        for _ in 0..readers {
            match rx.recv_timeout(drain_end.saturating_duration_since(Instant::now())) {
                Ok((true, bytes)) => stdout = bytes?,
                Ok((false, bytes)) => stderr = bytes?,
                Err(_) => {
                    drop(child);
                    return Err(self.past_bound(
                        started.elapsed(),
                        "exited, but a process it started held its output open; its process group was ended",
                    ));
                }
            }
        }
        let status = child.wait()?;
        Ok(Output { status, stdout, stderr })
    }

    /// [`Command::status`] with a bound: the child's status, or an [`io::ErrorKind::TimedOut`]
    /// error naming the program and the bound, its whole process group ended as in
    /// [`Command::output_within`].
    pub fn status_within(&mut self, limit: Duration) -> io::Result<ExitStatus> {
        let mut child = self.spawn_leading()?;
        match child.wait_timeout(limit)? {
            Some(status) => Ok(status),
            None => {
                drop(child);
                Err(self.past_bound(limit, "ran past its bound; its process group was ended"))
            }
        }
    }

    /// Spawn with the child leading a process group of its own (unless one was asked for),
    /// so ending it at a bound ends what it started.
    fn spawn_leading(&mut self) -> io::Result<Child> {
        let asked = self.process_group;
        if asked.is_none() && !self.new_session {
            self.process_group = Some(0);
        }
        let spawned = self.spawn();
        self.process_group = asked;
        spawned
    }

    /// The error a bounded call returns: the program and its first argument, so the report
    /// names the call that did not end.
    fn past_bound(&self, after: Duration, what: &str) -> io::Error {
        let mut call = self.program.to_string_lossy().into_owned();
        if let Some(first) = self.args.first() {
            call.push(' ');
            call.push_str(&first.to_string_lossy());
        }
        io::Error::new(io::ErrorKind::TimedOut, format!("`{call}` {what} ({after:?})"))
    }

    /// The std path (Linux, Windows): the kernel makes every descriptor this
    /// process opens close-on-exec atomically, so nothing leaks.
    ///
    /// On Windows a child that leads its group (`contain`) starts suspended and
    /// runs once it is in a job of its own (`crate::job`), so ending it ends
    /// what it started.
    #[cfg(not(target_vendor = "apple"))]
    fn spawn_std(&mut self, contain: bool) -> io::Result<Child> {
        let mut command = std::process::Command::new(&self.program);
        command.args(&self.args);
        if self.env_clear {
            command.env_clear();
        }
        for (key, value) in &self.env {
            match value {
                Some(value) => command.env(key, value),
                None => command.env_remove(key),
            };
        }
        if let Some(dir) = &self.cwd {
            command.current_dir(dir);
        }
        #[cfg(unix)]
        let stdout_was_none = self.stdout.is_none();
        #[cfg(unix)]
        let stderr_was_none = self.stderr.is_none();
        if let Some(stdio) = self.stdin.take() {
            command.stdin(stdio.into_std());
        }
        if let Some(stdio) = self.stdout.take() {
            command.stdout(stdio.into_std());
        }
        if let Some(stdio) = self.stderr.take() {
            command.stderr(stdio.into_std());
        }
        #[cfg(unix)]
        let mut inherit_owned = std::mem::take(&mut self.inherit);
        #[cfg(unix)]
        let mut cwd_fd_owned = self.cwd_fd.take();
        #[cfg(unix)]
        let stdin_path_owned = self.stdin_path.take();
        #[cfg(windows)]
        let contain = contain || self.owned;
        #[cfg(windows)]
        let resume = contain && self.creation_flags & crate::job::CREATE_SUSPENDED == 0;
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            let flags = if contain {
                self.creation_flags | crate::job::CREATE_SUSPENDED
            } else {
                self.creation_flags
            };
            if flags != 0 {
                command.creation_flags(flags);
            }
        }
        #[cfg(unix)]
        let _ = contain;
        #[cfg(unix)]
        {
            use std::os::unix::process::CommandExt;
            if let Some(arg0) = &self.arg0 {
                command.arg0(arg0);
            }
            if let Some(pgid) = self.process_group {
                command.process_group(pgid);
            }
            if self.new_session
                || !inherit_owned.is_empty()
                || stdin_path_owned.is_some()
                || cwd_fd_owned.is_some()
                || self.nice_floor.is_some()
                || self.reset_signals
                || self.no_new_privs
            {
                use std::collections::BTreeSet;
                use std::os::fd::{AsRawFd, FromRawFd};
                // Relocate every inherited source FD (and `cwd_fd`) above all target FD numbers
                // BEFORE `pre_exec`, matching `spawn_apple.rs`, so sequential `dup2(src, target)`
                // calls can never clobber a later action's source descriptor.
                let mut targets: BTreeSet<RawFd> = [0, 1, 2].into_iter().collect();
                for &(_, at) in &inherit_owned {
                    targets.insert(at);
                }
                let floor = targets.iter().max().map_or(3, |max| max + 1);
                let dup_above = |fd: &OwnedFd| -> io::Result<OwnedFd> {
                    // SAFETY: F_DUPFD_CLOEXEC duplicates our owned fd at >= floor with FD_CLOEXEC.
                    let raw = unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_DUPFD_CLOEXEC, floor) };
                    if raw < 0 {
                        return Err(io::Error::last_os_error());
                    }
                    // SAFETY: `raw` is a freshly duplicated descriptor owned here.
                    Ok(unsafe { OwnedFd::from_raw_fd(raw) })
                };
                for (fd, _) in &mut inherit_owned {
                    if targets.contains(&fd.as_raw_fd()) {
                        *fd = dup_above(fd)?;
                    }
                }
                if let Some(fd) = cwd_fd_owned.as_mut()
                    && targets.contains(&fd.as_raw_fd())
                {
                    *fd = dup_above(fd)?;
                }

                // The std path has no posix_spawn file actions: setsid and
                // each inherited descriptor go in a pre_exec hook (only
                // async-signal-safe calls; the copies are kept alive until spawn returns).
                let new_session = self.new_session;
                let reset_signals = self.reset_signals;
                let no_new_privs = self.no_new_privs;
                let cwd_fd = cwd_fd_owned.as_ref().map(AsRawFd::as_raw_fd);
                let nice_floor = self.nice_floor;
                // (path, also onto 1, also onto 2): stdout and stderr not set
                // become copies of the opened descriptor.
                let stdin_path = match &stdin_path_owned {
                    Some(path) => Some((
                        std::ffi::CString::new(std::os::unix::ffi::OsStrExt::as_bytes(
                            path.as_os_str(),
                        ))
                        .map_err(|_| {
                            io::Error::new(io::ErrorKind::InvalidInput, "a NUL byte in a path")
                        })?,
                        stdout_was_none,
                        stderr_was_none,
                    )),
                    None => None,
                };
                let inherit: Vec<(RawFd, RawFd)> =
                    inherit_owned.iter().map(|(fd, at)| (fd.as_raw_fd(), *at)).collect();
                // SAFETY: setsid, open, dup2, fcntl, fchdir, getpriority, setpriority, sigemptyset,
                // and prctl are async-signal-safe and touch only the child's own state.
                unsafe {
                    command.pre_exec(move || {
                        if let Some(fd) = cwd_fd
                            && libc::fchdir(fd) < 0
                        {
                            return Err(io::Error::last_os_error());
                        }
                        if new_session && libc::setsid() < 0 {
                            return Err(io::Error::last_os_error());
                        }
                        if reset_signals {
                            libc::signal(libc::SIGPIPE, libc::SIG_DFL);
                            libc::signal(libc::SIGHUP, libc::SIG_DFL);
                            let mut empty: libc::sigset_t = std::mem::zeroed();
                            libc::sigemptyset(&mut empty);
                            libc::sigprocmask(libc::SIG_SETMASK, &empty, std::ptr::null_mut());
                        }
                        // After setsid: a terminal opened here becomes the
                        // controlling terminal of the new session.
                        if let Some((path, onto_out, onto_err)) = &stdin_path {
                            let fd = libc::open(path.as_ptr(), libc::O_RDWR);
                            if fd < 0 {
                                return Err(io::Error::last_os_error());
                            }
                            for (wanted, target) in [(true, 0), (*onto_out, 1), (*onto_err, 2)] {
                                if wanted && fd != target && libc::dup2(fd, target) < 0 {
                                    return Err(io::Error::last_os_error());
                                }
                            }
                            if fd > 2 {
                                libc::close(fd);
                            }
                        }
                        for &(fd, at) in &inherit {
                            let result = if fd == at {
                                libc::fcntl(fd, libc::F_SETFD, 0)
                            } else {
                                libc::dup2(fd, at)
                            };
                            if result < 0 {
                                return Err(io::Error::last_os_error());
                            }
                        }
                        if let Some(min_nice) = nice_floor {
                            #[cfg(target_os = "linux")]
                            let errno_ptr = libc::__errno_location();
                            #[cfg(not(target_os = "linux"))]
                            let errno_ptr: *mut libc::c_int = std::ptr::null_mut();
                            if !errno_ptr.is_null() {
                                *errno_ptr = 0;
                            }
                            let now = libc::getpriority(libc::PRIO_PROCESS, 0);
                            let get_ok = errno_ptr.is_null() || *errno_ptr == 0;
                            if get_ok && now < min_nice {
                                libc::setpriority(libc::PRIO_PROCESS, 0, min_nice);
                            }
                        }
                        #[cfg(target_os = "linux")]
                        if no_new_privs && libc::prctl(libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0 {
                            return Err(io::Error::last_os_error());
                        }
                        #[cfg(not(target_os = "linux"))]
                        let _ = no_new_privs;
                        Ok(())
                    });
                }
            }
        }
        #[cfg(unix)]
        let child = {
            let spawned = command.spawn();
            // Keep relocated descriptors alive across `command.spawn()`, then drop them.
            drop(inherit_owned);
            drop(cwd_fd_owned);
            spawned?
        };
        #[cfg(unix)]
        return Ok(Child::from_std(child));
        #[cfg(windows)]
        {
            let mut child = command.spawn()?;
            if !contain {
                return Ok(Child::from_std(child));
            }
            // An owned child without its job would not die with this process:
            // refuse it. A group leader's job the system refuses (none should
            // since Windows 8, which nests jobs) leaves it as before: ended alone.
            let job = if self.owned {
                match crate::job::Job::owned(&child) {
                    Ok(job) => Some(job),
                    Err(error) => {
                        let _ = child.kill();
                        let _ = child.wait();
                        return Err(error);
                    }
                }
            } else {
                crate::job::Job::contain(&child).ok()
            };
            if resume && let Err(error) = crate::job::resume(child.id()) {
                let _ = child.kill();
                let _ = child.wait();
                return Err(error);
            }
            let mut child = Child::from_std(child);
            child.set_job(job);
            Ok(child)
        }
    }
}

/// This process has a controlling terminal (`/dev/tty` opens).
pub(crate) fn has_controlling_terminal() -> bool {
    #[cfg(unix)]
    {
        // SAFETY: a constant path; the descriptor is closed at once.
        let fd = unsafe {
            libc::open(c"/dev/tty".as_ptr(), libc::O_RDONLY | libc::O_NOCTTY | libc::O_CLOEXEC)
        };
        if fd < 0 {
            return false;
        }
        // SAFETY: the descriptor just opened.
        unsafe { libc::close(fd) };
        true
    }
    #[cfg(not(unix))]
    {
        true
    }
}

/// How long a bounded call's output may take to reach its end after the child exited
/// ([`Command::output_within`]).
pub const OUTPUT_DRAIN: Duration = Duration::from_secs(2);

type Drained = (bool, io::Result<Vec<u8>>);

/// Read `pipe` to its end on a thread of its own and send the bytes, tagged stdout or not.
fn read_to_end_on_thread<R: io::Read + Send + 'static>(
    mut pipe: R,
    stdout: bool,
    tx: mpsc::Sender<Drained>,
) {
    std::thread::spawn(move || {
        let mut bytes = Vec::new();
        let read = pipe.read_to_end(&mut bytes).map(|_| bytes);
        let _ = tx.send((stdout, read));
    });
}

#[cfg(all(test, unix))]
mod unix_tests {
    use super::Command;
    use std::io::Read;
    use std::os::fd::{AsFd, AsRawFd, FromRawFd, OwnedFd, RawFd};

    /// When `cwd_fd`'s raw fd collides with an `inherit_fd` target fd, neither `fchdir` nor
    /// the inherited descriptor clobbers the other (both macOS `addfchdir_np` ordering and
    /// Linux `dup_above` relocation).
    #[test]
    fn current_dir_fd_and_inherit_fd_do_not_clobber_when_cwd_fd_equals_target_fd() {
        const TARGET: RawFd = 778;
        let dir = std::env::temp_dir().join(format!(
            "cmux-proc-cwd-collide-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let canonical = std::fs::canonicalize(&dir).unwrap();
        let dir_file = std::fs::File::open(&dir).unwrap();
        // Place the directory descriptor directly at TARGET so its raw fd collides with inherit_fd.
        // SAFETY: dup2 onto TARGET (unused by other tests) and mark close-on-exec.
        let colliding_cwd_fd = unsafe {
            assert_eq!(libc::dup2(dir_file.as_raw_fd(), TARGET), TARGET);
            assert_eq!(libc::fcntl(TARGET, libc::F_SETFD, libc::FD_CLOEXEC), 0);
            OwnedFd::from_raw_fd(TARGET)
        };
        drop(dir_file);
        let mut fds = [0; 2];
        // SAFETY: pipe fills two descriptors.
        assert_eq!(unsafe { libc::pipe(fds.as_mut_ptr()) }, 0);
        // SAFETY: two freshly created descriptors owned here.
        let (read, write) = unsafe { (OwnedFd::from_raw_fd(fds[0]), OwnedFd::from_raw_fd(fds[1])) };
        for fd in [read.as_raw_fd(), write.as_raw_fd()] {
            // SAFETY: F_SETFD on our owned pipe descriptors.
            assert_eq!(unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) }, 0);
        }

        let mut cmd = Command::new("python3");
        cmd.args([
            "-c",
            &format!("import os; print(os.getcwd()); os.write({TARGET}, b'ok-fd\\n')"),
        ]);
        cmd.cwd_fd = Some(colliding_cwd_fd);
        cmd.inherit_fd(write.as_fd(), TARGET).unwrap();
        drop(write);
        let out = cmd.output().unwrap();
        let _ = std::fs::remove_dir_all(&dir);
        assert!(out.status.success(), "stderr={}", String::from_utf8_lossy(&out.stderr));
        assert_eq!(String::from_utf8_lossy(&out.stdout).trim(), canonical.to_string_lossy());
        let mut inherited = String::new();
        std::fs::File::from(read).read_to_string(&mut inherited).unwrap();
        assert_eq!(inherited, "ok-fd\n");
    }
}
