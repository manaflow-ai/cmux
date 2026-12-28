//! The detached warm-call transport. The resident zsh forks a subshell per
//! call, so shell state stays isolated without execing another interpreter.

use crate::block_on::BlockOnErased as _;
use cmux_process::{Child, Command, Stdio};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::ffi::OsString;
use std::fs::{File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::fd::{AsFd, AsRawFd, OwnedFd};
use std::os::unix::fs::FileTypeExt;
use std::os::unix::net::UnixStream as BlockingStream;
use std::path::{Path, PathBuf};
use std::process;
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::unix::pipe;
use tokio::net::{UnixListener, UnixStream};
use tokio::process::ChildStdout;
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
    /// A call that writes no byte in this many seconds failed: it is stopped
    /// and counted. Set by a `# first-byte-s: N` line in the command; an old
    /// broker ignores the field.
    #[serde(default)]
    first_byte: Option<u32>,
}

const FIRST_BYTE_MARK: &str = "# first-byte-s:";
const STUCK: &str = "--warm-shell-stuck";

/// The bound a command asks for with `# first-byte-s: N` (1..=3600 seconds).
fn first_byte_bound(command: &str) -> Option<u32> {
    let rest = command.split_once(FIRST_BYTE_MARK)?.1.trim_start();
    let digits: String = rest.chars().take_while(char::is_ascii_digit).collect();
    digits.parse().ok().filter(|n| (1..=3600).contains(n))
}

fn stuck_log() -> PathBuf {
    // SAFETY: getuid has no preconditions.
    let uid = unsafe { libc::getuid() };
    PathBuf::from(format!("/tmp/acpmux-{uid}/warm-stuck.log"))
}

/// One line per stopped silent call; `acpmux --warm-shell-stuck` counts them.
fn record_stuck(bound: u32) {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_secs());
    if let Ok(mut file) = OpenOptions::new().create(true).append(true).open(stuck_log()) {
        let _ = writeln!(file, "{now}\t{bound}");
    }
}

fn count_stuck(text: &str) -> usize {
    text.lines().filter(|line| !line.trim().is_empty()).count()
}

/// True when the log is still empty at the bound; false once a byte arrives.
async fn silent_past(log: File, bound: u32) -> bool {
    let end = Instant::now() + Duration::from_secs(bound.into());
    loop {
        tokio::time::sleep(Duration::from_millis(500)).await;
        if log.metadata().map_or(true, |m| m.len() > 0) {
            return false;
        }
        if Instant::now() >= end {
            return true;
        }
    }
}

pub(crate) fn subcommand(args: &[OsString]) -> Option<anyhow::Result<()>> {
    match args {
        [mode, snapshot, command, output, seconds, mask] if mode == CALL => {
            // 75 means the legacy wrapper may run the call. Once the request
            // is sent, a broken connection is indeterminate and must not replay it.
            Some(match call(snapshot, command, output, seconds, mask) {
                Ok(true) => Ok(()),
                Ok(false) => crate::errors::exit_code(75),
                Err(error) => Err(anyhow::Error::new(error).context("acpmux warm shell")),
            })
        }
        [mode] if mode == STUCK => {
            let text = std::fs::read_to_string(stuck_log()).unwrap_or_default();
            println!("{}", count_stuck(&text));
            Some(Ok(()))
        }
        [mode] if mode == SERVE => Some(
            tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .and_then(|runtime| runtime.block_on_erased(serve()))
                .map_err(Into::into),
        ),
        _ => None,
    }
}

fn socket_path() -> io::Result<PathBuf> {
    std::env::var_os("ACPMUX_SESSION_ID")
        .filter(|id| !id.is_empty())
        .ok_or_else(|| io::Error::other("warm shell needs an agent session"))?;
    // SAFETY: getuid has no preconditions.
    let uid = unsafe { libc::getuid() };
    let dir = PathBuf::from(format!("/tmp/acpmux-{uid}"));
    crate::config::private_state_dir(&dir).map_err(io::Error::other)?;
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
        first_byte: first_byte_bound(command),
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
    let mut command = crate::self_command::SelfCommand::current().ok()?.process_command(&[SERVE]);
    // The provider may terminate the tool's process group after it returns.
    let mut child = command
        .new_session()
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    let end = Instant::now() + HANDSHAKE;
    loop {
        if let Ok(stream) = BlockingStream::connect(socket) {
            child.detach("resident shell broker outlives the tool call");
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

    let requests = cmux_scope::Scope::new("warm shell broker");
    let (env, _) = payload_env()?;
    let shell = std::sync::Arc::new(Mutex::new(None));
    let env = std::sync::Arc::new(env);
    loop {
        match tokio::time::timeout(IDLE, listener.accept()).await {
            Ok(accepted) => {
                let (stream, _) = accepted?;
                let shell = shell.clone();
                let env = env.clone();
                requests.spawn_until_cancelled("call", async move {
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
    let mut output = match crate::home_fs::OpenOptions::new().append(true).open(&request.output) {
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
    let _ = crate::home_fs::remove_file(&request.snapshot);
    writeln!(output, "\n[exited with code {status}]")
}

struct Shell {
    _child: Child,
    _terminal: OwnedFd,
    input: pipe::Sender,
    output: BufReader<ChildStdout>,
}

impl Shell {
    async fn start() -> io::Result<Self> {
        let (terminal, slave, path) =
            crate::claude_token::pty::open_pty(200).map_err(io::Error::other)?;
        let (reader, writer) = io::pipe()?;
        let input = pipe::Sender::from_owned_fd(OwnedFd::from(writer))?;
        let mut cmd = Command::new("/bin/zsh");
        cmd.args([
            "-mfc",
            // The private tty enables job groups even in non-interactive
            // zsh. Workers turn monitor off before sourcing their snapshot.
            // Job notifications go to stdout, so use a separate receipt fd.
            r#"[[ -o monitor ]] || exit 1
exec 8>&1 1>/dev/null
builtin print -r -- ready >&8
while IFS= builtin read -r -u 9 __acpmux_line; do
    builtin eval "$__acpmux_line"
done"#,
            "warm-call",
        ])
        .new_session()
        .open_stdin_path(path)
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .inherit_fd(reader.as_fd(), 9)?;
        let mut child = cmd.spawn()?;
        drop(slave);
        drop(reader);
        let output = child.stdout.take().ok_or_else(|| io::Error::other("missing shell stdout"))?;
        let output = ChildStdout::from_std(output)?;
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
        let mut watching = request.first_byte.is_some();
        let silent = silent_past(log.try_clone()?, request.first_byte.unwrap_or(0));
        tokio::pin!(silent);
        let line = loop {
            let stop = tokio::select! {
                line = &mut status => break line?,
                _ = &mut deadline => format!("ran past its {}s bound", request.seconds),
                stuck = &mut silent, if watching => {
                    watching = false;
                    if !stuck {
                        continue;
                    }
                    let bound = request.first_byte.unwrap_or(0);
                    record_stuck(bound);
                    format!("no output in the first {bound}s, so the call failed")
                }
            };
            let _ = writeln!(log, "\n[stopped: {stop}]");
            group.signal(libc::SIGTERM);
            // Give the entire job group its grace period, even if zsh
            // exits while a descendant still ignores TERM.
            tokio::time::sleep(GRACE).await;
            group.signal(libc::SIGKILL);
            break tokio::time::timeout(HANDSHAKE, status).await??;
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

fn quote(value: &str) -> String {
    // Transport one command per line, including when a path or an eval
    // argument contains a newline, quote, or backslash.
    format!("$'{}'", value.replace('\\', "\\\\").replace('\'', "\\'").replace('\n', "\\n"))
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;

    #[test]
    fn first_byte_mark_is_read_and_bounded() {
        assert_eq!(first_byte_bound("run x  # first-byte-s: 90"), Some(90));
        assert_eq!(first_byte_bound("run x # first-byte-s:5\n"), Some(5));
        assert_eq!(first_byte_bound("run x"), None);
        assert_eq!(first_byte_bound("run x # first-byte-s: 0"), None);
        assert_eq!(first_byte_bound("run x # first-byte-s: 99999"), None);
    }

    #[test]
    fn stuck_calls_are_counted_per_line() {
        assert_eq!(count_stuck(""), 0);
        assert_eq!(count_stuck("1\t90\n2\t90\n"), 2);
    }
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
            ) 8>&- 9<&- </dev/null >>{output} 2>&1 & \
            builtin print -r -- $! >&8; builtin wait $!; builtin print -r -- $? >&8\n"
        )
    }
}
