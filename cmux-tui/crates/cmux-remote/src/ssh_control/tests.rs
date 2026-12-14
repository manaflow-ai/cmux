//! Shared SSH connection tests against a fake `ssh` that logs every run.
//!
//! The fake becomes a "master" for `ControlMaster=yes` (logging `auth`,
//! the one place a real host would prompt), binds the control socket and
//! prints the ready line the way OpenSSH's `LocalCommand` does. A run with
//! `ControlMaster=no` and a live socket logs `mux`; any other run logs
//! `auth`, which on a password-only host is another password prompt.

use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;

use cmux_remote_protocol::{Lane, LanePolicy, SessionId};

use super::*;
use crate::provider::{
    ConnectRequest, LinkRequest, SshProvider, SshProviderConfig, TransportProvider,
};
use crate::ssh_bootstrap::{BootstrapOutcome, SshBootstrapConfig, SshBootstrapper};

#[derive(Clone, Copy)]
enum Mode {
    /// Authenticates after `delay_ms` and serves clients.
    Serve {
        delay_ms: u64,
    },
    /// Like `Serve`, but keeps stdout open after the ready line, as OpenSSH
    /// before 7.7 does.
    ServeKeepingStdout,
    AwaitRelease,
    NoSocketOnce,
    /// The first master never answers (its SYN went into a black hole); every later one
    /// serves at once.
    HangFirst,
    /// Exits 255 after `delay_ms`, with `stderr` as ssh's last words: a
    /// refused login ("Permission denied") or a host that is not there
    /// ("Network is unreachable").
    Fail {
        delay_ms: u64,
        stderr: &'static str,
    },
}

struct FakeSsh {
    _directory: tempfile::TempDir,
    binary: PathBuf,
    log: PathBuf,
}

impl FakeSsh {
    fn new(mode: Mode) -> Self {
        let directory = tempfile::tempdir().unwrap();
        let binary = directory.path().join("ssh");
        let log = directory.path().join("ssh.log");
        let (fail, delay_ms, keep_stdout, fail_stderr) = match mode {
            Mode::Serve { delay_ms } => (false, delay_ms, false, ""),
            Mode::ServeKeepingStdout | Mode::AwaitRelease | Mode::NoSocketOnce => {
                (false, 0, true, "")
            }
            Mode::HangFirst => (false, 0, false, ""),
            Mode::Fail { delay_ms, stderr } => (true, delay_ms, false, stderr),
        };
        let probe = serde_json::json!({
            "app": "cmux-tui",
            "version": "test",
            "build_identity": "test-build",
            "remote_protocol": cmux_remote_protocol::REMOTE_PROTOCOL_VERSION,
            "os": "test",
            "arch": "test",
        });
        let script = format!(
            r#"#!/usr/bin/env python3
import os, signal, socket, sys, time
LOG = {log:?}
FAIL = {fail}
FAIL_STDERR = {fail_stderr:?}
DELAY = {delay}
KEEP_STDOUT = {keep_stdout}
AWAIT_RELEASE = {await_release}
NO_SOCKET_ONCE = {no_socket_once}
HANG_FIRST = {hang_first}
PROBE = {probe:?}
args = sys.argv[1:]
if "-G" in args:
    # `ssh -G`: where the host is. Without a config file the dial does not probe.
    if os.path.exists(LOG + ".config"):
        sys.stdout.write(open(LOG + ".config").read())
        sys.exit(0)
    sys.exit(1)
def option(name):
    found = None
    for index, value in enumerate(args):
        if value == "-o" and index + 1 < len(args) and args[index + 1].startswith(name + "="):
            found = found or args[index + 1].split("=", 1)[1]
    return found
def log(line):
    with open(LOG, "a") as handle:
        handle.write(line + "\n")
command = args[args.index("--") + 2:] if "--" in args else []
master = option("ControlMaster")
path = option("ControlPath")
if master == "yes":
    log("auth master")
    with open(LOG + ".pid", "w") as handle:
        handle.write(str(os.getpid()))
    with open(LOG + ".timeouts", "a") as handle:
        handle.write((option("ConnectTimeout") or "") + "\n")
    if HANG_FIRST and not os.path.exists(LOG + ".hung"):
        open(LOG + ".hung", "w").close()
        while True:
            signal.pause()
    if AWAIT_RELEASE:
        while not os.path.exists(LOG + ".release"):
            time.sleep(0.01)
    if NO_SOCKET_ONCE and not os.path.exists(LOG + ".failed"):
        open(LOG + ".failed", "w").close()
        print("cmux-ssh-master-ready", flush=True)
        while True:
            signal.pause()
    time.sleep(DELAY / 1000)
    if FAIL:
        sys.stderr.write(FAIL_STDERR + "\n")
        sys.stderr.flush()
        sys.exit(255)
    assert "-N" in args and option("LocalCommand") == "echo cmux-ssh-master-ready"
    server = socket.socket(socket.AF_UNIX)
    server.bind(path)
    server.listen(8)
    def terminate(*_):
        log("master terminated")
        if os.path.exists(path):
            os.unlink(path)
        os._exit(0)
    signal.signal(signal.SIGTERM, terminate)
    print("shell startup noise", flush=True)
    print("cmux-ssh-master-ready", flush=True)
    if not KEEP_STDOUT:
        os.dup2(os.open(os.devnull, os.O_WRONLY), 1)
    while True:
        signal.pause()
if master == "no" and path and os.path.exists(path):
    log("mux " + " ".join(command))
elif master == "no" and path and option("ProxyCommand") == "false":
    # OpenSSH with no control socket and ProxyCommand=false: no connection, no login.
    log("nofallback " + " ".join(command))
    sys.stderr.write("kex_exchange_identification: Connection closed by remote host\n")
    sys.exit(255)
else:
    log("auth direct " + " ".join(command))
if "remote-probe" in command:
    print(PROBE)
"#,
            log = log.to_string_lossy(),
            fail = if fail { "True" } else { "False" },
            fail_stderr = fail_stderr,
            keep_stdout = if keep_stdout { "True" } else { "False" },
            delay = delay_ms,
            await_release = if matches!(mode, Mode::AwaitRelease) { "True" } else { "False" },
            no_socket_once = if matches!(mode, Mode::NoSocketOnce) { "True" } else { "False" },
            hang_first = if matches!(mode, Mode::HangFirst) { "True" } else { "False" },
            probe = probe.to_string(),
        );
        write_executable(&binary, script.as_bytes());
        Self { _directory: directory, binary, log }
    }

    fn target(&self) -> SshTarget {
        SshTarget {
            ssh_binary: self.binary.to_string_lossy().into_owned(),
            destination: "person@password-host".into(),
            port: None,
            extra_args: Vec::new(),
        }
    }

    fn lines(&self) -> Vec<String> {
        std::fs::read_to_string(&self.log).unwrap_or_default().lines().map(str::to_owned).collect()
    }

    fn master_pid(&self) -> Option<libc::pid_t> {
        std::fs::read_to_string(self.log.with_extension("log.pid")).ok()?.trim().parse().ok()
    }

    fn authentications(&self) -> usize {
        self.lines().iter().filter(|line| line.starts_with("auth")).count()
    }
}

/// Writes an executable without this process holding a write descriptor
/// for it: a sibling test's fork would inherit one and executing the script
/// would fail with ETXTBSY. A short-lived `sh` writes it instead.
pub(crate) fn write_executable(path: &Path, contents: &[u8]) {
    use std::io::Write as _;
    let mut child = std::process::Command::new("/bin/sh")
        .args(["-c", "cat >\"$1\" && chmod 755 \"$1\"", "sh"])
        .arg(path)
        .stdin(Stdio::piped())
        .spawn()
        .unwrap();
    child.stdin.take().unwrap().write_all(contents).unwrap();
    assert!(child.wait().unwrap().success(), "could not write {}", path.display());
}

fn process_running(pid: libc::pid_t) -> bool {
    // SAFETY: signal 0 only checks that the process exists.
    unsafe { libc::kill(pid, 0) == 0 }
}

fn control_path(arguments: &[String]) -> PathBuf {
    let value = arguments
        .iter()
        .find_map(|argument| argument.strip_prefix("ControlPath="))
        .expect("client arguments name the control path");
    PathBuf::from(value)
}

fn bootstrap(fake: &FakeSsh, share: &SshConnectionShare) -> SshBootstrapper {
    let mut config =
        SshBootstrapConfig::defaults("person@password-host", "test-build", "0.0.0", None);
    config.ssh_binary = fake.binary.to_string_lossy().into_owned();
    config.auto_install = false;
    config.timeout = Duration::from_secs(10);
    config.connection_share = share.clone();
    SshBootstrapper::new(config).unwrap()
}

async fn open_and_close_link(fake: &FakeSsh, share: &SshConnectionShare) {
    let provider = SshProvider::new(SshProviderConfig {
        ssh_binary: fake.binary.to_string_lossy().into_owned(),
        connection_share: share.clone(),
        ..SshProviderConfig::default()
    })
    .unwrap();
    let group = provider
        .connect(ConnectRequest {
            endpoint: url::Url::parse("ssh://person@password-host").unwrap(),
            session: SessionId([7; 16]),
            lane_policy: LanePolicy::Single,
            routing: Default::default(),
        })
        .await
        .unwrap();
    let link = group.open(LinkRequest { lane: Lane::Interactive, generation: 1 }).await.unwrap();
    link.close().await.unwrap();
}

/// Issue 38157: a connect probes, may install, then opens the carrier. With
/// a share, only the master authenticates; every step reuses it.
#[tokio::test]
async fn probe_install_and_carrier_authenticate_once() {
    let fake = FakeSsh::new(Mode::Serve { delay_ms: 0 });
    let share = SshConnectionShare::new();
    let bootstrapper = bootstrap(&fake, &share);
    bootstrapper.connect().await.unwrap();
    assert_eq!(bootstrapper.ensure_installed().await.unwrap(), BootstrapOutcome::AlreadyInstalled);
    assert!(bootstrapper.probe().await.unwrap().is_some());
    open_and_close_link(&fake, &share).await;

    let lines = fake.lines();
    assert_eq!(fake.authentications(), 1, "one authentication per connect: {lines:?}");
    assert_eq!(lines.iter().filter(|line| line.starts_with("mux ")).count(), 3, "{lines:?}");
    assert!(lines.iter().any(|line| line.contains("remote-link")), "{lines:?}");
}

/// Without a share (the old behavior and every other caller), each run
/// authenticates: a password host would prompt three times.
#[tokio::test]
async fn without_a_share_each_run_authenticates() {
    let fake = FakeSsh::new(Mode::Serve { delay_ms: 0 });
    let share = SshConnectionShare::disabled();
    let bootstrapper = bootstrap(&fake, &share);
    bootstrapper.connect().await.unwrap();
    bootstrapper.ensure_installed().await.unwrap();
    bootstrapper.probe().await.unwrap();
    open_and_close_link(&fake, &share).await;
    assert_eq!(fake.authentications(), 3, "{:?}", fake.lines());
}

#[tokio::test]
async fn concurrent_runs_wait_for_one_master() {
    let fake = FakeSsh::new(Mode::Serve { delay_ms: 200 });
    let share = SshConnectionShare::new();
    let target = fake.target();
    let (first, second) =
        tokio::join!(share.client_arguments(&target), share.client_arguments(&target));
    assert_eq!(first.unwrap(), second.unwrap());
    assert_eq!(fake.authentications(), 1, "{:?}", fake.lines());
}

/// The startup deadline leaves out authentication: the clock covers the
/// whole master handshake and stops when it ends.
#[tokio::test]
async fn auth_clock_records_master_authentication_time() {
    let fake = FakeSsh::new(Mode::Serve { delay_ms: 300 });
    let share = SshConnectionShare::new();
    let clock = share.auth_clock().expect("an enabled share has a clock");
    assert_eq!(clock.excluded(Instant::now()), Duration::ZERO);
    share.client_arguments(&fake.target()).await.unwrap();
    let spent = clock.excluded(Instant::now());
    assert!(spent >= Duration::from_millis(300), "{spent:?}");
    // Reusing the live master authenticates nothing more.
    share.client_arguments(&fake.target()).await.unwrap();
    assert_eq!(clock.excluded(Instant::now() + Duration::from_secs(5)), spent);
}

const REFUSED_LOGIN: &str = "person@password-host: Permission denied (publickey,password).";
const UNREACHABLE: &str = "ssh: connect to host password-host port 22: Network is unreachable";

#[test]
fn auth_clock_counts_overlapping_targets_once() {
    let clock = SshAuthClock::default();
    let target_a = SshTarget {
        ssh_binary: "ssh".into(),
        destination: "a".into(),
        port: None,
        extra_args: Vec::new(),
    };
    let target_b = SshTarget { destination: "b".into(), ..target_a.clone() };
    let start = Instant::now();
    let end = start + Duration::from_secs(10);
    let mut states = clock.state.lock().unwrap();
    states.insert(
        target_a.clone(),
        AuthClockState {
            intervals: vec![(start, start + Duration::from_secs(7))],
            ..AuthClockState::default()
        },
    );
    states.insert(
        target_b.clone(),
        AuthClockState {
            intervals: vec![(start + Duration::from_secs(3), end)],
            ..AuthClockState::default()
        },
    );
    drop(states);
    assert_eq!(clock.excluded_for_targets(&[target_a, target_b], end), Duration::from_secs(10));
}

#[tokio::test]
async fn failed_authentication_reports_ssh_exit_and_is_not_retried() {
    let fake = FakeSsh::new(Mode::Fail { delay_ms: 0, stderr: REFUSED_LOGIN });
    let share = SshConnectionShare::new();
    let error = bootstrap(&fake, &share).connect().await.unwrap_err();
    assert!(!error.is_retryable_carrier_failure(), "{error}");
    assert!(
        error.to_string().contains(&format!(
            "SSH could not connect and authenticate (ssh exited 255): {REFUSED_LOGIN}"
        )),
        "{error}"
    );
    assert_eq!(fake.authentications(), 1, "{:?}", fake.lines());
}

/// A client that starts with no network: ssh exits 255 with "Network is
/// unreachable". Its stderr, read off the master, tells that from a refused
/// login, so the connect is retried (on a network change or a capped
/// backoff) instead of ending as a failed login.
#[tokio::test]
async fn an_unreachable_host_is_transient_and_says_why() {
    let fake = FakeSsh::new(Mode::Fail { delay_ms: 0, stderr: UNREACHABLE });
    let share = SshConnectionShare::new();
    let error = share.client_arguments(&fake.target()).await.unwrap_err();
    assert!(error.is_transient(), "{error}");
    assert!(!error.refused_permanently(), "{error}");
    assert!(error.to_string().ends_with(UNREACHABLE), "{error}");
    let error = bootstrap(&fake, &share).connect().await.unwrap_err();
    assert!(error.is_retryable_carrier_failure(), "{error}");
}

/// A master started with no controlling terminal is tethered to this
/// process: the watchdog in its group kills it when this process ends, even
/// by SIGKILL, so no authenticated ssh outlives its client.
#[tokio::test]
async fn a_master_without_a_terminal_is_tethered_to_its_client() {
    let fake = FakeSsh::new(Mode::Serve { delay_ms: 0 });
    let share = SshConnectionShare::new();
    share.client_arguments(&fake.target()).await.unwrap();
    let pid = fake.master_pid().unwrap();
    // SAFETY: getpgid only reads the group of a process.
    let group = unsafe { libc::getpgid(pid) };
    // SAFETY: as above, for this process.
    let own_group = unsafe { libc::getpgid(0) };
    if own_group == group {
        // The test runs on a terminal: ssh stays in its foreground group.
        return;
    }
    assert_eq!(group, pid, "the master leads its own group");
    let inner = share.inner.as_ref().expect("an enabled share");
    let targets: Vec<SharedTarget> = inner.masters.lock().await.values().cloned().collect();
    let mut tethered = false;
    for target in targets {
        if let Some(Shared::Master(master)) = target.shared.lock().await.as_ref() {
            tethered |= master.process.as_ref().is_some_and(|process| process.tether.is_some());
        }
    }
    assert!(tethered, "the master has a tether");
}

#[tokio::test]
async fn caller_connection_sharing_is_left_alone() {
    let fake = FakeSsh::new(Mode::Serve { delay_ms: 0 });
    let share = SshConnectionShare::new();
    for extra in [
        vec!["-S".to_owned(), "/tmp/theirs".to_owned()],
        vec!["-oControlPath=/tmp/theirs".to_owned()],
        vec!["-o".to_owned(), "ControlMaster=auto".to_owned()],
        vec!["-M".to_owned()],
        // These fork the run away or make no connection at all.
        vec!["-f".to_owned()],
        vec!["-Nf".to_owned()],
        vec!["-G".to_owned()],
        vec!["-V".to_owned()],
        vec!["-O".to_owned(), "check".to_owned()],
        vec!["-oForkAfterAuthentication=yes".to_owned()],
    ] {
        let target = SshTarget { extra_args: extra.clone(), ..fake.target() };
        assert!(share.client_arguments(&target).await.unwrap().is_empty(), "{extra:?}");
    }
    assert!(fake.lines().is_empty(), "{:?}", fake.lines());
}

#[tokio::test]
async fn dropping_the_share_ends_the_master_and_removes_its_socket() {
    let fake = FakeSsh::new(Mode::Serve { delay_ms: 0 });
    let share = SshConnectionShare::new();
    let socket = control_path(&share.client_arguments(&fake.target()).await.unwrap());
    let directory = socket.parent().unwrap().to_path_buf();
    assert_eq!(
        std::fs::metadata(&directory).unwrap().permissions().mode() & 0o777,
        0o700,
        "the control socket directory is private"
    );
    drop(share);
    wait_until(|| fake.lines().iter().any(|line| line == "master terminated")).await;
    wait_until(|| !directory.exists()).await;
    assert!(!socket.exists());
}

#[tokio::test]
async fn a_dead_master_is_replaced_by_one_new_authentication() {
    let fake = FakeSsh::new(Mode::Serve { delay_ms: 0 });
    let share = SshConnectionShare::new();
    let socket = control_path(&share.client_arguments(&fake.target()).await.unwrap());
    // The connection dropped: ssh is gone and its socket with it.
    std::fs::remove_file(&socket).unwrap();
    let replacement = share.client_arguments(&fake.target()).await.unwrap();
    assert_ne!(control_path(&replacement), socket);
    assert_eq!(fake.authentications(), 2, "{:?}", fake.lines());
}

/// OpenSSH before 7.7 keeps stdout open after `LocalCommand`: the ready
/// line alone must be enough.
#[tokio::test]
async fn ready_line_suffices_when_ssh_keeps_stdout_open() {
    let fake = FakeSsh::new(Mode::ServeKeepingStdout);
    let share = SshConnectionShare::new();
    let arguments =
        tokio::time::timeout(Duration::from_secs(10), share.client_arguments(&fake.target()))
            .await
            .expect("the ready line, not EOF, ends the wait")
            .unwrap();
    assert!(control_path(&arguments).exists());
}

/// A cancelled open (a timeout, a shutdown) while ssh still waits for the
/// password ends that ssh, so no stray process keeps prompting.
#[tokio::test]
async fn cancelling_a_pending_master_ends_its_ssh() {
    let fake = FakeSsh::new(Mode::Serve { delay_ms: 30_000 });
    let share = SshConnectionShare::new();
    let target = fake.target();
    let mut open = Box::pin(share.client_arguments(&target));
    tokio::select! {
        _ = &mut open => panic!("the master cannot be ready yet"),
        () = wait_until(|| fake.master_pid().is_some()) => {}
    }
    let pid = fake.master_pid().unwrap();
    // Dropping the boxed future cancels the open, as a timeout would.
    drop(open);
    wait_until(|| !process_running(pid)).await;
}

/// The master sends keepalives, so a silently dead connection is noticed
/// instead of hanging every run through it.
#[test]
fn master_arguments_enable_keepalives() {
    let arguments = master_arguments(Path::new("/tmp/s"));
    assert!(arguments.iter().any(|argument| argument == "ServerAliveInterval=15"));
    assert!(arguments.iter().any(|argument| argument == "ServerAliveCountMax=3"));
}

/// The private master never forwards the local agent or X11, even when
/// the person's arguments ask for it; a port forward they asked for stays.
#[test]
fn private_master_turns_forwarding_off() {
    let arguments = private_master_ssh_arguments(
        None,
        &["-A".to_owned(), "-XY".to_owned()],
        "person@password-host",
    );
    for forbidden in ["-A", "-X", "-Y", "-XY"] {
        assert!(!arguments.iter().any(|argument| argument == forbidden), "{arguments:?}");
    }
    for required in ["ForwardAgent=no", "ForwardX11=no", "ClearAllForwardings=yes"] {
        assert!(arguments.iter().any(|argument| argument == required), "{arguments:?}");
    }
    let forwarding = private_master_ssh_arguments(
        None,
        &["-L".to_owned(), "8080:localhost:80".to_owned()],
        "person@password-host",
    );
    assert!(forwarding.iter().any(|argument| argument == "ForwardAgent=no"), "{forwarding:?}");
    assert!(!forwarding.iter().any(|argument| argument == "ClearAllForwardings=yes"));
}

#[test]
fn control_paths_escape_ssh_percent_tokens() {
    assert_eq!(control_path_value(Path::new("/tmp/a%b")), "/tmp/a%%b");
}

/// Waits for a background process's effect, bounded so a failure ends.
async fn wait_until(mut condition: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(10);
    while !condition() {
        assert!(Instant::now() < deadline, "condition not reached within 10s");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

/// A prompt at one host cannot block reuse or opening at another host.
#[tokio::test]
async fn pending_authentication_does_not_lock_other_targets() {
    let blocked = FakeSsh::new(Mode::AwaitRelease);
    let ready = FakeSsh::new(Mode::Serve { delay_ms: 0 });
    let fresh = FakeSsh::new(Mode::Serve { delay_ms: 0 });
    let share = SshConnectionShare::new();
    let ready_args = share.client_arguments(&ready.target()).await.unwrap();
    let target = blocked.target();
    let mut pending = Box::pin(share.client_arguments(&target));
    tokio::select! {
        result = &mut pending => panic!("authentication must wait: {result:?}"),
        () = wait_until(|| blocked.master_pid().is_some()) => {}
    }
    tokio::time::timeout(Duration::from_secs(10), async {
        assert_eq!(share.client_arguments(&ready.target()).await.unwrap(), ready_args);
        assert!(!share.client_arguments(&fresh.target()).await.unwrap().is_empty());
    })
    .await
    .expect("another target must not wait for the blocked password prompt");
    std::fs::write(blocked.log.with_extension("log.release"), "ready").unwrap();
    assert!(!pending.await.unwrap().is_empty());
    assert_eq!(ready.authentications(), 1);
}

#[tokio::test]
async fn unavailable_socket_is_retried_once_on_reconnect() {
    let fake = FakeSsh::new(Mode::NoSocketOnce);
    let live = FakeSsh::new(Mode::Serve { delay_ms: 0 });
    let share = SshConnectionShare::new();
    let live_args = share.client_arguments(&live.target()).await.unwrap();
    let target = fake.target();
    assert!(share.client_arguments(&target).await.unwrap().is_empty());
    assert!(share.client_arguments(&target).await.unwrap().is_empty());
    assert_eq!(fake.authentications(), 1, "no repeated prompts within one connect");
    share.retry_unavailable(std::slice::from_ref(&target)).await;
    let (first, second) =
        tokio::join!(share.client_arguments(&target), share.client_arguments(&target));
    let first = first.unwrap();
    assert!(!first.is_empty());
    assert_eq!(first, second.unwrap());
    assert_eq!(fake.authentications(), 2);
    assert_eq!(share.client_arguments(&live.target()).await.unwrap(), live_args);
    assert_eq!(live.authentications(), 1, "reconnect preserves a live master");
}

/// One login in flight per host: an unattended open whose login hangs starts no second ssh, for
/// any number of runs that wait on it, and runs that give up (a wave takes a racer's place, a
/// round ends) do not end the login: the share owns it.
#[tokio::test]
async fn an_unattended_open_keeps_one_login_in_flight_and_outlives_its_runs() {
    if ssh_can_prompt() {
        return;
    }
    let fake = FakeSsh::new(Mode::HangFirst);
    let share = SshConnectionShare::new().with_unattended_dials();
    let target = fake.target();

    for _ in 0..3 {
        let waited = tokio::time::timeout(Duration::from_millis(700), async {
            let (first, second) =
                tokio::join!(share.client_arguments(&target), share.client_arguments(&target));
            (first.is_ok(), second.is_ok())
        })
        .await;
        assert!(waited.is_err(), "the hung login answered");
    }

    assert_eq!(fake.authentications(), 1, "{:?}", fake.lines());
    let master = fake.master_pid().expect("the login started");
    assert!(process_running(master), "a run that gave up ended the login");
    let timeouts = std::fs::read_to_string(fake.log.with_extension("log.timeouts")).unwrap();
    assert_eq!(timeouts.trim(), MASTER_DIAL_CONNECT_SECS.to_string());
}

/// No login into a path that does not reach the host: the dial probes the host's ssh port first
/// (TEST-NET-1, RFC 5737, reaches no host), and logs in only after [`dial::BLIND_LOGIN_AFTER`]
/// without an answer (the probes may not see every path ssh can take), once.
#[tokio::test]
async fn an_unattended_open_logs_in_only_once_the_host_answers() {
    if ssh_can_prompt() {
        // The attended path opens at once (a person may answer); this is the unattended one.
        return;
    }
    let fake = FakeSsh::new(Mode::Serve { delay_ms: 0 });
    std::fs::write(fake.log.with_extension("log.config"), "hostname 192.0.2.1\nport 22\n").unwrap();
    let share = SshConnectionShare::new().with_unattended_dials();
    let began = Instant::now();

    let opened = tokio::time::timeout(
        dial::BLIND_LOGIN_AFTER + Duration::from_secs(5),
        share.client_arguments(&fake.target()),
    )
    .await
    .expect("the run waited past its bound");

    assert!(opened.is_ok(), "{opened:?}");
    assert!(
        began.elapsed() >= dial::BLIND_LOGIN_AFTER,
        "a login went out before the probes' bound"
    );
    assert_eq!(fake.authentications(), 1, "{:?}", fake.lines());
}

/// A host that stays down gets few logins: the dial's first login with no probe answer goes out
/// after [`dial::BLIND_LOGIN_AFTER`]; it cannot reach the host, so the next one waits twice as
/// long. Within `2 * BLIND_LOGIN_AFTER + 4 s` there is one login, not two (the dial keeps going
/// after the run that asked for it gave up).
#[tokio::test]
async fn a_host_that_stays_down_gets_ever_fewer_logins() {
    if ssh_can_prompt() {
        return;
    }
    let fake = FakeSsh::new(Mode::Fail { delay_ms: 0, stderr: UNREACHABLE });
    std::fs::write(fake.log.with_extension("log.config"), "hostname 192.0.2.1\nport 22\n").unwrap();
    let share = SshConnectionShare::new().with_unattended_dials();
    let began = Instant::now();

    let error = share.client_arguments(&fake.target()).await.unwrap_err();
    assert!(error.is_transient(), "{error}");
    tokio::time::sleep_until((began + dial::BLIND_LOGIN_AFTER * 2 + Duration::from_secs(4)).into())
        .await;

    assert_eq!(fake.authentications(), 1, "{:?}", fake.lines());
}

/// A redial run that gives up on a host that stays down leaves the dial running: the next run
/// joins it and its slower blind logins, and starts no dial (and no login) of its own.
#[tokio::test]
async fn a_second_run_joins_the_dial_the_first_run_gave_up_on() {
    if ssh_can_prompt() {
        return;
    }
    let fake = FakeSsh::new(Mode::Fail { delay_ms: 0, stderr: UNREACHABLE });
    std::fs::write(fake.log.with_extension("log.config"), "hostname 192.0.2.1\nport 22\n").unwrap();
    let share = SshConnectionShare::new().with_unattended_dials();
    let began = Instant::now();

    let first = share.client_arguments(&fake.target()).await.unwrap_err();
    let second = share.client_arguments(&fake.target()).await.unwrap_err();
    assert!(first.is_transient() && second.is_transient(), "{first} / {second}");
    tokio::time::sleep_until((began + dial::BLIND_LOGIN_AFTER * 2 + Duration::from_secs(4)).into())
        .await;

    assert_eq!(fake.authentications(), 1, "{:?}", fake.lines());
}

/// One login to a host in flight at a time, across shares of the process: a second share's run
/// whose host answered waits for the slot, and gives up after [`dial::UNREACHED_WAIT`] with a
/// transient "login in flight" (the link redials), never with a second login.
#[tokio::test]
async fn a_run_that_waits_for_the_login_slot_gives_up_in_time() {
    if ssh_can_prompt() {
        return;
    }
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let fake = FakeSsh::new(Mode::AwaitRelease);
    std::fs::write(
        fake.log.with_extension("log.config"),
        format!("hostname 127.0.0.1\nport {port}\n"),
    )
    .unwrap();
    let first = SshConnectionShare::new().with_unattended_dials();
    let second = SshConnectionShare::new().with_unattended_dials();
    let target = fake.target();
    let held = tokio::spawn({
        let target = target.clone();
        async move { first.client_arguments(&target).await.map(|_| first) }
    });
    wait_until(|| fake.authentications() == 1).await;
    let began = Instant::now();

    let error = second.client_arguments(&target).await.unwrap_err();

    assert!(matches!(error, SshConnectionError::LoginInFlight), "{error}");
    assert!(error.is_transient(), "{error}");
    assert!(began.elapsed() >= dial::UNREACHED_WAIT, "gave up after {:?}", began.elapsed());
    assert_eq!(fake.authentications(), 1, "{:?}", fake.lines());
    std::fs::write(fake.log.with_extension("log.release"), "").unwrap();
    let _first = held.await.unwrap().unwrap();
    drop(listener);
}

/// An unhedged share (the default) still opens one master: a second would prompt a person
/// again.
#[tokio::test]
async fn an_unhedged_open_starts_one_master() {
    let fake = FakeSsh::new(Mode::HangFirst);
    let share = SshConnectionShare::new();
    let target = fake.target();
    let opened =
        tokio::time::timeout(Duration::from_secs(2), share.client_arguments(&target)).await;
    assert!(opened.is_err(), "the hung master answered");
    assert_eq!(fake.authentications(), 1, "{:?}", fake.lines());
}
