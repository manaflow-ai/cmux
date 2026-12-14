//! A Windows machine as the host of a Remote Space, reached over OpenSSH:
//! `ssh winhost cmux-tui remote-link --stdio --session S` from a Unix client.
//!
//! Only the host verbs a client runs over SSH exist here (`remote-probe`,
//! `remote-link`, and the `remote-sidecar` that `remote-link` starts); the
//! client verbs (`connect`, `ssh`, `forward`, ...) stay Unix-only and answer
//! an error. The Unix twins are `remote_cli.rs` (`run_probe`,
//! `run_remote_link`) and `remote_cli/daemon_lifecycle.rs` (`ensure_daemon`,
//! `run_remote_sidecar`).
//!
//! What differs from Unix:
//! - Local IPC is `cmux::local_socket` (AF_UNIX in an owner-only directory, a
//!   peer token check) through `cmux_remote::local_socket_windows`, in place
//!   of the Unix socket and its kernel uid check.
//! - The mux owner is the ordinary detached headless owner
//!   (`local_owner::ensure_owner`, out of the caller's Job Object), so it
//!   outlives the sshd session that started it. The sidecar leaves that job
//!   the same way.
//! - No admin socket, so an explicit `--mux-socket` (whose binding the admin
//!   socket proves on Unix) is refused, and `remote-probe` does not advertise
//!   `remote-link-mux-socket`.
//! - The sidecar serves the link socket and the mux-control service; the
//!   terminal-byte and acpmux services answer "unsupported" there.

use std::ffi::OsString;
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::{Context, anyhow};
use base64::Engine as _;
use cmux_file_lock::{FileLock, Kind};
use cmux_process::{Command, Stdio};
use cmux_remote::daemon::{DaemonSessionPolicy, RemoteDaemon};
use cmux_remote::secure_directory::{DirectoryAccess, ensure_secure_directory};
use cmux_remote::services::DaemonServices;
use cmux_remote::session::SessionLimits;
use cmux_remote_protocol::REMOTE_PROTOCOL_VERSION;
use sha2::{Digest, Sha256};

use crate::localization::catalog;

/// The link frame limit, as on Unix (`remote_runtime::MAX_CARRIER_FRAME_BYTES`)
/// and in the client (`SshProviderConfig::maximum_frame_bytes`).
const MAX_CARRIER_FRAME_BYTES: usize = 65_535;
/// A longer base64 session name is hashed, as `remote_runtime::daemon_paths` does.
const MAX_SESSION_COMPONENT_BYTES: usize = 64;
/// `sun_path` on Windows holds 108 bytes, the terminating NUL included.
const MAX_SOCKET_PATH_BYTES: usize = 107;
/// How long `remote-link` waits for a sidecar it started to listen.
const SIDECAR_READY_TIMEOUT: Duration = Duration::from_secs(20);
/// The connect retry spacing while that sidecar starts (a bounded backoff
/// between attempts, checked against the child's exit).
const SIDECAR_CONNECT_RETRY: Duration = Duration::from_millis(50);

/// What a Windows host can do, as `remote-probe` advertises it. A client
/// that needs `remote-link-mux-socket` refuses this host before it links.
const WINDOWS_PROBE_CAPABILITIES: &[&str] = &[
    cmux_remote::provider::REMOTE_LINK_STRICT_FLAGS_CAPABILITY,
    cmux_remote::ssh_bootstrap::REMOTE_NEGOTIATED_FRAMES_CAPABILITY,
];

pub fn is_remote_invocation(args: &[String]) -> bool {
    crate::cli::is_remote_invocation(args)
}

pub fn run(
    args: &[String],
    usage: &str,
    _load_config: impl FnOnce() -> crate::config::StartupConfigSnapshot,
) -> i32 {
    let rest = args.get(1..).unwrap_or_default();
    let result = match args.first().map(String::as_str) {
        Some("remote-probe") => run_probe(rest),
        Some("remote-link") => run_remote_link(rest),
        Some("remote-sidecar") => run_remote_sidecar(rest),
        Some(other) => Err(anyhow!(
            "`{other}` is not available on a Windows host: Windows hosts a Remote Space over SSH (remote-probe, remote-link), and the client commands need macOS or Linux\n\n{usage}"
        )),
        None => Err(anyhow!("unknown remote command\n\n{usage}")),
    };
    match result {
        Ok(()) => 0,
        Err(error) => {
            crate::client_log::stderr_log!("remote", "{BIN}: {error:#}");
            1
        }
    }
}

/// `remote-probe [--json]`: the fields of the Unix probe that a client's
/// bootstrap reads (`cmux_remote::ssh_bootstrap::RemoteProbe`).
fn run_probe(args: &[String]) -> anyhow::Result<()> {
    let value = serde_json::json!({
        "app": "cmux-tui",
        "version": env!("CARGO_PKG_VERSION"),
        "distribution_version": crate::distribution::distribution_version(),
        "npm_bootstrap_version": crate::distribution::npm_bootstrap_version(),
        "build_identity": crate::build_identity::identity(),
        "build_time": crate::build_identity::time(),
        "remote_protocol": REMOTE_PROTOCOL_VERSION,
        "remote_protocol_min": cmux_remote_protocol::REMOTE_PROTOCOL_MIN,
        "os": std::env::consts::OS,
        "arch": std::env::consts::ARCH,
        "capabilities": WINDOWS_PROBE_CAPABILITIES,
    });
    if args.iter().any(|argument| argument == "--json") {
        println!("{}", serde_json::to_string(&value)?);
    } else {
        println!(
            "cmux-tui {} remote-protocol={} {}-{}",
            env!("CARGO_PKG_VERSION"),
            REMOTE_PROTOCOL_VERSION,
            std::env::consts::OS,
            std::env::consts::ARCH
        );
    }
    Ok(())
}

#[derive(Debug, PartialEq, Eq)]
struct RemoteLinkArgs {
    session: String,
    state_dir: Option<PathBuf>,
    link_socket: Option<PathBuf>,
    agent_hooks: Option<String>,
}

/// Strict, as on Unix (`remote_cli::parse_remote_link_args`): an unknown or
/// repeated flag is an error. `--mux-socket` is known and refused: a Windows
/// host has no admin socket to prove which daemon serves it.
fn parse_remote_link_args(args: &[String]) -> anyhow::Result<RemoteLinkArgs> {
    let mut parsed = RemoteLinkArgs {
        session: "main".into(),
        state_dir: None,
        link_socket: None,
        agent_hooks: None,
    };
    let mut stdio = false;
    let mut seen = std::collections::BTreeSet::new();
    let mut words = args.iter();
    while let Some(argument) = words.next() {
        let flag = argument.as_str();
        if !seen.insert(flag.to_owned()) {
            return Err(anyhow!("remote-link: {flag} is given more than once"));
        }
        let mut value = || {
            words
                .next()
                .filter(|value| !value.starts_with("--"))
                .cloned()
                .ok_or_else(|| anyhow!("remote-link: {flag} needs a value"))
        };
        match flag {
            "--stdio" => stdio = true,
            "--session" => parsed.session = value()?,
            "--state-dir" => parsed.state_dir = Some(value()?.into()),
            "--link-socket" => parsed.link_socket = Some(value()?.into()),
            "--agent-hooks" => parsed.agent_hooks = Some(value()?),
            "--mux-socket" => {
                return Err(anyhow!(
                    "remote-link --mux-socket is not supported on a Windows host yet (no admin socket proves the daemon's binding)"
                ));
            }
            other => {
                return Err(anyhow!(catalog().remote_client.remote_link_unknown_option(other)));
            }
        }
    }
    if !stdio {
        return Err(anyhow!("remote-link currently requires --stdio"));
    }
    cmux_tui_core::server::validate_session_name(&parsed.session)?;
    Ok(parsed)
}

/// The paths of one remote session on this host.
struct SessionPaths {
    /// `--state-dir`, or `%LOCALAPPDATA%\cmux-tui\remote`.
    root: PathBuf,
    /// `<root>/sessions/<session>`: the start lock, the log and the auth state.
    state: PathBuf,
    link: PathBuf,
}

impl SessionPaths {
    /// The Unix layout (`remote_runtime::daemon_paths`): `<root>` is
    /// `--state-dir` or `%LOCALAPPDATA%\cmux-tui\remote`.
    fn resolve(session: &str, state_root: Option<&Path>) -> anyhow::Result<Self> {
        let root = match state_root {
            Some(root) => root.to_path_buf(),
            None => cmux_remote::identity::default_state_dir().ok_or_else(|| {
                anyhow!("cannot determine remote state directory; set CMUX_REMOTE_STATE_DIR")
            })?,
        };
        let encoded = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(session.as_bytes());
        let component = if encoded.len() <= MAX_SESSION_COMPONENT_BYTES {
            encoded
        } else {
            format!("sha256-{:x}", Sha256::digest(session.as_bytes()))
        };
        let state = root.join("sessions").join(component);
        let link = state.join("link.sock");
        socket_path_fits(&link)?;
        Ok(Self { root, state, link })
    }

    /// Makes `<root>`, `<root>/sessions` and the session directory each
    /// owner-only (`ensure_secure_directory`'s Windows arm), so no directory
    /// of the chain can be renamed or replaced by another user under a shared
    /// `--state-dir` parent: a replacement would have to be ours and
    /// owner-only, which another user cannot make. The Unix walk checks the
    /// ancestors instead; the Windows arm checks only the final directory.
    /// An existing `--state-dir` with a wider access list is refused.
    fn prepare(&self) -> anyhow::Result<()> {
        let sessions = self.root.join("sessions");
        for directory in [self.root.as_path(), sessions.as_path(), self.state.as_path()] {
            ensure_secure_directory(directory, DirectoryAccess::OwnerControlled).with_context(
                || {
                    format!(
                        "could not prepare secure daemon state directory {}",
                        directory.display()
                    )
                },
            )?;
        }
        Ok(())
    }
}

fn socket_path_fits(path: &Path) -> anyhow::Result<()> {
    if path.as_os_str().len() > MAX_SOCKET_PATH_BYTES {
        return Err(anyhow!(
            "the socket path {} is longer than {MAX_SOCKET_PATH_BYTES} bytes; pass a shorter --state-dir or set CMUX_REMOTE_STATE_DIR",
            path.display()
        ));
    }
    Ok(())
}

/// `remote-link --stdio`: reach (or start) this session's mux owner and
/// sidecar, then carry the client's frames between stdio and the link socket.
fn run_remote_link(args: &[String]) -> anyhow::Result<()> {
    let args = parse_remote_link_args(args)?;
    // The mux owner and the sidecar this link may start must not inherit
    // sshd's stdio pipes: Windows spawns with every inheritable handle, and a
    // detached child holding the stdout pipe keeps the SSH channel open after
    // this link ends.
    crate::local_owner::install_key::keep_std_handles_from_children();
    if let Some(root) = args.state_dir.as_deref() {
        crate::client_log::use_path(root.join("client.log"));
    }
    if let Some(providers) = &args.agent_hooks {
        install_agent_hooks(providers);
    }
    let stream = LinkStart::lock(&args)?.ensure()?;
    proxy_stdio(stream)
}

/// Installs the named providers' hooks before a client attaches; a failure
/// only costs agent status and never blocks the link (as on Unix).
fn install_agent_hooks(providers: &str) {
    let providers: Vec<String> = providers
        .split(',')
        .map(str::trim)
        .filter(|item| !item.is_empty())
        .map(str::to_owned)
        .collect();
    if providers.is_empty() {
        return;
    }
    let plan = crate::agent_hook_install::Plan {
        action: crate::agent_hook_install::Action::Install,
        providers,
    };
    let result = crate::agent_hook_install::run(&plan);
    if result.failed {
        crate::client_log::stderr_log!(
            "remote",
            "{BIN}: agent hook install failed: {}",
            result.value["errors"]
        );
    }
}

// The start of a link is a typestate: `LinkStart` (the session's start lock
// held) -> `OwnerReady` (a mux owner answers) -> a connected link stream. A
// sidecar is only started once an owner answers, and only under the lock, so
// two links of one session never start two sidecars.

/// The session's start lock is held.
struct LinkStart<'a> {
    args: &'a RemoteLinkArgs,
    paths: SessionPaths,
    _lock: StartLock,
}

/// A mux owner answers on `mux_socket`; the start lock is still held.
struct OwnerReady<'a> {
    start: LinkStart<'a>,
    mux_socket: PathBuf,
}

impl<'a> LinkStart<'a> {
    fn lock(args: &'a RemoteLinkArgs) -> anyhow::Result<Self> {
        let paths = SessionPaths::resolve(&args.session, args.state_dir.as_deref())?;
        paths.prepare()?;
        let lock = StartLock::acquire(&paths.state)?;
        Ok(Self { args, paths, _lock: lock })
    }

    fn link_socket(&self) -> &Path {
        self.args.link_socket.as_deref().unwrap_or(&self.paths.link)
    }

    /// A live sidecar answers at once; otherwise the owner, then a sidecar.
    fn ensure(self) -> anyhow::Result<cmux::local_socket::Stream> {
        if let Ok(stream) = cmux::local_socket::connect_same_user(self.link_socket()) {
            return Ok(stream);
        }
        self.ensure_owner()?.start_sidecar()
    }

    /// The headless mux owner of this session: the default per-session socket,
    /// or with `--state-dir` a socket and workspace store of that root, as on
    /// Unix (`remote_link_mux::socket_for`, `mux_owner_args`).
    fn ensure_owner(self) -> anyhow::Result<OwnerReady<'a>> {
        let (socket, socket_is_derived, state) = match self.args.state_dir.as_deref() {
            Some(root) => {
                let socket = self.paths.state.join("mux.sock");
                socket_path_fits(&socket)?;
                (socket, false, Some(root.join("workspace")))
            }
            None => {
                (cmux_tui_core::server::try_default_socket_path(&self.args.session)?, true, None)
            }
        };
        let spec = crate::local_owner::OwnerSpec {
            session: self.args.session.clone(),
            socket: socket.clone(),
            socket_is_derived,
            state,
            term: Some(cmux_tui_core::default_child_term()),
            initial_host_colors: None,
            terminal_reap_grace: Some(cmux_tui_core::DEFAULT_TERMINAL_REAP_GRACE),
            exit_with_pid: None,
            install_key: None,
            chief_tools_socket: None,
            chief_brains: None,
            websocket: None,
            carried_env: Vec::new(),
            take_over_from: None,
        };
        let deadline = Instant::now() + crate::local_owner::ENSURE_DEADLINE;
        let progress = crate::local_owner::RestoreProgress::silent();
        crate::local_owner::ensure_owner(&spec, Some(&self.args.session), deadline, &progress)
            .map_err(|error| anyhow!("{}", catalog().local_server.ensure_failed(&error)))?;
        Ok(OwnerReady { start: self, mux_socket: socket })
    }
}

impl OwnerReady<'_> {
    /// Starts `remote-sidecar` detached and out of the caller's job, then
    /// connects to its link socket once it listens.
    fn start_sidecar(self) -> anyhow::Result<cmux::local_socket::Stream> {
        let start = &self.start;
        let link = start.link_socket().to_path_buf();
        let log_path = start.paths.state.join("daemon.log");
        let log = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&log_path)
            .with_context(|| format!("could not open daemon log {}", log_path.display()))?;
        let executable = cmux_tui_core::platform::self_exe_for_spawn()?;
        let mut command = Command::new(executable);
        command.args(sidecar_args(
            &start.args.session,
            &self.mux_socket,
            &link,
            start.args.state_dir.as_deref(),
        ));
        if let Some(root) = start.args.state_dir.as_deref()
            && std::env::var_os("CMUX_TUI_LOG_FILE").is_none()
        {
            command.env("CMUX_TUI_LOG_FILE", root.join("client.log"));
        }
        let mut child = spawn_out_of_callers_job(&mut command, &log)
            .context("could not start the remote sidecar")?;
        let poll = SIDECAR_CONNECT_RETRY;
        cmux::local_socket::connect_with_deadline(
            &link,
            SIDECAR_READY_TIMEOUT,
            poll,
            || match child.try_wait()? {
                Some(status) => Err(io::Error::other(format!(
                    "the remote sidecar exited {status}; inspect {}",
                    log_path.display()
                ))),
                None => Ok(()),
            },
        )
        .with_context(|| format!("the remote sidecar did not listen on {}", link.display()))
    }
}

fn sidecar_args(
    session: &str,
    mux_socket: &Path,
    link: &Path,
    state_root: Option<&Path>,
) -> Vec<OsString> {
    let mut args: Vec<OsString> = vec![
        "remote-sidecar".into(),
        "--session".into(),
        session.into(),
        "--mux-socket".into(),
        mux_socket.into(),
        "--link-socket".into(),
        link.into(),
    ];
    if let Some(root) = state_root {
        args.extend(["--state-dir".into(), root.into()]);
    }
    args
}

/// No console, its own process group, and out of the caller's Job Object
/// (`CREATE_BREAKAWAY_FROM_JOB`), as `local_owner/job_breakaway.rs` starts
/// the mux owner: the sshd session's job would otherwise end the sidecar
/// with the SSH connection. A job that forbids breakaway refuses the flag
/// with `ERROR_ACCESS_DENIED`; the sidecar then starts inside it and lives
/// as long as that job, and a disconnect of that client ends the sidecar for
/// every client of the session (the mux owner has the same limit). Its stdio
/// is the daemon log; the caller has cleared the inherit flag of its own
/// standard handles (`keep_std_handles_from_children`), which are sshd's
/// pipes and would hold the SSH channel open.
fn spawn_out_of_callers_job(
    command: &mut Command,
    log: &std::fs::File,
) -> io::Result<cmux_process::Child> {
    const ERROR_ACCESS_DENIED: i32 = 5;
    const DETACHED_PROCESS: u32 = 0x0000_0008;
    const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
    const CREATE_BREAKAWAY_FROM_JOB: u32 = 0x0100_0000;
    let flags = DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP;
    let stdio = |command: &mut Command| -> io::Result<()> {
        command
            .stdin(Stdio::null())
            .stdout(Stdio::from(log.try_clone()?))
            .stderr(Stdio::from(log.try_clone()?));
        Ok(())
    };
    stdio(command)?;
    let mut child = match command.creation_flags(flags | CREATE_BREAKAWAY_FROM_JOB).spawn() {
        Err(error) if error.raw_os_error() == Some(ERROR_ACCESS_DENIED) => {
            stdio(command)?;
            command.creation_flags(flags).spawn()?
        }
        spawned => spawned?,
    };
    child.detach(
        "the remote sidecar serves every link of its session and outlives the link that starts it",
    );
    Ok(child)
}

/// The session's start lock (`<state>/start.lock`), held until dropped
/// (`FileLock` unlocks before it closes).
struct StartLock {
    _lock: FileLock,
}

impl StartLock {
    /// `state` is already owner-only (`SessionPaths::prepare`).
    fn acquire(state: &Path) -> anyhow::Result<Self> {
        let path = state.join("start.lock");
        let file = std::fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(&path)
            .with_context(|| format!("could not open daemon start lock {}", path.display()))?;
        let lock = FileLock::take(file, Kind::Exclusive)
            .with_context(|| format!("could not lock {}", path.display()))?;
        Ok(Self { _lock: lock })
    }
}

/// Carries bytes between stdio and the link socket until either side ends.
/// Blocking threads: tokio has no AF_UNIX stream on Windows, and sshd hands
/// this process pipes. stdin -> socket runs on its own thread; its end (or a
/// failed write) shuts the socket down, which ends the socket -> stdout loop
/// here. The process then exits without waiting on stdin.
fn proxy_stdio(stream: cmux::local_socket::Stream) -> anyhow::Result<()> {
    let mut upload = stream.try_clone().context("could not clone the link socket")?;
    // task-owner: this link process; ends at stdin EOF, a read error or a
    // failed socket write, or with the process.
    std::thread::Builder::new()
        .name("remote-link-upload".into())
        .spawn(move || {
            let mut stdin = io::stdin().lock();
            let mut buf = vec![0_u8; 64 * 1024];
            loop {
                let n = match stdin.read(&mut buf) {
                    Ok(0) | Err(_) => break,
                    Ok(n) => n,
                };
                let Some(chunk) = buf.get(..n) else { break };
                if upload.write_all(chunk).is_err() {
                    break;
                }
            }
            let _ = upload.shutdown(std::net::Shutdown::Both);
        })
        .context("could not start the link upload thread")?;
    let mut download = stream;
    let mut stdout = io::stdout().lock();
    let mut buf = vec![0_u8; 64 * 1024];
    loop {
        let n = match download.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => n,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => break,
        };
        let Some(chunk) = buf.get(..n) else { break };
        if stdout.write_all(chunk).and_then(|()| stdout.flush()).is_err() {
            break;
        }
    }
    let _ = download.shutdown(std::net::Shutdown::Both);
    Ok(())
}

#[derive(Debug, PartialEq, Eq)]
struct SidecarArgs {
    session: String,
    mux_socket: PathBuf,
    link_socket: PathBuf,
    state_dir: Option<PathBuf>,
}

/// `remote-sidecar`, as `remote-link` starts it (`sidecar_args`).
fn parse_sidecar_args(args: &[String]) -> anyhow::Result<SidecarArgs> {
    let mut session = None;
    let mut mux_socket = None;
    let mut link_socket = None;
    let mut state_dir = None;
    let mut words = args.iter();
    while let Some(flag) = words.next() {
        let value =
            words.next().cloned().ok_or_else(|| anyhow!("remote-sidecar: {flag} needs a value"))?;
        let slot = match flag.as_str() {
            "--session" => &mut session,
            "--mux-socket" => &mut mux_socket,
            "--link-socket" => &mut link_socket,
            "--state-dir" => &mut state_dir,
            other => return Err(anyhow!("remote-sidecar: unknown option {other}")),
        };
        if slot.replace(value).is_some() {
            return Err(anyhow!("remote-sidecar: {flag} is given more than once"));
        }
    }
    Ok(SidecarArgs {
        session: session.unwrap_or_else(|| "main".into()),
        mux_socket: mux_socket.ok_or_else(|| anyhow!("remote-sidecar needs --mux-socket"))?.into(),
        link_socket: link_socket
            .ok_or_else(|| anyhow!("remote-sidecar needs --link-socket"))?
            .into(),
        state_dir: state_dir.map(PathBuf::from),
    })
}

/// `remote-sidecar`: the session's remote daemon on its link socket, with the
/// mux-control service bridged to the mux owner. It ends when the mux owner
/// goes away (a monitor connection to the owner reads EOF) or the listener
/// fails for good.
fn run_remote_sidecar(args: &[String]) -> anyhow::Result<()> {
    let args = parse_sidecar_args(args)?;
    crate::local_owner::install_key::keep_std_handles_from_children();
    let paths = SessionPaths::resolve(&args.session, args.state_dir.as_deref())?;
    paths.prepare()?;
    // Opened before the runtime: a sidecar whose owner is already gone does
    // not start.
    let monitor = cmux::local_socket::connect_same_user(&args.mux_socket).with_context(|| {
        format!("cannot attach remote sidecar to mux socket {}", args.mux_socket.display())
    })?;
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .thread_name("remote-sidecar")
        .build()
        .context("could not start the sidecar runtime")?;
    let result = runtime.block_on(serve_sidecar(args, paths, monitor));
    runtime.shutdown_background();
    result
}

async fn serve_sidecar(
    args: SidecarArgs,
    paths: SessionPaths,
    monitor: cmux::local_socket::Stream,
) -> anyhow::Result<()> {
    let auth = cmux_remote::identity::AuthDatabase::load_or_create(
        paths.state.join("auth"),
        args.session.clone(),
        true,
    )
    .context("could not load the remote daemon's authorization state")?;
    let (daemon, clients) = RemoteDaemon::with_policy(
        auth.clone(),
        SessionLimits::default(),
        // Held, not timed, as the Unix SSH sidecar: a link back after days resumes the session.
        DaemonSessionPolicy::held(),
    )?;
    let (shutdown_tx, shutdown_rx) = tokio::sync::watch::channel(false);
    watch_mux_owner(monitor, shutdown_tx.clone())?;
    let server = cmux_remote::local_socket_windows::serve_local_with_shutdown(
        Arc::clone(&daemon),
        &args.link_socket,
        MAX_CARRIER_FRAME_BYTES,
        Some(shutdown_tx),
    )
    .await?;
    let services = DaemonServices::with_carrier_sockets(
        cmux_remote::workspace::WorkspaceService::new(),
        Some(args.mux_socket),
        Vec::new(),
        None,
    );
    services.run_with_shutdown(clients, shutdown_rx).await;
    let mut failures = Vec::new();
    if let Err(error) = server.shutdown().await {
        failures.push(format!("link listener shutdown failed: {error}"));
    }
    if let Err(error) = auth.shutdown().await {
        failures.push(format!("{}: {error}", catalog().remote.authorization_finalization_failed));
    }
    if failures.is_empty() { Ok(()) } else { Err(anyhow!(failures.join("; "))) }
}

/// A blocking read on a connection to the mux owner: it returns only when the
/// owner closes it (the owner exited) or the read fails, and then asks the
/// sidecar to stop. No timer; the Unix sidecar polls the same connection.
fn watch_mux_owner(
    mut monitor: cmux::local_socket::Stream,
    shutdown: tokio::sync::watch::Sender<bool>,
) -> anyhow::Result<()> {
    // task-owner: the sidecar process; ends when the mux owner's connection ends.
    std::thread::Builder::new()
        .name("remote-sidecar-mux-watch".into())
        .spawn(move || {
            let mut buf = [0_u8; 4096];
            loop {
                match monitor.read(&mut buf) {
                    Ok(0) => break,
                    Ok(_) => {}
                    Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
                    Err(_) => break,
                }
            }
            let _ = shutdown.send(true);
        })
        .context("could not start the mux owner watch")?;
    Ok(())
}

#[cfg(test)]
#[path = "remote_cli_windows_tests.rs"]
mod tests;
