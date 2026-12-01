//! `cmux-vmd-guest`: the agent inside each microVM. Listens on vsock port 52 and serves ping,
//! exec, read-file, write-file and set-clock, one framed request per connection (see `cmux_vmd::proto`),
//! file contents and exec output raw after the frame when the host asks for it.
//!
//! At start it applies the `cmux.ip6=ADDR/LEN,GW` and `cmux.dns=IP` kernel parameters the host
//! sets (IPv4 comes from the kernel's own `ip=`). Run it as root from the image's init.

use std::process::ExitCode;

#[cfg(target_os = "linux")]
fn main() -> ExitCode {
    let args: Vec<std::ffi::OsString> = std::env::args_os().collect();
    if args.get(1).is_some_and(|a| a == linux::RESET_EXEC_FLAG) {
        return linux::reset_and_exec(args.get(2..).unwrap_or_default());
    }
    match linux::run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("cmux-vmd-guest: {e}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(not(target_os = "linux"))]
fn main() -> ExitCode {
    eprintln!("cmux-vmd-guest runs only inside a Linux microVM");
    ExitCode::FAILURE
}

#[cfg(target_os = "linux")]
mod linux {
    use std::fs::File;
    use std::io::{self, Read, Write};
    use std::os::fd::FromRawFd;
    use std::os::unix::fs::PermissionsExt;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::time::{Duration, Instant};

    use base64::Engine as _;
    use base64::engine::general_purpose::STANDARD as B64;
    use cmux_process::{Command, Stdio};
    use cmux_vmd::proto::{GUEST_AGENT_PORT, GuestHealth, GuestRequest, GuestResponse, serve_one};

    /// `cmux-vmd-guest --oom-reset-exec PROGRAM ARGS..`: every exec goes through this shim, which
    /// puts the command back at the default OOM score before it becomes PROGRAM.
    pub const RESET_EXEC_FLAG: &str = "--oom-reset-exec";

    /// The agent is the last thing the guest kernel's OOM killer may pick: a build that eats the
    /// machine's memory is killed, and the agent lives to say so (and keeps answering the host's
    /// health pings). Its commands must not inherit that, or the kernel would have nothing to kill
    /// but the command anyway, only later; see [`reset_and_exec`].
    fn protect_from_oom() {
        if let Err(e) = std::fs::write("/proc/self/oom_score_adj", "-1000") {
            eprintln!("cmux-vmd-guest: oom_score_adj: {e}");
        }
    }

    pub fn reset_and_exec(argv: &[std::ffi::OsString]) -> std::process::ExitCode {
        use std::os::unix::ffi::OsStrExt as _;
        let _ = std::fs::write("/proc/self/oom_score_adj", "0");
        let Some(program) = argv.first() else {
            eprintln!("cmux-vmd-guest: {RESET_EXEC_FLAG} needs a program");
            return std::process::ExitCode::from(127);
        };
        let cstrs: Vec<std::ffi::CString> =
            match argv.iter().map(|a| std::ffi::CString::new(a.as_bytes())).collect() {
                Ok(v) => v,
                Err(e) => {
                    eprintln!("cmux-vmd-guest: bad argument: {e}");
                    return std::process::ExitCode::from(127);
                }
            };
        let Some(file) = cstrs.first() else {
            return std::process::ExitCode::from(127);
        };
        let mut ptrs: Vec<*const libc::c_char> = cstrs.iter().map(|c| c.as_ptr()).collect();
        ptrs.push(std::ptr::null());
        // SAFETY: execvp(3) with a NUL-terminated file name and a null-terminated argv of
        // NUL-terminated strings that outlive the call; it returns only on failure.
        unsafe { libc::execvp(file.as_ptr(), ptrs.as_ptr()) };
        let e = io::Error::last_os_error();
        eprintln!("cmux-vmd-guest: spawn {}: {e}", program.to_string_lossy());
        std::process::ExitCode::from(127)
    }

    pub fn run() -> io::Result<()> {
        protect_from_oom();
        apply_cmdline_network();
        let listener = vsock_listen(GUEST_AGENT_PORT)?;
        // One scoped thread per connection: the scope owns (and finally joins) every one.
        std::thread::scope(|s| {
            loop {
                // SAFETY: accept(2) on our listening socket; null address arguments are allowed.
                let fd = unsafe {
                    libc::accept4(
                        listener,
                        std::ptr::null_mut(),
                        std::ptr::null_mut(),
                        libc::SOCK_CLOEXEC,
                    )
                };
                if fd < 0 {
                    let e = io::Error::last_os_error();
                    if e.kind() == io::ErrorKind::Interrupted {
                        continue;
                    }
                    return Err(e);
                }
                // SAFETY: fd is a fresh connected socket that this File now owns.
                let conn = unsafe { File::from_raw_fd(fd) };
                s.spawn(move || serve(conn));
            }
        })
    }

    fn vsock_listen(port: u32) -> io::Result<libc::c_int> {
        // SAFETY: plain socket syscalls; the address struct is fully initialised before bind.
        unsafe {
            let fd = libc::socket(libc::AF_VSOCK, libc::SOCK_STREAM | libc::SOCK_CLOEXEC, 0);
            if fd < 0 {
                return Err(io::Error::last_os_error());
            }
            let mut addr: libc::sockaddr_vm = std::mem::zeroed();
            addr.svm_family = libc::AF_VSOCK as libc::sa_family_t;
            addr.svm_port = port;
            addr.svm_cid = libc::VMADDR_CID_ANY;
            let len = size_of::<libc::sockaddr_vm>() as libc::socklen_t;
            if libc::bind(fd, (&raw const addr).cast(), len) < 0 || libc::listen(fd, 128) < 0 {
                let e = io::Error::last_os_error();
                libc::close(fd);
                return Err(e);
            }
            Ok(fd)
        }
    }

    fn serve(mut conn: File) {
        let _ = serve_one(&mut conn, handle);
    }

    /// How long the first exec or file call waits for the guest's early boot.
    const LOCAL_FS_WAIT: Duration = Duration::from_secs(10);
    static LOCAL_FS_READY: AtomicBool = AtomicBool::new(false);

    /// Wait (once per boot, at most [`LOCAL_FS_WAIT`]) until systemd reaches `sysinit.target`.
    /// This agent answers its ping early in boot, so a create returns and the first exec or write
    /// can land before boot is done with `/tmp`. Two steps lose that write: tmpfs mounted over
    /// `/tmp` hides it (`local-fs.target`), and `systemd-tmpfiles-setup.service`, which runs after
    /// local-fs, empties `/tmp` (`D /tmp` in tmpfiles.d's `tmp.conf`, applied with `--remove`).
    /// `sysinit.target` is ordered after both (docs/findings/2026-11-29-sandbox-same-harness-bench.md
    /// in cmuxterm-hq). The unit's `After=local-fs.target` covers the mount only, and not on every
    /// image a host runs, so the agent checks for itself. Ping and set-clock do not wait: a boot's
    /// time to agent stays what it was. No systemd (no `/run/systemd/system`): nothing to wait on.
    fn wait_local_fs() {
        if LOCAL_FS_READY.load(Ordering::Acquire) {
            return;
        }
        if std::path::Path::new("/run/systemd/system").exists() {
            let end = Instant::now() + LOCAL_FS_WAIT;
            loop {
                let state = Command::new("systemctl")
                    .args(["show", "--property=ActiveState", "--value", "sysinit.target"])
                    .stdout(Stdio::piped())
                    .stderr(Stdio::null())
                    .output();
                let state = match state {
                    Ok(o) => String::from_utf8_lossy(&o.stdout).trim().to_owned(),
                    Err(_) => break, // no systemctl to ask
                };
                // `failed` is final too: a mount that will not come should not hold every call.
                if state == "active" || state == "failed" {
                    break;
                }
                if Instant::now() >= end {
                    eprintln!(
                        "cmux-vmd-guest: sysinit.target still {state:?} after {LOCAL_FS_WAIT:?}"
                    );
                    break;
                }
                std::thread::sleep(Duration::from_millis(10));
            }
        }
        LOCAL_FS_READY.store(true, Ordering::Release);
    }

    fn err(e: impl std::fmt::Display) -> GuestResponse {
        GuestResponse::Error { message: e.to_string() }
    }

    fn handle(req: GuestRequest, body: Vec<u8>) -> (GuestResponse, Vec<u8>) {
        if matches!(
            req,
            GuestRequest::Exec { .. }
                | GuestRequest::ReadFile { .. }
                | GuestRequest::WriteFile { .. }
                | GuestRequest::WriteFileRaw { .. }
        ) {
            wait_local_fs();
        }
        let plain = |r| (r, Vec::new());
        match req {
            GuestRequest::Ping => {
                plain(GuestResponse::Pong { uptime_ms: uptime_ms(), health: Some(health()) })
            }
            GuestRequest::ReadFile { path, raw } => match std::fs::read(&path) {
                Ok(data) if raw => (GuestResponse::FileRaw { len: data.len() as u64 }, data),
                Ok(data) => plain(GuestResponse::File { data: B64.encode(data) }),
                Err(e) => plain(err(format!("{path}: {e}"))),
            },
            GuestRequest::WriteFile { path, data, mode } => match B64.decode(data) {
                Ok(data) => plain(write_file(&path, &data, mode)),
                Err(e) => plain(err(e)),
            },
            GuestRequest::WriteFileRaw { path, mode, .. } => plain(write_file(&path, &body, mode)),
            GuestRequest::Exec { program, args, env, cwd, stdin, timeout_ms, raw_output } => {
                match exec(program, args, env, cwd, stdin, timeout_ms) {
                    Ok(o) if raw_output => {
                        let head = GuestResponse::ExecRaw {
                            exit_code: o.exit_code,
                            stdout_len: o.stdout.len() as u64,
                            stderr_len: o.stderr.len() as u64,
                            signal: o.signal,
                            oom_killed: o.oom_killed,
                            disk_full: o.disk_full,
                        };
                        let mut out = o.stdout;
                        out.extend_from_slice(&o.stderr);
                        (head, out)
                    }
                    Ok(o) => plain(GuestResponse::Exec {
                        exit_code: o.exit_code,
                        stdout: B64.encode(o.stdout),
                        stderr: B64.encode(o.stderr),
                        signal: o.signal,
                        oom_killed: o.oom_killed,
                        disk_full: o.disk_full,
                    }),
                    Err(e) => plain(e),
                }
            }
            GuestRequest::SetClock { unix_ns } => match set_clock(unix_ns) {
                Ok(stepped_ns) => plain(GuestResponse::Clock { stepped_ns }),
                Err(e) => plain(err(format!("set the clock: {e}"))),
            },
        }
    }

    fn write_file(path: &str, data: &[u8], mode: Option<u32>) -> GuestResponse {
        if let Some(parent) = std::path::Path::new(path).parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        match write_atomic(path, data, mode) {
            Ok(()) => GuestResponse::Ok,
            Err(e) => err(format!("{path}: {e}")),
        }
    }

    /// Steps `CLOCK_REALTIME` to `unix_ns`. A step, not a slew: the restored guest is behind by
    /// the whole time it was saved, and the step is what fires every `TFD_TIMER_CANCEL_ON_SET`
    /// waiter (cmux-host's clock-set wake). Returns how far the clock moved.
    fn set_clock(unix_ns: u64) -> io::Result<i64> {
        let mut was: libc::timespec = unsafe { std::mem::zeroed() };
        // SAFETY: clock_gettime writes one timespec into `was`.
        if unsafe { libc::clock_gettime(libc::CLOCK_REALTIME, &raw mut was) } != 0 {
            return Err(io::Error::last_os_error());
        }
        let was_ns = u64::try_from(was.tv_sec).unwrap_or(0) * 1_000_000_000
            + u64::try_from(was.tv_nsec).unwrap_or(0);
        let to = libc::timespec {
            tv_sec: libc::time_t::try_from(unix_ns / 1_000_000_000)
                .map_err(|_| io::Error::other("time out of range"))?,
            tv_nsec: (unix_ns % 1_000_000_000) as libc::c_long,
        };
        // SAFETY: clock_settime reads one fully initialised timespec.
        if unsafe { libc::clock_settime(libc::CLOCK_REALTIME, &raw const to) } != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(cmux_vmd::proto::clock_step_ns(was_ns, unix_ns))
    }

    /// Write through a temp file made with the final mode (a 0600 secret is never readable by
    /// others, not even for a moment), flushed to disk, then renamed over `path`: a reader sees
    /// the old file or the whole new one.
    fn write_atomic(path: &str, data: &[u8], mode: Option<u32>) -> io::Result<()> {
        use std::os::unix::fs::OpenOptionsExt;
        let tmp = format!("{path}.cmux-vmd-tmp");
        let result = (|| {
            let mut f = std::fs::OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .mode(mode.unwrap_or(0o644))
                .open(&tmp)?;
            // The umask may have narrowed the mode at create, and a stale temp keeps its own.
            if let Some(m) = mode {
                f.set_permissions(std::fs::Permissions::from_mode(m))?;
            }
            f.write_all(data)?;
            f.sync_all()?;
            std::fs::rename(&tmp, path)
        })();
        if result.is_err() {
            let _ = std::fs::remove_file(&tmp);
        }
        result
    }

    /// What a finished command left: its exit, the facts the agent is told, and its output.
    struct ExecOut {
        exit_code: i32,
        signal: Option<i32>,
        oom_killed: bool,
        disk_full: bool,
        stdout: Vec<u8>,
        stderr: Vec<u8>,
    }

    fn exec(
        program: String,
        args: Vec<String>,
        env: Vec<(String, String)>,
        cwd: Option<String>,
        stdin: String,
        timeout_ms: u64,
    ) -> Result<ExecOut, GuestResponse> {
        let stdin = B64.decode(stdin).map_err(err)?;
        // Through the reset shim when we can find ourselves, so the command is killable by the
        // OOM killer again; straight to the program otherwise.
        let mut cmd = match std::env::current_exe() {
            Ok(me) => {
                let mut c = Command::new(me);
                c.arg(RESET_EXEC_FLAG).arg(&program);
                c
            }
            Err(_) => Command::new(&program),
        };
        cmd.args(&args)
            .envs(env)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .process_group(0);
        if let Some(cwd) = cwd {
            cmd.current_dir(cwd);
        }
        let mut child = match cmd.spawn() {
            Ok(c) => c,
            Err(e) => return Err(err(format!("spawn {program}: {e}"))),
        };
        let pid = child.id();
        let oom_before = oom_kills();
        let (stdin_pipe, stdout_pipe, stderr_pipe) =
            (child.stdin.take(), child.stdout.take(), child.stderr.take());
        let mut stdout = Vec::new();
        let mut stderr = Vec::new();
        let status = std::thread::scope(|s| {
            if let Some(mut pipe) = stdin_pipe {
                s.spawn(move || {
                    let _ = pipe.write_all(&stdin);
                });
            }
            if let Some(mut pipe) = stdout_pipe {
                let out = &mut stdout;
                s.spawn(move || {
                    let _ = pipe.read_to_end(out);
                });
            }
            if let Some(mut pipe) = stderr_pipe {
                let out = &mut stderr;
                s.spawn(move || {
                    let _ = pipe.read_to_end(out);
                });
            }
            if timeout_ms == 0 {
                return child.wait();
            }
            match child.wait_timeout(Duration::from_millis(timeout_ms)) {
                Ok(Some(status)) => Ok(status),
                Ok(None) => {
                    // Over its time: end its whole group, so no grandchild keeps a pipe open.
                    if let Ok(p) = libc::pid_t::try_from(pid) {
                        // SAFETY: the group this unreaped child leads.
                        unsafe { libc::kill(-p, libc::SIGKILL) };
                    }
                    child.wait()
                }
                Err(e) => Err(e),
            }
        });
        match status {
            Ok(status) => {
                use std::os::unix::process::ExitStatusExt as _;
                let h = health();
                Ok(ExecOut {
                    exit_code: status.code().unwrap_or(-1),
                    signal: status.signal(),
                    // Any OOM kill while it ran: the victim may be a child of the command, or
                    // the command itself; either way the agent is told memory ran out.
                    oom_killed: h.oom_kills > oom_before,
                    disk_full: h.low_disk(),
                    stdout,
                    stderr,
                })
            }
            Err(e) => Err(err(e)),
        }
    }

    /// Memory, root disk and OOM kills now; a field the guest cannot read is 0.
    fn health() -> GuestHealth {
        let meminfo = std::fs::read_to_string("/proc/meminfo").unwrap_or_default();
        let kib = |key: &str| {
            meminfo
                .lines()
                .find_map(|l| l.strip_prefix(key)?.strip_prefix(':'))
                .and_then(|v| v.split_whitespace().next()?.parse::<u64>().ok())
                .unwrap_or(0)
        };
        // SAFETY: statvfs(2) on a NUL-terminated path, writing one zeroed struct.
        let (root_total_kib, root_free_kib) = unsafe {
            let mut st: libc::statvfs = std::mem::zeroed();
            if libc::statvfs(c"/".as_ptr(), &raw mut st) == 0 {
                let f = st.f_frsize as u64;
                (st.f_blocks as u64 * f / 1024, st.f_bavail as u64 * f / 1024)
            } else {
                (0, 0)
            }
        };
        GuestHealth {
            mem_total_kib: kib("MemTotal"),
            mem_available_kib: kib("MemAvailable"),
            root_total_kib,
            root_free_kib,
            oom_kills: oom_kills(),
        }
    }

    fn oom_kills() -> u64 {
        std::fs::read_to_string("/proc/vmstat")
            .unwrap_or_default()
            .lines()
            .find_map(|l| l.strip_prefix("oom_kill "))
            .and_then(|v| v.trim().parse().ok())
            .unwrap_or(0)
    }

    fn uptime_ms() -> u64 {
        let mut s = String::new();
        let _ = File::open("/proc/uptime").and_then(|mut f| f.read_to_string(&mut s));
        s.split_whitespace()
            .next()
            .and_then(|v| v.parse::<f64>().ok())
            .map(|v| (v * 1000.0) as u64)
            .unwrap_or(0)
    }

    fn apply_cmdline_network() {
        let cmdline = std::fs::read_to_string("/proc/cmdline").unwrap_or_default();
        for kv in cmdline.split_whitespace() {
            if let Some(v) = kv.strip_prefix("cmux.ip6=") {
                if let Some((addr, gw)) = v.split_once(',') {
                    let _ = Command::new("ip")
                        .args(["-6", "addr", "add", addr, "dev", "eth0", "nodad"])
                        .status();
                    let _ = Command::new("ip")
                        .args(["-6", "route", "add", "default", "via", gw])
                        .status();
                }
            } else if let Some(dns) = kv.strip_prefix("cmux.dns=") {
                let _ = std::fs::remove_file("/etc/resolv.conf");
                let _ = std::fs::write("/etc/resolv.conf", format!("nameserver {dns}\n"));
            }
        }
    }
}
