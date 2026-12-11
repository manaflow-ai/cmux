//! The detached warm-call transport. The resident zsh forks a subshell per
//! call, so shell state stays isolated without execing another interpreter.

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::ffi::OsString;
use std::fs::{File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::fs::FileTypeExt;
use std::os::unix::net::UnixStream as BlockingStream;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{self, Stdio};
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{UnixListener, UnixStream};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::sync::Mutex;

pub(crate) const ENABLE_ENV: &str = "ACPMUX_WARM_SHELL";
const CALL: &str = "--warm-shell-call";
const SERVE: &str = "--warm-shell-serve";
const HANDSHAKE: Duration = Duration::from_secs(2);
const IDLE: Duration = Duration::from_secs(600);
const GRACE: Duration = Duration::from_secs(10);
const MAX_REQUEST: usize = 2 * 1024 * 1024;
const DECLINED: u8 = 0;
const ACCEPTED: u8 = 1;

#[derive(Serialize, Deserialize)]
struct Request {
    env: [u8; 32],
    cwd: String,
    oldpwd: Option<String>,
    mask: String,
    snapshot: String,
    command: String,
    output: String,
    seconds: u32,
}

pub(crate) fn subcommand(args: &[OsString]) -> Option<anyhow::Result<()>> {
    match args {
        [mode, snapshot, command, output, seconds, mask] if mode == CALL => {
            // 75 means the legacy wrapper may run the call. Once the request
            // is sent, a broken connection is indeterminate and must not replay it.
            let status = match call(snapshot, command, output, seconds, mask) {
                Ok(true) => 0,
                Ok(false) => 75,
                Err(error) => {
                    eprintln!("acpmux warm shell: {error}");
                    1
                }
            };
            process::exit(status);
        }
        [mode] if mode == SERVE => Some(
            tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .and_then(|runtime| runtime.block_on(serve()))
                .map_err(Into::into),
        ),
        _ => None,
    }
}

fn socket_path() -> io::Result<PathBuf> {
    std::env::var_os("ACPMUX_SESSION_ID")
        .filter(|id| !id.is_empty())
        .ok_or_else(|| io::Error::other("warm shell needs an agent session"))?;
    let uid = unsafe { libc::getuid() };
    let dir = PathBuf::from(format!("/tmp/acpmux-{uid}"));
    cmux::local_socket::private_directory(&dir).map_err(io::Error::other)?;
    let mut hash = Sha256::new();
    for key in ["ACPMUX_SOCKET", "ACPMUX_SESSION_ID", crate::person_tokens::CALLER_TOKEN_ENV] {
        if let Some(value) = std::env::var_os(key) {
            let bytes = value.as_encoded_bytes();
            hash.update(bytes.len().to_le_bytes());
            hash.update(bytes);
        } else {
            hash.update(0_usize.to_le_bytes());
        }
    }
    Ok(dir.join(format!("warm-v1-{:x}.sock", hash.finalize())))
}

type Environment = [u8; 32];

fn payload_env() -> io::Result<(Environment, Option<String>)> {
    let mut env = BTreeMap::new();
    let mut oldpwd = None;
    for (key, value) in std::env::vars_os() {
        let (Some(key), Some(value)) = (key.to_str(), value.to_str()) else {
            return Err(io::Error::other("non-UTF-8 shell environment"));
        };
        match key {
            "OLDPWD" => oldpwd = Some(value.to_owned()),
            "PWD" | "_" => {}
            _ => {
                env.insert(key.to_owned(), value.to_owned());
            }
        }
    }
    let mut hash = Sha256::new();
    for (key, value) in env {
        for part in [key, value] {
            hash.update(part.len().to_le_bytes());
            hash.update(part);
        }
    }
    Ok((hash.finalize().into(), oldpwd))
}

#[repr(C)]
struct AuditToken {
    words: [u32; 8],
}

unsafe extern "C" {
    fn sandbox_check(
        pid: libc::pid_t,
        operation: *const libc::c_char,
        filter: libc::c_int,
        ...
    ) -> libc::c_int;
    fn sandbox_check_by_audit_token(
        token: AuditToken,
        operation: *const libc::c_char,
        filter: libc::c_int,
        ...
    ) -> libc::c_int;
    fn responsibility_get_pid_responsible_for_pid(pid: libc::pid_t) -> libc::pid_t;
}

fn can_reuse() -> bool {
    // SAFETY: A null operation and filter 0 ask whether Seatbelt is active.
    std::env::var(ENABLE_ENV).as_deref() == Ok("1")
        && std::fs::symlink_metadata("/etc/zshenv")
            .is_err_and(|error| error.kind() == io::ErrorKind::NotFound)
        && unsafe { sandbox_check(libc::getpid(), std::ptr::null(), 0) == 0 }
}

fn same_execution_scope(fd: std::os::fd::RawFd) -> bool {
    const LOCAL_PEERTOKEN: libc::c_int = 0x006;
    let mut token = AuditToken { words: [0; 8] };
    let mut size = size_of::<AuditToken>() as libc::socklen_t;
    // SAFETY: getsockopt writes the live socket's peer audit token into token.
    // Query Seatbelt by that token so PID reuse cannot validate another peer.
    unsafe {
        if libc::getsockopt(fd, 0, LOCAL_PEERTOKEN, (&raw mut token).cast(), &raw mut size) != 0
            || size as usize != size_of::<AuditToken>()
        {
            return false;
        }
        let [_, euid, egid, ruid, rgid, pid, _, _] = token.words;
        let pid = pid as libc::pid_t;
        if pid <= 1
            || (euid, egid, ruid, rgid)
                != (libc::geteuid(), libc::getegid(), libc::getuid(), libc::getgid())
            || sandbox_check_by_audit_token(token, std::ptr::null(), 0) != 0
        {
            return false;
        }
        // macOS privacy prompts are attributed to the responsible process.
        // Outside an attributed launch each process is responsible for itself.
        let own_pid = libc::getpid();
        let own = responsibility_get_pid_responsible_for_pid(own_pid);
        let peer = responsibility_get_pid_responsible_for_pid(pid);
        own > 1 && peer > 1 && (own == peer || (own == own_pid && peer == pid))
    }
}

fn call(
    snapshot: &OsString,
    command: &OsString,
    output: &OsString,
    seconds: &OsString,
    mask: &OsString,
) -> io::Result<bool> {
    // The shell inherits the process that starts it. A per-call Seatbelt
    // profile or a system zshenv that needs to run per call keeps the old path.
    if !can_reuse() {
        return Ok(false);
    }
    let [Some(snapshot), Some(command), Some(output), Some(seconds), Some(mask)] =
        [snapshot.to_str(), command.to_str(), output.to_str(), seconds.to_str(), mask.to_str()]
    else {
        return Ok(false);
    };
    // In a forked zsh, $$ still identifies the parent shell.
    if ["$$", "${$}", "ZSH_SUBSHELL"].iter().any(|&name| command.contains(name)) {
        return Ok(false);
    }
    let Ok(seconds) = seconds.parse::<u32>() else { return Ok(false) };
    let Ok(cwd) = std::env::current_dir() else { return Ok(false) };
    let cwd = std::env::var("PWD")
        .ok()
        .map(PathBuf::from)
        .filter(|p| p.is_absolute() && p.canonicalize().is_ok_and(|path| path == cwd))
        .unwrap_or(cwd);
    let (Some(cwd), Ok((env, oldpwd)), Ok(socket)) = (cwd.to_str(), payload_env(), socket_path())
    else {
        return Ok(false);
    };
    if seconds == 0
        || mask.is_empty()
        || mask.len() > 4
        || !mask.bytes().all(|c| b"01234567".contains(&c))
    {
        return Ok(false);
    }
    let request = Request {
        env,
        cwd: cwd.into(),
        oldpwd,
        mask: mask.into(),
        snapshot: Path::new(cwd).join(snapshot).to_string_lossy().into_owned(),
        command: command.into(),
        output: Path::new(cwd).join(output).to_string_lossy().into_owned(),
        seconds,
    };
    let bytes = serde_json::to_vec(&request).map_err(io::Error::other)?;
    if bytes.len() > MAX_REQUEST {
        return Ok(false);
    }
    let Some(mut stream) = connect(&socket) else { return Ok(false) };
    if !same_execution_scope(stream.as_raw_fd()) {
        return Ok(false);
    }
    stream.set_read_timeout(Some(HANDSHAKE))?;
    stream.set_write_timeout(Some(HANDSHAKE))?;
    stream.write_all(&(bytes.len() as u32).to_be_bytes())?;
    stream.write_all(&bytes)?;
    let mut result = [DECLINED];
    stream.read_exact(&mut result)?;
    if result == [ACCEPTED] {
        // task-wait's writer is the broker, who appends the final exit line
        // after reaping the worker. The wrapper only uses this as a PID.
        let mut pid = [0; 4];
        stream.read_exact(&mut pid)?;
        println!("{}", u32::from_be_bytes(pid));
        Ok(true)
    } else {
        Ok(false)
    }
}

fn connect(socket: &Path) -> Option<BlockingStream> {
    if let Ok(stream) = BlockingStream::connect(socket) {
        return Some(stream);
    }
    let mut command = crate::self_command::SelfCommand::current().ok()?.command(&[SERVE]);
    // The provider may terminate the tool's process group after it returns.
    // SAFETY: setsid is async-signal-safe and changes only the new child.
    unsafe {
        command.pre_exec(
            || {
                if libc::setsid() < 0 { Err(io::Error::last_os_error()) } else { Ok(()) }
            },
        );
    }
    let mut child =
        command.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn().ok()?;
    let end = Instant::now() + HANDSHAKE;
    loop {
        if let Ok(stream) = BlockingStream::connect(socket) {
            return Some(stream);
        }
        if Instant::now() >= end || child.try_wait().ok().flatten().is_some() {
            return None;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

struct BoundSocket(PathBuf);

impl Drop for BoundSocket {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

async fn serve() -> io::Result<()> {
    if !can_reuse() {
        return Ok(());
    }
    let path = socket_path()?;
    let lock = OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(path.with_file_name("warm-start.lock"))?;
    lock.lock()?;
    if BlockingStream::connect(&path).is_ok() {
        return Ok(());
    }
    if std::fs::symlink_metadata(&path).is_ok_and(|m| m.file_type().is_socket()) {
        std::fs::remove_file(&path)?;
    }
    let listener = UnixListener::bind(&path)?;
    let _socket = BoundSocket(path);
    drop(lock);

    let (env, _) = payload_env()?;
    let shell = std::sync::Arc::new(Mutex::new(None));
    let env = std::sync::Arc::new(env);
    loop {
        match tokio::time::timeout(IDLE, listener.accept()).await {
            Ok(accepted) => {
                let (stream, _) = accepted?;
                let shell = shell.clone();
                let env = env.clone();
                tokio::spawn(async move {
                    let _ = handle(stream, &shell, &env).await;
                });
            }
            Err(_) if shell.try_lock().is_ok() => return Ok(()),
            Err(_) => {}
        }
    }
}

async fn read_request(stream: &mut UnixStream) -> io::Result<Request> {
    let len = stream.read_u32().await? as usize;
    if len > MAX_REQUEST {
        return Err(io::Error::other("warm shell request is too large"));
    }
    let mut bytes = vec![0; len];
    stream.read_exact(&mut bytes).await?;
    serde_json::from_slice(&bytes).map_err(io::Error::other)
}

async fn handle(
    mut stream: UnixStream,
    shell: &Mutex<Option<Shell>>,
    env: &Environment,
) -> io::Result<()> {
    let request = tokio::time::timeout(HANDSHAKE, read_request(&mut stream)).await??;
    if !same_execution_scope(stream.as_raw_fd()) {
        return stream.write_u8(DECLINED).await;
    }
    let Ok(mut shell) = shell.try_lock() else {
        return stream.write_u8(DECLINED).await;
    };
    if &request.env != env {
        return stream.write_u8(DECLINED).await;
    }
    if shell.is_none() {
        let Ok(Ok(new_shell)) = tokio::time::timeout(HANDSHAKE / 2, Shell::start()).await else {
            return stream.write_u8(DECLINED).await;
        };
        *shell = Some(new_shell);
    }
    let mut output = match OpenOptions::new().append(true).open(&request.output) {
        Ok(file) => file,
        Err(_) => return stream.write_u8(DECLINED).await,
    };
    let mut ack = [ACCEPTED; 5];
    if let Some(pid) = ack.get_mut(1..) {
        pid.copy_from_slice(&process::id().to_be_bytes());
    }
    stream.write_all(&ack).await?;
    let Some(active) = shell.as_mut() else { return Err(io::Error::other("shell disappeared")) };
    let result = active.run(&request, &mut output).await;
    let status = match result {
        Ok(status) => status,
        Err(error) => {
            *shell = None;
            writeln!(output, "\n[acpmux warm shell: {error}]")?;
            1
        }
    };
    let _ = std::fs::remove_file(&request.snapshot);
    writeln!(output, "\n[exited with code {status}]")
}

struct Shell {
    _child: Child,
    _terminal: OwnedFd,
    input: ChildStdin,
    output: BufReader<ChildStdout>,
}

impl Shell {
    async fn start() -> io::Result<Self> {
        let (terminal, slave) = pty()?;
        let mut cmd = Command::new("/bin/zsh");
        cmd.args([
            "-mfc",
            // The private tty enables job groups even in non-interactive
            // zsh. Workers turn monitor off before sourcing their snapshot.
            r#"[[ -o monitor ]] || exit 1
exec 2>/dev/null
builtin print -r -- ready
while IFS= builtin read -r __acpmux_line; do
    builtin eval "$__acpmux_line"
done"#,
            "warm-call",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::from(slave))
        .kill_on_drop(true);
        // SAFETY: setsid/ioctl are async-signal-safe. fd 2 is the PTY slave.
        unsafe {
            cmd.pre_exec(|| {
                if libc::setsid() < 0 || libc::ioctl(2, libc::TIOCSCTTY as _, 0) < 0 {
                    return Err(io::Error::last_os_error());
                }
                Ok(())
            });
        }
        let mut child = cmd.spawn()?;
        let input = child.stdin.take().ok_or_else(|| io::Error::other("missing shell stdin"))?;
        let output = child.stdout.take().ok_or_else(|| io::Error::other("missing shell stdout"))?;
        let mut shell =
            Self { _child: child, _terminal: terminal, input, output: BufReader::new(output) };
        if shell.line().await? != "ready" {
            return Err(io::Error::other("zsh did not enable job groups"));
        }
        Ok(shell)
    }

    async fn line(&mut self) -> io::Result<String> {
        let mut line = String::new();
        if self.output.read_line(&mut line).await? == 0 {
            return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "resident zsh exited"));
        }
        line.pop();
        Ok(line)
    }

    async fn run(&mut self, request: &Request, log: &mut File) -> io::Result<i32> {
        let pid: i32 = tokio::time::timeout(HANDSHAKE, async {
            self.input.write_all(request.script().as_bytes()).await?;
            self.line().await?.parse().map_err(io::Error::other)
        })
        .await??;
        // A non-positive number could name the whole agent's process group.
        if pid <= 1 {
            return Err(io::Error::other("invalid warm shell worker PID"));
        }
        let mut group = Worker(pid);
        let deadline = tokio::time::sleep(Duration::from_secs(request.seconds.into()));
        tokio::pin!(deadline);
        // Read a whole frame even if the deadline wins. read_line is not
        // cancellation-safe, so keep the same future alive through TERM.
        let status = self.line();
        tokio::pin!(status);
        let line = tokio::select! {
            line = &mut status => line?,
            _ = &mut deadline => {
                let _ = writeln!(log, "\n[stopped: ran past its {}s bound]", request.seconds);
                group.signal(libc::SIGTERM);
                // Give the entire job group its grace period, even if zsh
                // exits while a descendant still ignores TERM.
                tokio::time::sleep(GRACE).await;
                group.signal(libc::SIGKILL);
                tokio::time::timeout(HANDSHAKE, status).await??
            }
        };
        group.0 = 0;
        line.parse().map_err(io::Error::other)
    }
}

struct Worker(i32);

impl Worker {
    fn signal(&self, signal: i32) {
        if self.0 > 1 {
            // SAFETY: this is the process group zsh created for this job.
            unsafe { libc::killpg(self.0, signal) };
        }
    }
}

impl Drop for Worker {
    fn drop(&mut self) {
        self.signal(libc::SIGKILL);
    }
}

fn pty() -> io::Result<(OwnedFd, OwnedFd)> {
    let (mut master, mut slave) = (-1, -1);
    // SAFETY: openpty fills the two descriptors, and accepts null for the
    // name, attributes and size.
    let rc = unsafe {
        libc::openpty(
            &mut master,
            &mut slave,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            std::ptr::null_mut(),
        )
    };
    if rc < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: successful openpty gives us exclusive ownership of both fds.
    let fds = unsafe { (OwnedFd::from_raw_fd(master), OwnedFd::from_raw_fd(slave)) };
    for fd in [&fds.0, &fds.1] {
        // SAFETY: both descriptors are still owned and valid.
        if unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_SETFD, libc::FD_CLOEXEC) } < 0 {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(fds)
}

fn quote(value: &str) -> String {
    // Transport one command per line, including when a path or an eval
    // argument contains a newline, quote, or backslash.
    format!("$'{}'", value.replace('\\', "\\\\").replace('\'', "\\'").replace('\n', "\\n"))
}

impl Request {
    fn script(&self) -> String {
        let cwd = quote(&self.cwd);
        let output = quote(&self.output);
        let snapshot = quote(&self.snapshot);
        let command = quote(&self.command);
        let mask = quote(&self.mask);
        let oldpwd = self.oldpwd.as_deref().map_or_else(
            || "builtin unset OLDPWD".into(),
            |path| format!("builtin export OLDPWD={}", quote(path)),
        );
        format!(
            "( builtin unsetopt monitor; builtin unset __acpmux_line; \
            builtin cd -q -- {cwd} || exit 1; {oldpwd}; builtin umask {mask}; \
            builtin set -- {snapshot} {command}; . \"$1\"; unlink \"$1\" 2>/dev/null; eval \"$2\" \
            ) </dev/null >>{output} 2>&1 & \
            builtin print -r -- $!; builtin wait $!; builtin print -r -- $?\n"
        )
    }
}
