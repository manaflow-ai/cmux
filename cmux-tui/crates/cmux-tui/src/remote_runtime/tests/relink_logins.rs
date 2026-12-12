//! A relink costs at most one ssh login. A cut longer than the daemon's resume lease and a
//! daemon restart both end in a new session: the redial finds the session gone and the relink
//! opens a new one. Each cost an ssh login before (the redial dialed on its own connection, and
//! the relink found the old master dead), two in all on a slow path. Now the redial opens one
//! master and the relink rides it; after a restart the redial keeps the master a clean end of
//! the link just proved, so neither costs a login.
//!
//! The host here is a real daemon behind a stand-in ssh. The stand-in emulates what OpenSSH
//! does with `ControlMaster`/`ControlPath` (a master listens on its control socket; a run whose
//! control socket answers goes through it; any other run connects on its own) and writes one
//! line for each connection that authenticates (`login-master`, `login-direct`), when its login
//! ended (`ready`), and each run through a master (`mux`). A login that starts while an earlier
//! one of this host is still logging in (started, not ready, its process alive) writes
//! `overlap`: never more than one login in flight per host, whatever the outage. The remote
//! command runs on this machine; its `remote-link` pipes stdio to the daemon's socket, as the
//! real one does.

use super::*;
use cmux_remote::admin::{AdminRequest, call_admin, link_admin_socket};
use cmux_remote::daemon::{DaemonSessionPolicy, UnixServer};

/// Bounds a step that waits for an event; a passing run never waits this long.
const HANG_GUARD: Duration = Duration::from_secs(30);

const STAND_IN_SSH: &str = r#"#!/usr/bin/env python3
import fcntl, os, signal, socket, subprocess, sys, time
here = os.path.dirname(os.path.abspath(__file__))
WITH_VALUE = set("BbcDEeFIiJLlmOoPpQRSWw")
args = sys.argv[1:]
if "-G" in args:
    # `ssh -G`: no host address to probe, so the share's dial logs in without probing.
    sys.exit(1)
options = {}
i = 0
while i < len(args):
    word = args[i]
    if word == "--":
        i += 1
        break
    if not word.startswith("-") or word == "-":
        break
    i += 1
    body = word[1:]
    for at, flag in enumerate(body):
        if flag in WITH_VALUE:
            if at + 1 < len(body):
                value = body[at + 1:]
            else:
                value = args[i] if i < len(args) else ""
                i += 1
            if flag == "o":
                key, _, setting = value.partition("=")
                options.setdefault(key.lower(), setting)
            break
command = args[i + 1:]

def note(word):
    with open(os.path.join(here, "ssh.log"), "a") as log:
        log.write(f"{word} {os.getpid()} {time.monotonic():.3f}\n")

def alive(pid):
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    state = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)],
                           capture_output=True, text=True).stdout.strip()
    return bool(state) and not state.startswith("Z")

def login(word):
    # Under a lock, so two logins that start together both see each other.
    with open(os.path.join(here, "ssh.lock"), "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        started, ended = [], set()
        try:
            with open(os.path.join(here, "ssh.log")) as log:
                for line in log:
                    parts = line.split()
                    if len(parts) >= 2 and parts[0] in ("login-master", "login-direct"):
                        started.append(parts[1])
                    elif len(parts) >= 2 and parts[0] == "ready":
                        ended.add(parts[1])
        except FileNotFoundError:
            pass
        for pid in started:
            if pid not in ended and alive(int(pid)):
                note("overlap-with-" + pid)
        note(word)

def unreachable():
    note("unreachable")
    sys.stderr.write("ssh: connect to host stub-host port 22: Network is unreachable\n")
    sys.exit(255)

cut = os.path.exists(os.path.join(here, "cut"))
path = options.get("controlpath", "none")
if options.get("controlmaster", "no") == "yes":
    if cut:
        unreachable()
    login("login-master")
    # A login that never ends (a host stuck in its authentication): the first after the file
    # appears hangs.
    try:
        os.rename(os.path.join(here, "hang-login"), os.path.join(here, "hung-login"))
        while True:
            signal.pause()
    except FileNotFoundError:
        pass
    # A slow path: a login takes the file's seconds.
    try:
        with open(os.path.join(here, "slow-login")) as slow:
            time.sleep(float(slow.read().strip() or "1.2"))
    except FileNotFoundError:
        pass
    listener = socket.socket(socket.AF_UNIX)
    listener.bind(path)
    listener.listen(64)
    def end(*_):
        try:
            os.unlink(path)
        finally:
            os._exit(0)
    signal.signal(signal.SIGTERM, end)
    local = options.get("localcommand", "")
    note("ready")
    if local.startswith("echo "):
        sys.stdout.write(local[5:] + "\n")
        sys.stdout.flush()
    while True:
        signal.pause()

through = False
if path != "none":
    probe = socket.socket(socket.AF_UNIX)
    try:
        probe.connect(path)
        through = True
    except OSError:
        pass
    finally:
        probe.close()
if through and cut:
    sys.stderr.write("mux_client_request_session: read from master failed: Broken pipe\n")
    sys.exit(255)
if not through and path != "none" and options.get("proxycommand") == "false":
    # OpenSSH with no control socket and ProxyCommand=false: no connection, no login.
    note("nofallback")
    sys.stderr.write("kex_exchange_identification: Connection closed by remote host\n")
    sys.exit(255)
if not through and cut:
    unreachable()
if through:
    note("mux")
else:
    login("login-direct")
    note("ready")
# One word is a shell line (a folded probe); words are run as they are, so this process
# becomes the remote command and a kill of it ends the command. Any other shell line (an
# install's steps) is refused: no test here installs.
if len(command) == 1 and "remote-probe --json" not in command[0]:
    note("refused-command")
    sys.stderr.write("stand-in host: only the probe and the link run here\n")
    sys.exit(1)
if len(command) == 1:
    os.execv("/bin/sh", ["sh", "-c", command[0]])
os.execv(command[0], command)
"#;

const STAND_IN_REMOTE_BINARY: &str = r#"#!/usr/bin/env python3
import os, socket, sys, threading, time
here = os.path.dirname(os.path.abspath(__file__))
def note(word):
    with open(os.path.join(here, "ssh.log"), "a") as log:
        log.write(f"{word} {os.getpid()} {time.monotonic():.3f}\n")
if sys.argv[1:3] == ["remote-probe", "--json"]:
    # Each probe answers the first line of `probes` and drops it, keeping the last.
    note("probe")
    with open(os.path.join(here, "probes")) as answers:
        lines = answers.read().splitlines()
    sys.stdout.write(lines[0] + "\n")
    if len(lines) > 1:
        with open(os.path.join(here, "probes"), "w") as answers:
            answers.write("\n".join(lines[1:]) + "\n")
    sys.exit(0)
if sys.argv[1:2] != ["remote-link"]:
    sys.exit(2)
note("link")
# A host whose daemon restarts: the next link start waits for the new daemon (the test opens
# the gate once it serves), as `remote-link` waits for the daemon it starts. One link only.
gate = os.path.join(here, "daemon-gate")
if os.path.exists(gate):
    with open(gate) as opened:
        opened.read(1)
    try:
        os.unlink(gate)
    except FileNotFoundError:
        pass
# A slow host: the link's start takes longer than a redial wave and the old 2 s freshness.
if os.path.exists(os.path.join(here, "slow")):
    time.sleep(3)
with open(os.path.join(here, "daemon-path")) as target:
    path = target.read().strip()
daemon = socket.socket(socket.AF_UNIX)
try:
    daemon.connect(path)
except OSError as error:
    sys.stderr.write(f"remote-link: no daemon at {path}: {error}\n")
    sys.exit(1)
def up():
    while True:
        chunk = os.read(0, 65536)
        if not chunk:
            break
        daemon.sendall(chunk)
    try:
        daemon.shutdown(socket.SHUT_WR)
    except OSError:
        pass
threading.Thread(target=up, daemon=True).start()
while True:
    chunk = daemon.recv(65536)
    if not chunk:
        break
    os.write(1, chunk)
sys.exit(0)
"#;

/// The daemon application's reading of every session; dropped, it drops them all.
struct ReadSessions(tokio::task::JoinHandle<()>);

impl Drop for ReadSessions {
    fn drop(&mut self) {
        self.0.abort();
    }
}

struct StandInHost {
    directory: tempfile::TempDir,
}

impl StandInHost {
    fn new() -> Self {
        let directory = tempfile::tempdir().unwrap();
        write_executable(directory.path().join("ssh"), STAND_IN_SSH);
        write_executable(directory.path().join("cmux-tui"), STAND_IN_REMOTE_BINARY);
        Self { directory }
    }

    fn path(&self, name: &str) -> PathBuf {
        self.directory.path().join(name)
    }

    /// Serves a daemon on a socket of its own and points `remote-link` at it. The same state
    /// folder each time: a restarted daemon keeps its key, as on a host. The daemon's
    /// application reads every session (so the daemon sees a lost link and starts its resume
    /// lease); the returned task ends with the daemon, and aborting it drops every session.
    async fn serve(&self, name: &str, resume_lease: Duration) -> (UnixServer, ReadSessions) {
        let (server, reading, _daemon) = self.serve_daemon(name, resume_lease).await;
        (server, reading)
    }

    /// [`Self::serve`], with the daemon itself, to end its sessions as a stopping daemon does.
    async fn serve_daemon(
        &self,
        name: &str,
        resume_lease: Duration,
    ) -> (UnixServer, ReadSessions, Arc<RemoteDaemon>) {
        let auth =
            AuthDatabase::load_or_create(self.path("daemon"), "relink-logins", true).unwrap();
        let (daemon, mut accepted) = RemoteDaemon::with_policy(
            auth,
            SessionLimits::default(),
            DaemonSessionPolicy { resume_lease },
        )
        .unwrap();
        let socket = self.path(name);
        let server = serve_unix(daemon.clone(), &socket, MAX_CARRIER_FRAME_BYTES).await.unwrap();
        let pending = self.path("daemon-path.next");
        fs::write(&pending, socket.to_string_lossy().as_bytes()).unwrap();
        fs::rename(&pending, self.path("daemon-path")).unwrap();
        let reading = tokio::spawn(async move {
            let mut sessions = tokio::task::JoinSet::new();
            while let Some(connection) = accepted.recv().await {
                sessions
                    .spawn(async move { while let Ok(Some(_)) = connection.receive().await {} });
            }
        });
        (server, ReadSessions(reading), daemon)
    }

    fn options(&self) -> ClientRuntimeOptions {
        let ssh = SshProviderConfig {
            ssh_binary: self.path("ssh").to_string_lossy().into_owned(),
            remote_binary: self.path("cmux-tui").to_string_lossy().into_owned(),
            connection_share: cmux_remote::ssh_control::SshConnectionShare::new()
                .with_unattended_dials(),
            ..SshProviderConfig::default()
        };
        let providers = test_providers(ssh.clone());
        let route = ResolvedRouteCandidate::resolve(
            Url::parse("ssh://person@stub-host").unwrap(),
            BTreeMap::new(),
            &providers,
        )
        .unwrap();
        let mut options = reconnect_test_options(vec![route]);
        options.providers = providers;
        options.ssh = ssh;
        options.auth = ClientAuthMode::Carrier;
        options.reconnect = ReconnectPolicy {
            initial_delay: Duration::from_millis(10),
            maximum_delay: Duration::from_millis(200),
            attempt_timeout: Duration::from_secs(5),
            full_jitter: false,
            heartbeat_interval: None,
            redial_budget: cmux_remote::connection::RedialBudget {
                capacity: 1_000,
                refill_interval: Duration::from_millis(1),
            },
            ..ReconnectPolicy::default()
        };
        options.startup_timeout = HANG_GUARD;
        options.state_dir = self.path("client");
        options.local_socket = Some(self.path("client.sock"));
        options.ssh_bootstrap.forced_command = true;
        options.ssh_bootstrap.attempt_timeout = HANG_GUARD;
        options
    }

    fn log(&self) -> Vec<String> {
        fs::read_to_string(self.path("ssh.log"))
            .unwrap_or_default()
            .lines()
            .map(str::to_owned)
            .collect()
    }

    /// The lines the stand-in wrote from line `mark` on that start with `word`.
    fn count_since(&self, mark: usize, word: &str) -> usize {
        self.log().iter().skip(mark).filter(|line| line.starts_with(word)).count()
    }

    /// The network goes away: no new ssh connects, the masters' connections die (their ssh
    /// ends, as a keepalive that gave up ends it) and so does the link's run. Only a recorded
    /// pid that still runs one of this host's stand-ins is signalled.
    fn cut(&self) {
        fs::write(self.path("cut"), b"").unwrap();
        let mine = self.directory.path().to_string_lossy().into_owned();
        for line in self.log() {
            let mut words = line.split(' ');
            let (Some(word), Some(pid)) = (words.next(), words.next()) else { continue };
            if !matches!(word, "login-master" | "mux" | "login-direct") {
                continue;
            }
            let running = std::process::Command::new("ps")
                .args(["-o", "command=", "-p", pid])
                .output()
                .map(|out| String::from_utf8_lossy(&out.stdout).contains(&mine))
                .unwrap_or(false);
            if running {
                let signal = if word == "login-master" { "-TERM" } else { "-KILL" };
                let _ = std::process::Command::new("kill").args([signal, pid]).status();
            }
        }
    }

    fn restore(&self) {
        fs::remove_file(self.path("cut")).unwrap();
    }

    /// No login started while another of this host was in flight.
    fn assert_one_login_in_flight(&self) {
        let overlaps: Vec<String> =
            self.log().into_iter().filter(|line| line.starts_with("overlap")).collect();
        assert!(overlaps.is_empty(), "logins in flight at once: {overlaps:?}; {:?}", self.log());
    }

    /// The link's state word (`connected`, `reconnecting`, ...).
    async fn link_state(&self) -> String {
        let admin = link_admin_socket(&self.path("client.sock"));
        let response = call_admin(&admin, &AdminRequest::LinkState).await.unwrap();
        response
            .result
            .and_then(|result| {
                result.get("state").and_then(|state| state.as_str().map(str::to_owned))
            })
            .unwrap_or_default()
    }

    /// Waits (bounded) until the link is not connected: it saw its carrier go.
    async fn await_not_connected(&self) {
        tokio::time::timeout(HANG_GUARD, async {
            while self.link_state().await == "connected" {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .expect("the link did not see its carrier go");
    }
}

async fn start(options: ClientRuntimeOptions) -> ClientRuntimeHandle {
    tokio::time::timeout(
        HANG_GUARD,
        tokio::task::spawn_blocking(move || start_recovering_client_runtime(options, || true)),
    )
    .await
    .expect("the link did not start")
    .unwrap()
    .expect("the link did not start")
}

async fn await_ready(host: &StandInHost) {
    let admin = link_admin_socket(&host.path("client.sock"));
    let response =
        call_admin(&admin, &AdminRequest::AwaitReady { within_ms: 20_000 }).await.unwrap();
    assert!(response.ok, "the link was not ready: {:?}", response.error);
}

/// The cut outlives the daemon's resume lease, so the daemon drops the session. The redial
/// after it reaches the host on one new ssh connection, and the relink's new session rides it.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_cut_longer_than_the_resume_lease_costs_one_ssh_login() {
    logins_after_a_long_cut(Slow::Nothing).await;
}

/// The same on a slow host: each link's start takes 3 s, longer than a redial wave (750 ms).
/// The round's later waves keep the master its first dial opened; replacing it would end the
/// handshake in flight and cost one more login each wave.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_slow_link_start_after_a_long_cut_costs_one_ssh_login() {
    logins_after_a_long_cut(Slow::LinkStart).await;
}

/// On a path where a login takes 7 s, many redial waves long, the redial after a long cut waits
/// for the one login in flight instead of starting another beside it.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_slow_login_after_a_long_cut_costs_one_ssh_login() {
    logins_after_a_long_cut(Slow::Login).await;
}

#[derive(PartialEq)]
enum Slow {
    Nothing,
    LinkStart,
    Login,
}

async fn logins_after_a_long_cut(slow: Slow) {
    let host = StandInHost::new();
    let lease = Duration::from_millis(400);
    let (server, _clients) = host.serve("daemon.sock", lease).await;
    let mut options = host.options();
    if slow == Slow::Login {
        options.reconnect.attempt_timeout = Duration::from_secs(15);
    }
    let runtime = start(options).await;
    let mut sessions = runtime.subscribe_sessions();
    await_ready(&host).await;
    assert_eq!(host.count_since(0, "login"), 1, "the first connect: {:?}", host.log());

    host.cut();
    // A fixed outage, four leases long: the daemon gives the session up meanwhile.
    tokio::time::sleep(lease * 4).await;
    let mark = host.log().len();
    match slow {
        Slow::Nothing => {}
        Slow::LinkStart => fs::write(host.path("slow"), b"").unwrap(),
        Slow::Login => fs::write(host.path("slow-login"), b"7").unwrap(),
    }
    host.restore();
    // A person's act ends any backoff at once.
    let act = tokio::spawn({
        let admin = link_admin_socket(&host.path("client.sock"));
        async move { call_admin(&admin, &AdminRequest::AwaitReady { within_ms: 1 }).await }
    });
    if tokio::time::timeout(HANG_GUARD, sessions.changed()).await.is_err() {
        let admin = link_admin_socket(&host.path("client.sock"));
        let state = call_admin(&admin, &AdminRequest::LinkState).await;
        panic!("no new session after the cut; ssh runs: {:?}; link: {state:?}", host.log());
    }
    await_ready(&host).await;
    let _ = act.await;

    let after = &host.log()[mark..];
    assert_eq!(host.count_since(mark, "login"), 1, "logins after the cut: {after:?}");
    assert!(host.count_since(mark, "mux") >= 2, "the redial and the relink: {after:?}");
    host.assert_one_login_in_flight();

    tokio::task::spawn_blocking(move || runtime.shutdown()).await.unwrap().unwrap();
    server.shutdown().await.unwrap();
}

/// A carrier drop (the connection dies, the session stays held): the resume costs one login,
/// and no login starts beside it.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_carrier_drop_keeps_one_login_in_flight() {
    let host = StandInHost::new();
    let lease = cmux_remote::daemon::DEFAULT_RESUME_LEASE;
    let (server, _clients) = host.serve("daemon.sock", lease).await;
    let runtime = start(host.options()).await;
    await_ready(&host).await;
    let mark = host.log().len();

    host.cut();
    host.await_not_connected().await;
    host.restore();
    await_ready(&host).await;
    assert_eq!(host.link_state().await, "connected");

    let after = &host.log()[mark..];
    assert_eq!(host.count_since(mark, "login"), 1, "logins after the drop: {after:?}");
    host.assert_one_login_in_flight();

    tokio::task::spawn_blocking(move || runtime.shutdown()).await.unwrap().unwrap();
    server.shutdown().await.unwrap();
}

/// A link that starts while the host cannot be reached dials one login at a time until it can,
/// then logs in once.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_offline_start_keeps_one_login_in_flight() {
    let host = StandInHost::new();
    let lease = cmux_remote::daemon::DEFAULT_RESUME_LEASE;
    let (server, _clients) = host.serve("daemon.sock", lease).await;
    fs::write(host.path("cut"), b"").unwrap();
    let starting = tokio::spawn(start(host.options()));
    // A fixed offline time, many redial attempts long.
    tokio::time::sleep(Duration::from_secs(2)).await;
    assert!(!starting.is_finished(), "the link started with no host: {:?}", host.log());
    host.restore();
    let runtime = starting.await.unwrap();
    await_ready(&host).await;

    assert_eq!(host.count_since(0, "login"), 1, "logins: {:?}", host.log());
    host.assert_one_login_in_flight();

    tokio::task::spawn_blocking(move || runtime.shutdown()).await.unwrap().unwrap();
    server.shutdown().await.unwrap();
}

/// A login that never ends (a host stuck in its authentication) holds the host's one login slot
/// until the share's unattended login timeout ends it; only then does the next login start.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_hung_login_keeps_one_login_in_flight() {
    let host = StandInHost::new();
    let lease = cmux_remote::daemon::DEFAULT_RESUME_LEASE;
    let (server, _clients) = host.serve("daemon.sock", lease).await;
    let runtime = start(host.options()).await;
    await_ready(&host).await;
    let mark = host.log().len();

    host.cut();
    host.await_not_connected().await;
    fs::write(host.path("hang-login"), b"").unwrap();
    host.restore();
    let admin = link_admin_socket(&host.path("client.sock"));
    // The hung login's 30 s, and the next login.
    let response =
        call_admin(&admin, &AdminRequest::AwaitReady { within_ms: 60_000 }).await.unwrap();
    assert!(response.ok, "the link was not ready: {:?}", response.error);
    assert_eq!(host.link_state().await, "connected", "{:?}", host.log());

    let after = &host.log()[mark..];
    assert!(host.path("hung-login").exists(), "no login hung: {after:?}");
    assert_eq!(host.count_since(mark, "login"), 2, "the hung login and the next: {after:?}");
    host.assert_one_login_in_flight();

    tokio::task::spawn_blocking(move || runtime.shutdown()).await.unwrap().unwrap();
    server.shutdown().await.unwrap();
}

/// A daemon restart ends the link with the remote command's own exit, over a connection that
/// works: the redial and the relink ride the same master, with no new ssh login.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_daemon_restart_costs_no_ssh_login() {
    let host = StandInHost::new();
    let lease = cmux_remote::daemon::DEFAULT_RESUME_LEASE;
    let (first, first_clients) = host.serve("daemon-a.sock", lease).await;
    let runtime = start(host.options()).await;
    let mut sessions = runtime.subscribe_sessions();
    await_ready(&host).await;
    let mark = host.log().len();

    // The daemon restarts: the old one ends with its sessions, a new one serves on the same
    // state folder (its key and grants), on a socket of its own.
    drop(first_clients);
    first.shutdown().await.unwrap();
    let (second, _second_clients) = host.serve("daemon-b.sock", lease).await;
    if tokio::time::timeout(HANG_GUARD, sessions.changed()).await.is_err() {
        panic!("no new session after the restart; ssh runs: {:?}", host.log());
    }
    await_ready(&host).await;

    let after = &host.log()[mark..];
    assert_eq!(host.count_since(mark, "login"), 0, "logins after the restart: {after:?}");
    assert!(host.count_since(mark, "mux") >= 2, "the redial and the relink: {after:?}");
    host.assert_one_login_in_flight();

    tokio::task::spawn_blocking(move || runtime.shutdown()).await.unwrap().unwrap();
    second.shutdown().await.unwrap();
}

/// A daemon that stops ends its sessions with the notice its client asked for
/// (`session-close-notice-v1`): the client opens its new session on the next daemon at once,
/// with no remote start spent on a resume that daemon must refuse, and no ssh login.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_stopping_daemon_costs_no_resume_attempt() {
    let host = StandInHost::new();
    let lease = cmux_remote::daemon::DEFAULT_RESUME_LEASE;
    let (first, first_clients, first_daemon) = host.serve_daemon("daemon-a.sock", lease).await;
    let runtime = start(host.options()).await;
    let mut sessions = runtime.subscribe_sessions();
    await_ready(&host).await;
    // The next link start waits at this gate until the next daemon serves, as a link start on
    // a host waits for the daemon it starts.
    let gate = host.path("daemon-gate");
    let made = std::process::Command::new("mkfifo").arg(&gate).status().unwrap();
    assert!(made.success(), "mkfifo failed");
    let mark = host.log().len();

    // The first daemon stops: it ends its sessions as a stopping runtime does, then goes, and
    // the next daemon serves on the same state folder.
    first_daemon.stop_taking_links().end_sessions(Duration::from_secs(1)).await;
    drop(first_clients);
    first.shutdown().await.unwrap();
    drop(first_daemon);
    let (second, _second_clients) = host.serve("daemon-b.sock", lease).await;
    let opened = tokio::task::spawn_blocking({
        let gate = gate.clone();
        move || {
            use std::io::Write;
            OpenOptions::new().write(true).open(&gate)?.write_all(b"1")
        }
    });
    match tokio::time::timeout(HANG_GUARD, opened).await {
        Ok(joined) => joined.unwrap().unwrap(),
        Err(_) => {
            // Open the gate's read end here, so the blocked open above returns and the test
            // fails instead of hanging on its blocking task.
            use std::os::unix::fs::OpenOptionsExt;
            let _unblock =
                OpenOptions::new().read(true).custom_flags(libc::O_NONBLOCK).open(&gate);
            panic!("no link start after the daemon stopped; ssh runs: {:?}", host.log())
        }
    }
    if tokio::time::timeout(HANG_GUARD, sessions.changed()).await.is_err() {
        panic!("no new session after the daemon stopped; ssh runs: {:?}", host.log());
    }
    await_ready(&host).await;

    let after = &host.log()[mark..];
    assert_eq!(host.count_since(mark, "login"), 0, "logins after the stop: {after:?}");
    assert_eq!(host.count_since(mark, "mux"), 1, "only the new session's remote start: {after:?}");
    host.assert_one_login_in_flight();

    tokio::task::spawn_blocking(move || runtime.shutdown()).await.unwrap().unwrap();
    second.shutdown().await.unwrap();
}

/// What `remote-probe --json` of this build prints; `app` names another program.
fn probe_answer(app: &str) -> String {
    probe_answer_of(app, None)
}

/// [`probe_answer`] of another build (`other`: its version and identity) when set.
fn probe_answer_of(app: &str, other: Option<&str>) -> String {
    let version = other.unwrap_or(crate::distribution::DISTRIBUTION_VERSION);
    serde_json::to_string(&cmux_remote::ssh_bootstrap::RemoteProbe {
        app: app.into(),
        version: version.into(),
        distribution_version: Some(version.into()),
        npm_bootstrap_version: match other {
            Some(other) => Some(other.into()),
            None => crate::distribution::NPM_BOOTSTRAP_VERSION.map(str::to_owned),
        },
        build_identity: Some(other.unwrap_or(crate::build_identity::identity()).into()),
        remote_protocol: cmux_remote_protocol::REMOTE_PROTOCOL_VERSION,
        remote_protocol_min: None,
        os: "test".into(),
        arch: "test".into(),
        capabilities: Vec::new(),
    })
    .unwrap()
}

/// A first connect whose host has the build it would install runs the binary's probe in the
/// link's own remote exec: one run through the one login's master, where the bootstrap's own
/// probe used to be a run of its own before the link's (on a slow host, a quarter second of the
/// start after an outage).
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_first_connect_probes_in_its_link_exec() {
    let host = StandInHost::new();
    fs::write(host.path("probes"), probe_answer("cmux-tui")).unwrap();
    let (server, _clients) = host.serve("daemon.sock", Duration::from_secs(60)).await;
    let mut options = host.options();
    options.ssh_bootstrap.forced_command = false;
    options.ssh_bootstrap.auto_install = true;
    let runtime = start(options).await;
    await_ready(&host).await;

    let log = host.log();
    assert_eq!(host.count_since(0, "login"), 1, "{log:?}");
    assert_eq!(host.count_since(0, "probe"), 1, "{log:?}");
    assert_eq!(host.count_since(0, "link"), 1, "{log:?}");
    assert_eq!(host.count_since(0, "mux"), 1, "one remote exec for the probe and link: {log:?}");

    tokio::task::spawn_blocking(move || runtime.shutdown()).await.unwrap().unwrap();
    server.shutdown().await.unwrap();
}

/// The fold never decides what the bootstrap would: a probe that does not find the build the
/// bootstrap takes as installed ends that exec, and the bootstrap runs as it did before the
/// fold (its own probe, and an install where it would install), then the link. Here the first
/// probe finds another program and the bootstrap's own finds this build.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_first_connect_whose_folded_probe_finds_another_build_runs_its_bootstrap() {
    let host = StandInHost::new();
    let answers = format!("{}\n{}\n", probe_answer("not-cmux"), probe_answer("cmux-tui"));
    fs::write(host.path("probes"), answers).unwrap();
    let (server, _clients) = host.serve("daemon.sock", Duration::from_secs(60)).await;
    let mut options = host.options();
    options.ssh_bootstrap.forced_command = false;
    options.ssh_bootstrap.auto_install = false;
    let runtime = start(options).await;
    await_ready(&host).await;

    let log = host.log();
    assert_eq!(host.count_since(0, "probe"), 2, "the folded probe, then the bootstrap's: {log:?}");
    assert_eq!(host.count_since(0, "link"), 1, "only a checked binary links: {log:?}");
    assert_eq!(host.count_since(0, "login"), 1, "{log:?}");

    tokio::task::spawn_blocking(move || runtime.shutdown()).await.unwrap().unwrap();
    server.shutdown().await.unwrap();
}

/// The case the first connect's rule exists for: a client that installs finds cmux-tui of
/// another build. A relink's rule would link to it (it frames the link); the bootstrap replaces
/// it. The folded probe refuses it before `remote-link` runs, and the bootstrap takes over (here
/// its install is refused by the stand-in host): no link to that build ever starts.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_first_connect_that_would_install_never_links_another_build() {
    let host = StandInHost::new();
    let other = probe_answer_of("cmux-tui", Some("0.0.1-other-build"));
    fs::write(host.path("probes"), format!("{other}\n")).unwrap();
    let (server, _clients) = host.serve("daemon.sock", Duration::from_secs(60)).await;
    let mut options = host.options();
    options.ssh_bootstrap.forced_command = false;
    options.ssh_bootstrap.auto_install = true;
    // The stand-in host refuses the install's steps, so the start fails at its bootstrap.
    let started = tokio::time::timeout(
        HANG_GUARD,
        tokio::task::spawn_blocking(move || start_recovering_client_runtime(options, || true)),
    )
    .await
    .expect("the start did not end")
    .unwrap();

    let log = host.log();
    // Each try (a recovering start may try again) is a folded probe, then the bootstrap's.
    assert!(host.count_since(0, "probe") >= 2, "the folded probe, then the bootstrap's: {log:?}");
    assert_eq!(host.count_since(0, "link"), 0, "a link to another build: {log:?}");
    match started {
        Ok(runtime) => {
            assert_ne!(host.link_state().await, "connected");
            tokio::task::spawn_blocking(move || runtime.shutdown()).await.unwrap().unwrap();
        }
        Err(error) => {
            let error = format!("{error:#}");
            assert!(error.contains("SSH bootstrap failed"), "{error}");
        }
    }
    server.shutdown().await.unwrap();
}
