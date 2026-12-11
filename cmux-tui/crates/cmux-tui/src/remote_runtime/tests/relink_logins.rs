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
//! line for each connection that authenticates (`login-master`, `login-direct`) and each run
//! through a master (`mux`). The remote command runs on this machine; its `remote-link` pipes
//! stdio to the daemon's socket, as the real one does.

use super::*;
use cmux_remote::admin::{AdminRequest, call_admin, link_admin_socket};
use cmux_remote::daemon::{DaemonSessionPolicy, UnixServer};

/// Bounds a step that waits for an event; a passing run never waits this long.
const HANG_GUARD: Duration = Duration::from_secs(30);

const STAND_IN_SSH: &str = r#"#!/usr/bin/env python3
import os, signal, socket, sys, time
here = os.path.dirname(os.path.abspath(__file__))
WITH_VALUE = set("BbcDEeFIiJLlmOoPpQRSWw")
args = sys.argv[1:]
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

def unreachable():
    note("unreachable")
    sys.stderr.write("ssh: connect to host stub-host port 22: Network is unreachable\n")
    sys.exit(255)

cut = os.path.exists(os.path.join(here, "cut"))
path = options.get("controlpath", "none")
if options.get("controlmaster", "no") == "yes":
    if cut:
        unreachable()
    note("login-master")
    # A slow path: a login takes longer than a hedged open's 750 ms stagger.
    if os.path.exists(os.path.join(here, "slow-login")):
        time.sleep(1.2)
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
if not through and cut:
    unreachable()
note("mux" if through else "login-direct")
# One word is a shell line (a folded probe); words are run as they are, so this process
# becomes the remote command and a kill of it ends the command.
if len(command) == 1:
    os.execv("/bin/sh", ["sh", "-c", command[0]])
os.execv(command[0], command)
"#;

const STAND_IN_REMOTE_BINARY: &str = r#"#!/usr/bin/env python3
import os, socket, sys, threading, time
here = os.path.dirname(os.path.abspath(__file__))
if sys.argv[1:2] != ["remote-link"]:
    sys.exit(2)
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
        let auth =
            AuthDatabase::load_or_create(self.path("daemon"), "relink-logins", true).unwrap();
        let (daemon, mut accepted) = RemoteDaemon::with_policy(
            auth,
            SessionLimits::default(),
            DaemonSessionPolicy { resume_lease },
        )
        .unwrap();
        let socket = self.path(name);
        let server = serve_unix(daemon, &socket, MAX_CARRIER_FRAME_BYTES).await.unwrap();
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
        (server, ReadSessions(reading))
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

/// On a path where a login takes 1.2 s, longer than a hedged open's 750 ms stagger, the open
/// after a long cut waits for the login it started (the share knows the path's login time from
/// the first connect) instead of starting a second login beside it.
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
    if slow == Slow::Login {
        fs::write(host.path("slow-login"), b"").unwrap();
    }
    let lease = Duration::from_millis(400);
    let (server, _clients) = host.serve("daemon.sock", lease).await;
    let runtime = start(host.options()).await;
    let mut sessions = runtime.subscribe_sessions();
    await_ready(&host).await;
    // The first connect's master open is hedged: a stand-in that starts slowly (a cold
    // interpreter on a busy machine) gets a second ssh beside the first after 750 ms.
    assert!(host.count_since(0, "login") >= 1, "the first connect: {:?}", host.log());

    host.cut();
    // A fixed outage, four leases long: the daemon gives the session up meanwhile.
    tokio::time::sleep(lease * 4).await;
    let mark = host.log().len();
    if slow == Slow::LinkStart {
        fs::write(host.path("slow"), b"").unwrap();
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

    tokio::task::spawn_blocking(move || runtime.shutdown()).await.unwrap().unwrap();
    second.shutdown().await.unwrap();
}
