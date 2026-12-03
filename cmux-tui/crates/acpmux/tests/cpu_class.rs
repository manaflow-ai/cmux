//! A session's harness runs as a shell in a terminal does by default (macOS, `cpu_class.rs`): its
//! starter's CPU priority and the default disk tier, and so do the tools its turns run. A session
//! whose profile, the daemon's env or config asks for `background` (`PRIO_DARWIN_BG`) starts at
//! normal class and runs below the GUI's once its start is over: a start has a deadline, and at
//! background class a busy disk held a harness past it (2026-10-30), so the daemon lowers the
//! running harness only after its `session/new` answered; the tools its turns start inherit the
//! class. A start that still misses
//! its deadline at background class runs once more, and a start that misses it names what its
//! harness was doing.
//!
//! The class is read with `ps -o pri=`: the scheduler's base priority, 4 for a background
//! (darwinbg) process, 20 under an agent host's utility clamp (`qos.rs`) and 31 for a default one.
//! The stand-in agent (`fake_agent.py`) logs its own priority as it answers `session/new`
//! (`FAKE_CLASS_LOG`), and a "class-probe" prompt starts a tool and reports its pid.

#![cfg(target_os = "macos")]

#[path = "support/daemon_env.rs"]
mod daemon_env;
// This process runs stand-in agents (the fake agents under tests/). The reference test's
// variable is set as the process starts, never while tests run. `ACPMUX_QOS=background` puts the
// agent hosts this process starts in background class (`qos.rs`), so a hosted harness would
// inherit it: the hosted test checks that its harness clears it at its exec. The in-process hubs
// start their harnesses directly and read no `ACPMUX_QOS`.
// The hermetic environment keeps stand-ins at normal class (`daemon_env::vars`); these tests
// check the product's background class, so this process and its daemons ask for it.
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in().with_env(&[
    ("ACPMUX_TEST_CPU_CLASS_REF", "normal"),
    ("ACPMUX_QOS", "background"),
    ("ACPMUX_SESSION_CPU_CLASS", "background"),
]);

use acpmux::agent::{Attached, ChildAgent};
use acpmux::agent_host::link::{self, HostLauncher};
use acpmux::agent_host::{self, SpawnSpec};
use acpmux::config::{Config, HarnessProfile, PermissionPolicy, StoreMode};
use acpmux::cpu_class::CpuClass;
use acpmux::hub::Hub;
use acpmux::rpc::{Message, method};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
const FAKE_CLAUDE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_claude_auto.py");
/// The scheduler's base priority of a darwinbg process (`MAXPRI_THROTTLE`).
const BACKGROUND_PRI: u32 = 4;
/// `IOPOL_UTILITY`: an agent host's disk tier (`qos.rs`), which a harness must not keep.
const IOPOL_UTILITY: i64 = 4;
/// The in-process daemon's person key (`hub/person.rs`), as a daemon the app started holds one.
const PERSON_KEY: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

fn scratch(tag: &str) -> PathBuf {
    // Short: socket paths must stay under the macOS limit.
    let dir = std::env::temp_dir().join(format!("acp-cpu-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::canonicalize(dir).unwrap()
}

/// `ps -o pri=` of `pid`.
fn base_priority(pid: i32) -> u32 {
    let out = std::process::Command::new("/bin/ps")
        .args(["-o", "pri=", "-p", &pid.to_string()])
        .output()
        .unwrap();
    String::from_utf8_lossy(&out.stdout).trim().parse().unwrap_or_else(|_| {
        panic!("ps -o pri= -p {pid}: {:?}", String::from_utf8_lossy(&out.stdout))
    })
}

/// The class part of `pid`'s priority: the lowest of a few reads. The kernel raises a thread's
/// priority for a moment while it holds what a higher thread waits for (a host read 46 once,
/// under a background class, on a loaded fleet Mac), never lowers it below its class.
fn class_priority(pid: i32) -> u32 {
    (0..5).map(|_| base_priority(pid)).min().unwrap_or(u32::MAX)
}

/// These checks compare a harness's class with its starter's: a runner at background class
/// (set on it by another process, which a child cannot clear) makes them meaningless.
fn runs_above_background() {
    let own = base_priority(std::process::id() as i32);
    assert!(own > BACKGROUND_PRI, "the test process itself runs at background class (pri {own})");
}

/// `ps -o nice=` of `pid`: what a renice changes, and nothing else does (the scheduler priority
/// also decays for a while as a busy process uses the CPU).
fn nice(pid: i32) -> i32 {
    let out = std::process::Command::new("/bin/ps")
        .args(["-o", "nice=", "-p", &pid.to_string()])
        .output()
        .unwrap();
    String::from_utf8_lossy(&out.stdout).trim().parse().unwrap_or_else(|_| {
        panic!("ps -o nice= -p {pid}: {:?}", String::from_utf8_lossy(&out.stdout))
    })
}

/// `ps -o ppid=` of `pid`.
fn parent(pid: i32) -> i32 {
    let out = std::process::Command::new("/bin/ps")
        .args(["-o", "ppid=", "-p", &pid.to_string()])
        .output()
        .unwrap();
    String::from_utf8_lossy(&out.stdout).trim().parse().unwrap()
}

fn kill(pid: i32) {
    // SAFETY: signals one process this test started.
    unsafe { libc::kill(pid, libc::SIGKILL) };
}

/// The JSON a stand-in wrote to `path` (written whole: a rename).
fn read_json(path: &Path) -> Value {
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

/// The ACP client of an in-process daemon, as the app is.
struct Client {
    tx: tokio::sync::mpsc::Sender<String>,
    rx: tokio::sync::mpsc::Receiver<String>,
    next: i64,
}

impl Client {
    async fn request(&mut self, m: &str, params: Value) -> Result<Value, String> {
        self.next += 1;
        let id = self.next;
        self.tx.send(Message::request(id, m, params).to_line()).await.unwrap();
        loop {
            let line = tokio::time::timeout(Duration::from_secs(60), self.rx.recv())
                .await
                .expect("timeout waiting for response")
                .expect("connection closed");
            if let Message::Response { id: rid, result, error } = Message::parse(&line).unwrap()
                && rid == id
            {
                return match error {
                    Some(e) => Err(e.message),
                    None => Ok(result.unwrap_or(Value::Null)),
                };
            }
        }
    }

    async fn new_session(&mut self, dir: &Path, name: &str) -> Result<String, String> {
        let params = json!({"cwd": dir, "mcpServers": [], "_meta": {"acpmux": {"name": name}}});
        let created = self.request(method::SESSION_NEW, params).await?;
        Ok(created["sessionId"].as_str().unwrap().to_owned())
    }

    /// A "class-probe" turn: the pid of the tool it started.
    async fn probe_tool(&mut self, id: &str, dir: &Path) -> i32 {
        let out = dir.join("tool.json");
        let text = format!("class-probe: {}", out.display());
        let prompt = json!({"sessionId": id, "prompt": [{"type": "text", "text": text}]});
        self.request(method::SESSION_PROMPT, prompt).await.unwrap();
        read_json(&out)["sleeper"].as_i64().unwrap() as i32
    }
}

/// An in-process daemon whose one harness is the stand-in agent with `env` (its direct child: no
/// agent hosts), and its person client.
async fn daemon(env: BTreeMap<String, String>) -> (Arc<Hub>, Client) {
    runs_above_background();
    let profile: HarnessProfile =
        serde_json::from_value(json!({"argv": ["python3", FAKE], "env": env})).unwrap();
    let mut cfg = Config {
        harnesses: BTreeMap::from([("fake".to_owned(), profile)]),
        default_harness: Some("fake".into()),
        ..Default::default()
    };
    cfg.store.mode = StoreMode::Memory;
    cfg.permission_policy = PermissionPolicy::ApproveAll;
    let store = acpmux::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let _ = hub.person.install_spawn_key(PERSON_KEY);
    let (in_tx, in_rx) = tokio::sync::mpsc::channel(64);
    let (out_tx, out_rx) = tokio::sync::mpsc::channel(4096);
    tokio::spawn(acpmux::server::serve_connection(hub.clone(), in_rx, out_tx));
    let mut client = Client { tx: in_tx, rx: out_rx, next: 0 };
    let init = client
        .request(method::INITIALIZE, json!({"protocolVersion": 1, "clientInfo": {"name": "test"}}))
        .await
        .unwrap();
    let challenge = &init["_meta"]["acpmux"]["personChallenge"];
    let proof = acpmux::hub::person::person_proof(
        PERSON_KEY,
        acpmux::hub::person::TRANSPORT_UNIX,
        challenge["nonce"].as_str().unwrap(),
        challenge["connection"].as_str().unwrap(),
    )
    .unwrap();
    client.request("_acpmux/person_prove", json!({"proof": proof})).await.unwrap();
    (hub, client)
}

/// A connection that is not the person (no `_acpmux/person_prove`): an agent's or a lane's
/// `acpmux` client.
fn agent_client(hub: &Arc<Hub>) -> Client {
    let (in_tx, in_rx) = tokio::sync::mpsc::channel(64);
    let (out_tx, out_rx) = tokio::sync::mpsc::channel(4096);
    tokio::spawn(acpmux::server::serve_connection(hub.clone(), in_rx, out_tx));
    Client { tx: in_tx, rx: out_rx, next: 0 }
}

/// The stand-in's env: its class log in `dir`, plus `more`.
fn logged(dir: &Path, more: &[(&str, &str)]) -> BTreeMap<String, String> {
    let mut env = BTreeMap::from([(
        "FAKE_CLASS_LOG".to_owned(),
        dir.join("class.log").to_string_lossy().into_owned(),
    )]);
    env.extend(more.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())));
    env
}

/// Each harness's (pid, priority as it answered `session/new`), oldest first.
fn class_log(dir: &Path) -> Vec<(i32, u32)> {
    std::fs::read_to_string(dir.join("class.log"))
        .unwrap_or_default()
        .lines()
        .map(|l| {
            let v: Value = serde_json::from_str(l).unwrap();
            (v["pid"].as_i64().unwrap() as i32, v["pri"].as_u64().unwrap() as u32)
        })
        .collect()
}

#[tokio::test]
async fn cpu_class_a_session_starts_at_normal_class_and_runs_at_background_once_started() {
    let dir = scratch("s");
    let (_hub, mut c) = daemon(logged(&dir, &[])).await;
    let id = c.new_session(&dir, "bg").await.unwrap();
    let [(harness, at_start)] = class_log(&dir)[..] else { panic!("{:?}", class_log(&dir)) };
    let running = class_priority(harness);
    let tool = c.probe_tool(&id, &dir).await;
    let tool_pri = class_priority(tool);
    kill(tool);
    assert!(at_start > BACKGROUND_PRI, "the harness answered session/new at background class");
    assert_eq!(running, BACKGROUND_PRI, "the started session's harness runs at the GUI's class");
    assert_eq!(tool_pri, BACKGROUND_PRI, "a tool its turn started runs at the GUI's class");
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn cpu_class_a_profile_can_keep_its_harness_at_normal_class() {
    let dir = scratch("n");
    let (_hub, mut c) = daemon(logged(&dir, &[("ACPMUX_SESSION_CPU_CLASS", "normal")])).await;
    let id = c.new_session(&dir, "normal").await.unwrap();
    let [(harness, _)] = class_log(&dir)[..] else { panic!("{:?}", class_log(&dir)) };
    let tool = c.probe_tool(&id, &dir).await;
    let (h, t) = (base_priority(harness), base_priority(tool));
    kill(tool);
    assert!(h > BACKGROUND_PRI, "the opted-out harness was lowered: pri {h}");
    assert!(t > BACKGROUND_PRI, "the opted-out harness's tool was lowered: pri {t}");
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn cpu_class_a_profile_reference_that_resolves_to_normal_keeps_normal_class() {
    let dir = scratch("r");
    // ACPMUX_TEST_CPU_CLASS_REF=normal: set for this process by HERMETIC.
    let class = ("ACPMUX_SESSION_CPU_CLASS", "${env:ACPMUX_TEST_CPU_CLASS_REF}");
    let (_hub, mut c) = daemon(logged(&dir, &[class])).await;
    c.new_session(&dir, "ref").await.unwrap();
    let [(harness, _)] = class_log(&dir)[..] else { panic!("{:?}", class_log(&dir)) };
    let h = base_priority(harness);
    assert!(h > BACKGROUND_PRI, "a reference that resolves to normal was lowered: pri {h}");
    let _ = std::fs::remove_dir_all(&dir);
}

/// A harness that cannot finish its start (`FAKE_START_GATE`, a busy disk's stand-in): the
/// `agent_start` deadline error names its process, class, run time and threads, and a start at
/// normal class is not run again.
#[tokio::test]
async fn cpu_class_a_start_that_misses_its_deadline_says_what_its_harness_was_doing() {
    let dir = scratch("t");
    let gate = dir.join("gate");
    std::fs::write(&gate, b"").unwrap();
    let gate_env = ("FAKE_START_GATE", gate.to_str().unwrap());
    let (hub, _person) = daemon(logged(&dir, &[gate_env])).await;
    // An agent's connection: the person's start has no deadline (#28963, `hub/lifecycle.rs`
    // `person_start`), an agent's or a lane's keeps it.
    let mut c = agent_client(&hub);
    let id = c.new_session(&dir, "late").await.unwrap();
    // Stop the agent; the next prompt starts a fresh one that never reads.
    c.request(method::MUX_KILL, json!({"sessionId": id})).await.unwrap();
    std::fs::remove_file(&gate).unwrap();
    hub.config.write().await.agent_start_timeout_ms = Some(3_000);
    let prompt = json!({"sessionId": id, "prompt": [{"type": "text", "text": "hello"}]});
    let refused = c.request(method::SESSION_PROMPT, prompt).await.expect_err("it started");
    assert!(refused.contains("agent_start did not finish within"), "{refused}");
    assert!(refused.contains("its agent process (pid "), "{refused}");
    assert!(refused.contains("is alive at normal CPU class (priority "), "{refused}");
    assert!(refused.contains(" s of CPU, ") && refused.contains(" threads running"), "{refused}");
    let events = hub.events(&id, 0, 10_000).unwrap();
    assert!(
        !events.iter().any(|e| e.kind == "agent_start_retried_at_normal"),
        "a start at normal class was run again"
    );
    let _ = std::fs::remove_dir_all(&dir);
}

/// A start whose harness is put in background class by another process during its start
/// (`FAKE_BG_ONCE`: the first harness then fails its `initialize` and stays alive) runs once
/// more; the retry is logged with that harness's state, and the session starts.
#[tokio::test]
async fn cpu_class_a_start_that_fails_at_background_class_runs_once_more() {
    let dir = scratch("b");
    let once = dir.join("bg-once");
    let (hub, mut c) = daemon(logged(&dir, &[("FAKE_BG_ONCE", once.to_str().unwrap())])).await;
    let id = c.new_session(&dir, "retried").await.expect("the retried start failed");
    assert!(once.exists(), "the first harness never started");
    let events = hub.events(&id, 0, 10_000).unwrap();
    let retried =
        events.iter().find(|e| e.kind == "agent_start_retried_at_normal").unwrap_or_else(|| {
            panic!("no retry logged: {:?}", events.iter().map(|e| &e.kind).collect::<Vec<_>>())
        });
    let harness = &retried.msg["harness"];
    assert_eq!(harness["background"], json!(true), "{harness}");
    assert_eq!(retried.msg["timedOut"], json!(false), "{}", retried.msg);
    // The second harness answered session/new at normal class.
    let [(_, at_start)] = class_log(&dir)[..] else { panic!("{:?}", class_log(&dir)) };
    assert!(at_start > BACKGROUND_PRI, "the retried harness started at background class");
    let _ = std::fs::remove_dir_all(&dir);
}

/// The agent host this process starts runs in background class (`ACPMUX_QOS=background`, set by
/// HERMETIC). Its harness clears that class at its exec, so the harness and a tool it starts as it
/// starts run above it; once its start is over the daemon lowers the harness, and a tool its turn
/// starts inherits that.
#[tokio::test]
async fn cpu_class_a_hosted_harness_starts_at_normal_under_a_background_host_then_runs_below() {
    let dir = scratch("h");
    let fifo = dir.join("pids");
    let c = std::ffi::CString::new(fifo.as_os_str().as_encoded_bytes()).unwrap();
    // SAFETY: valid NUL-terminated path.
    assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0);
    let script = format!(
        "sleep 120 & echo \"$$ $!\" > {}; exec python3 {}",
        daemon_env::sh_quote(fifo.display()),
        daemon_env::sh_quote(FAKE)
    );
    let hosts = dir.join("hosts");
    // As the daemon sends it (`hub/hosts.rs`).
    let spec: SpawnSpec = serde_json::from_value(json!({
        "session_id": "s-cpu-h",
        "program": "/bin/sh",
        "args": ["-c", script],
        // The stand-in's environment: never the host's (its PATH has real agents).
        "env": daemon_env::vars(&dir, daemon_env::Agents::StandIn, &[]),
        "cwd": dir,
        "translator": null,
        "socket": agent_host::socket_path(&hosts, "s-cpu-h"),
        "hosts_dir": hosts,
        "buffer_cap": agent_host::DEFAULT_BUFFER_CAP,
    }))
    .unwrap();
    let launcher = HostLauncher { exe: daemon_env::bin().into(), prefix: Vec::new() };
    let record = link::spawn(&launcher, &spec).await.expect("spawn the host");
    let host_pri = class_priority(record.host_pid as i32);
    let line = tokio::time::timeout(
        Duration::from_secs(20),
        tokio::task::spawn_blocking(move || std::fs::read_to_string(fifo).unwrap()),
    )
    .await
    .expect("the harness did not write its pids")
    .unwrap();
    let mut pids = line.split_whitespace().map(|p| p.parse::<i32>().unwrap());
    let (harness, starter_tool) = (pids.next().unwrap(), pids.next().unwrap());
    assert_eq!(record.harness_pid, Some(harness as u32));
    let (at_start, starter_tool_pri) = (base_priority(harness), base_priority(starter_tool));
    kill(starter_tool);

    let (inbound, _rx) = tokio::sync::mpsc::channel(64);
    let tap: acpmux::agent::Tap = Arc::new(|_, _, _| true);
    let Attached::Ready(agent, ..) =
        ChildAgent::attach_hosted("fake", record.clone(), 0, Vec::new(), inbound, tap)
            .await
            .unwrap()
    else {
        panic!("the host refused its controller")
    };
    agent.request(method::INITIALIZE, json!({"protocolVersion": 1})).await.unwrap();
    let new = agent.request(method::SESSION_NEW, json!({"cwd": dir, "mcpServers": []})).await;
    let sid = new.unwrap()["sessionId"].as_str().unwrap().to_owned();
    // The start is over (as `ensure_child` ends it).
    agent.set_run_class(CpuClass::Background);
    assert!(agent.enter_run_class(false).await, "the running harness was not lowered");
    let running = class_priority(harness);
    let out = dir.join("tool.json");
    let text = format!("class-probe: {}", out.display());
    let prompt = json!({"sessionId": sid, "prompt": [{"type": "text", "text": text}]});
    agent.request(method::SESSION_PROMPT, prompt).await.unwrap();
    let tool = read_json(&out)["sleeper"].as_i64().unwrap() as i32;
    let tool_pri = class_priority(tool);
    kill(tool);
    // SAFETY: signals the process group the harness leads.
    unsafe { libc::killpg(harness, libc::SIGKILL) };
    drop(agent);
    kill(record.host_pid as i32);
    assert_eq!(host_pri, BACKGROUND_PRI, "the host did not run at background class");
    assert!(at_start > BACKGROUND_PRI, "the hosted harness started at background class");
    assert!(starter_tool_pri > BACKGROUND_PRI, "a tool its start ran is at background class");
    assert_eq!(running, BACKGROUND_PRI, "the started harness runs at the GUI's class");
    assert_eq!(tool_pri, BACKGROUND_PRI, "a tool its turn started runs at the GUI's class");
    let _ = std::fs::remove_dir_all(&dir);
}

/// A real daemon (`acpmux daemon run`, agent hosts on, a store on disk) whose one harness is the
/// stand-in agent with `env`.
struct RealDaemon {
    root: PathBuf,
    child: Option<std::process::Child>,
    /// The class the daemon's env names; None leaves it to what the harness defaults to.
    class: Option<&'static str>,
    /// The product's own `ACPMUX_QOS` (unset: agent hosts at the utility disk tier) instead of
    /// this process's `background`.
    product_qos: bool,
}

impl RealDaemon {
    fn start(tag: &str, env: &BTreeMap<String, String>) -> Self {
        let harness = json!({"argv": ["python3", FAKE], "env": env});
        Self::start_with(tag, &harness, Some("background"))
    }

    fn start_with(tag: &str, harness: &Value, class: Option<&'static str>) -> Self {
        Self::start_full(tag, harness, class, false)
    }

    fn start_full(
        tag: &str,
        harness: &Value,
        class: Option<&'static str>,
        product_qos: bool,
    ) -> Self {
        runs_above_background();
        let root = scratch(tag);
        for sub in ["home", "amx", "work"] {
            std::fs::create_dir_all(root.join(sub)).unwrap();
        }
        let config = json!({
            "harnesses": {"fake": harness},
            "defaultHarness": "fake",
            "permissionPolicy": "approve-all",
        });
        std::fs::write(root.join("amx").join("config.json"), config.to_string()).unwrap();
        let mut daemon = Self { root, child: None, class, product_qos };
        let mut child = daemon
            .cmd()
            .args(["daemon", "run", "--ready-fd", "1", "--log", "warn"])
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::inherit())
            .spawn()
            .expect("start daemon");
        let mut out = std::io::BufReader::new(child.stdout.take().unwrap());
        let mut seen = String::new();
        loop {
            let mut line = String::new();
            let n = std::io::BufRead::read_line(&mut out, &mut line).unwrap();
            assert!(n > 0, "daemon exited before it was ready: {seen}");
            if line.contains("\"ready\":true") {
                break;
            }
            seen.push_str(&line);
        }
        daemon.child = Some(child);
        daemon
    }

    fn cmd(&self) -> std::process::Command {
        let mut cmd = daemon_env::command(&self.root, daemon_env::Agents::StandIn, &[]);
        cmd.current_dir(self.root.join("work"))
            .env("ACPMUX_HOME", self.root.join("amx"))
            .env("ACPMUX_SOCKET", self.root.join("s.sock"))
            .env("ACPMUX_LOGIN_ENV", "0")
            .env("ACPMUX_REGISTRY_FETCH", "0")
            .env("ACPMUX_HEALTH_FETCH", "0")
            .env("ACPMUX_CATALOG_FETCH", "0")
            .env("ACPMUX_PROBE_HARNESSES", "fake")
            // With no class named a session is `dynamic`, and on a loaded runner the controller
            // would demote it mid-check: these checks read the class with the host calm, and the
            // controller has its own checks below (`cpu_pressure_tick` with set samples).
            .env("ACPMUX_CPU_PRESSURE", "off")
            .env_remove("ACPMUX_SESSION_ID")
            .stdin(std::process::Stdio::null());
        match self.class {
            Some(class) => cmd.env(acpmux::cpu_class::ENV, class),
            None => cmd.env_remove(acpmux::cpu_class::ENV),
        };
        if self.product_qos {
            cmd.env_remove(acpmux::qos::ENV);
        }
        cmd
    }
}

impl Drop for RealDaemon {
    fn drop(&mut self) {
        if let Some(mut child) = self.child.take() {
            let _ = self.cmd().args(["daemon", "shutdown", "--end-agents"]).output();
            let _ = child.kill();
            let _ = child.wait();
        }
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

/// Through the real daemon, whose harnesses run under agent hosts as in the app: a chat's harness
/// answers `session/new` above background class, runs at it once its start is over, and a tool
/// its turn starts inherits that.
#[test]
fn cpu_class_a_daemon_runs_a_hosted_harness_at_background_once_its_start_is_over() {
    let dir = scratch("dh");
    let daemon = RealDaemon::start("dd", &logged(&dir, &[]));
    let out = dir.join("tool.json");
    let probe = format!("class-probe: {}", out.display());
    let ran = daemon.cmd().args(["run", "--timeout", "60", &probe]).output().expect("run acpmux");
    assert!(ran.status.success(), "acpmux run failed: {}", String::from_utf8_lossy(&ran.stderr));
    let tool = read_json(&out)["sleeper"].as_i64().unwrap() as i32;
    let tool_pri = class_priority(tool);
    // The chat's harness is the tool's parent; a pooled harness may have logged too.
    let harness = parent(tool);
    let log = class_log(&dir);
    let at_start = log.iter().find(|(pid, _)| *pid == harness).map(|(_, pri)| *pri);
    let at_start = at_start.unwrap_or_else(|| panic!("harness {harness} is not in {log:?}"));
    let running = class_priority(harness);
    kill(tool);
    drop(daemon);
    assert!(
        at_start > BACKGROUND_PRI,
        "the hosted harness answered session/new at background class"
    );
    assert_eq!(running, BACKGROUND_PRI, "the started hosted harness runs at the GUI's class");
    assert_eq!(tool_pri, BACKGROUND_PRI, "a tool its turn started runs at the GUI's class");
    let _ = std::fs::remove_dir_all(&dir);
}

/// The priority a Claude Code harness whose program is named `name` runs a turn at, through the
/// real daemon with no class named anywhere: what the product does by default.
fn default_class_of_claude_harness_named(tag: &str, name: &str) -> u32 {
    use std::os::unix::fs::PermissionsExt as _;
    let dir = scratch(tag);
    let program = dir.join(name);
    std::fs::copy(FAKE_CLAUDE, &program).unwrap();
    std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o755)).unwrap();
    let harness = json!({"argv": [program], "kind": "claude-stdio"});
    let daemon = RealDaemon::start_with(&format!("{tag}d"), &harness, None);
    let out = dir.join("harness.pid");
    let calls = json!([["Bash", {"command": format!("echo $PPID > {}", out.display())}]]);
    let prompt = format!("auto-tools: {calls}");
    let ran = daemon.cmd().args(["run", "--timeout", "60", &prompt]).output().expect("run acpmux");
    assert!(ran.status.success(), "acpmux run failed: {}", String::from_utf8_lossy(&ran.stderr));
    let pid = std::fs::read_to_string(&out).unwrap();
    let priority = class_priority(pid.trim().parse().unwrap());
    drop(daemon);
    let _ = std::fs::remove_dir_all(&dir);
    priority
}

/// `sr2 claude` relays Claude Code's stream (`cpu_class.rs`, item 2): at background class on a busy
/// Mac the stream fell minutes behind, and tool calls were refused when their hook timed out.
#[test]
fn cpu_class_a_claude_launcher_stays_above_background_by_default() {
    let priority = default_class_of_claude_harness_named("sr2", "sr2");
    assert!(priority > BACKGROUND_PRI, "the launcher runs at background class (pri {priority})");
}

/// Claude Code itself and the tools its turns start run at a terminal's priority by default: at
/// background class they waited on the disk whenever the Mac was busy (`cpu_class.rs`).
#[test]
fn cpu_class_claude_itself_runs_above_background_by_default() {
    let priority = default_class_of_claude_harness_named("cl", "claude");
    assert!(priority > BACKGROUND_PRI, "Claude Code runs at background class (pri {priority})");
}

/// Through the real daemon with nothing named anywhere and the product's own QoS (agent hosts at
/// the utility disk tier): a hosted harness and the tool its turn starts run as a terminal's shell
/// does, at its starter's CPU priority and the default disk tier, once its start is over too.
#[test]
fn cpu_class_a_hosted_harness_and_its_tools_run_as_in_a_terminal_by_default() {
    let own = nice(std::process::id() as i32);
    let dir = scratch("dt");
    let harness = json!({"argv": ["python3", FAKE], "env": logged(&dir, &[])});
    let daemon = RealDaemon::start_full("dt", &harness, None, true);
    let out = dir.join("tool.json");
    let probe = format!("class-probe: {}", out.display());
    let ran = daemon.cmd().args(["run", "--timeout", "60", &probe]).output().expect("run acpmux");
    assert!(ran.status.success(), "acpmux run failed: {}", String::from_utf8_lossy(&ran.stderr));
    let report = read_json(&out);
    let tool = report["sleeper"].as_i64().unwrap() as i32;
    let harness = parent(tool);
    // Give a wrong renice the time the daemon takes to make it: it lowers right after the start.
    std::thread::sleep(Duration::from_secs(2));
    let (tool_pri, running) = (class_priority(tool), class_priority(harness));
    let (tool_nice, harness_nice) = (nice(tool), nice(harness));
    kill(tool);
    drop(daemon);
    let disk = report["diskio"].as_i64().expect("the harness's disk I/O policy");
    assert_ne!(disk, IOPOL_UTILITY, "the harness kept its agent host's utility disk tier");
    assert!(running > BACKGROUND_PRI, "the started harness runs at background class");
    assert!(tool_pri > BACKGROUND_PRI, "a tool its turn started runs at background class");
    assert_eq!(harness_nice, own.max(0), "the harness was reniced");
    assert_eq!(tool_nice, own.max(0), "its tool was reniced");
    let _ = std::fs::remove_dir_all(&dir);
}

use acpmux::cpu_class::pressure::{DEMOTE_AFTER, PROMOTE_AFTER, Sample};

/// A contended Mac: every core busy, the interactive thread 6 ms late.
const HOT: Sample = Sample { busy: 1.0, late_ms: 6.0 };
/// Lucas's Mac once his CPU fell to 80%.
const EIGHTY: Sample = Sample { busy: 0.8, late_ms: 1.0 };

/// A dynamic session (the default class) yields with its existing tools during measured contention and gets
/// its normal class back after clear samples, including the 80% case Lucas reported.
#[tokio::test]
async fn cpu_class_a_demoted_session_is_promoted_when_pressure_clears_with_its_existing_tools() {
    let dir = scratch("dy");
    let (hub, mut c) = daemon(logged(&dir, &[("ACPMUX_SESSION_CPU_CLASS", "dynamic")])).await;
    let id = c.new_session(&dir, "dyn").await.unwrap();
    let [(harness, _)] = class_log(&dir)[..] else { panic!("{:?}", class_log(&dir)) };
    let tool = c.probe_tool(&id, &dir).await;
    let calm = (class_priority(harness), class_priority(tool));
    for _ in 0..DEMOTE_AFTER {
        hub.cpu_pressure_tick(Some(HOT)).await;
    }
    let contended = (class_priority(harness), class_priority(tool));
    let demoted = c.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    for _ in 0..PROMOTE_AFTER {
        hub.cpu_pressure_tick(Some(EIGHTY)).await;
    }
    let cleared = (class_priority(harness), class_priority(tool));
    let promoted = c.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    kill(tool);
    assert!(calm.0 > BACKGROUND_PRI && calm.1 > BACKGROUND_PRI, "a calm host demoted: {calm:?}");
    assert_eq!(contended, (BACKGROUND_PRI, BACKGROUND_PRI), "harness and its running tool");
    assert_eq!(demoted["cpuClass"]["class"], "dynamic", "{}", demoted["cpuClass"]);
    assert_eq!(demoted["cpuClass"]["now"], "background", "{}", demoted["cpuClass"]);
    assert_eq!(demoted["cpuClass"]["host"]["yielding"], true, "{}", demoted["cpuClass"]);
    assert!(cleared.0 > BACKGROUND_PRI, "the harness stayed demoted: {cleared:?}");
    assert!(cleared.1 > BACKGROUND_PRI, "its tool stayed demoted: {cleared:?}");
    assert_eq!(promoted["cpuClass"]["now"], "normal", "{}", promoted["cpuClass"]);
    assert_eq!(promoted["cpuClass"]["demotions"], 1, "{}", promoted["cpuClass"]);
    let _ = std::fs::remove_dir_all(&dir);
}

/// A person-attended turn remains normal while it waits for its first message. Once that first
/// token arrives, the same pressure pass can demote it, and the turn's completion does not reset
/// the measured dynamic policy.
#[tokio::test]
async fn cpu_class_a_waited_on_turn_is_never_demoted_before_its_first_token() {
    let dir = scratch("dw");
    let (hub, mut c) = daemon(logged(&dir, &[("ACPMUX_SESSION_CPU_CLASS", "dynamic")])).await;
    let id = c.new_session(&dir, "waited").await.unwrap();
    c.request(method::MUX_ATTACH, json!({"sessionId": id})).await.unwrap();
    let [(harness, _)] = class_log(&dir)[..] else { panic!("{:?}", class_log(&dir)) };
    let out = dir.join("wait.json");
    let gate = dir.join("wait.json.gate");
    let path = std::ffi::CString::new(gate.as_os_str().as_encoded_bytes()).unwrap();
    // SAFETY: valid NUL-terminated path.
    assert_eq!(unsafe { libc::mkfifo(path.as_ptr(), 0o600) }, 0);
    let text = format!("class-wait: {}", out.display());
    let prompt = json!({"sessionId": id, "prompt": [{"type": "text", "text": text}]});
    c.tx.send(Message::request(9_999, method::SESSION_PROMPT, prompt).to_line()).await.unwrap();
    let deadline = std::time::Instant::now() + Duration::from_secs(30);
    while !out.exists() {
        assert!(std::time::Instant::now() < deadline, "the turn never started its tool");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let tool = read_json(&out)["sleeper"].as_i64().unwrap() as i32;
    for _ in 0..DEMOTE_AFTER * 2 {
        hub.cpu_pressure_tick(Some(HOT)).await;
    }
    let waiting = (class_priority(harness), class_priority(tool));
    let info = c.request(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
    let open =
        |gate: PathBuf| tokio::task::spawn_blocking(move || std::fs::write(gate, b"go\n").unwrap());
    tokio::time::timeout(Duration::from_secs(20), open(gate.clone())).await.unwrap().unwrap();
    let mut answered = waiting;
    for _ in 0..100 {
        hub.cpu_pressure_tick(Some(HOT)).await;
        answered = (class_priority(harness), class_priority(tool));
        if answered == (BACKGROUND_PRI, BACKGROUND_PRI) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    tokio::time::timeout(Duration::from_secs(20), open(gate)).await.unwrap().unwrap();
    kill(tool);
    assert!(waiting.0 > BACKGROUND_PRI, "the waited-on harness was demoted: {waiting:?}");
    assert!(waiting.1 > BACKGROUND_PRI, "the waited-on turn's tool was demoted: {waiting:?}");
    assert_eq!(info["cpuClass"]["waitedOn"], true, "{}", info["cpuClass"]);
    assert_eq!(info["cpuClass"]["host"]["yielding"], true, "{}", info["cpuClass"]);
    assert_eq!(answered, (BACKGROUND_PRI, BACKGROUND_PRI), "not demoted after its first token");
    let _ = std::fs::remove_dir_all(&dir);
}

/// The sampler's bursts of 10 ms sleeps woke each idle daemon about 12 times a second
/// (cmux20-bench, 2026-11-27: acpmux-daemon 12.15/s against a 1.0/s budget, with no session at
/// all). `dynamic` is the default now, so most chats are in it and most sit idle: only a
/// `dynamic` session with a turn running, or one still demoted, makes the daemon sample.
#[tokio::test]
async fn cpu_class_the_pressure_sampler_sleeps_while_no_dynamic_session_works() {
    let dir = scratch("ps");
    let (hub, mut c) = daemon(logged(&dir, &[("ACPMUX_SESSION_CPU_CLASS", "normal")])).await;
    assert!(!hub.cpu_pressure_wants_samples(), "a daemon with no session samples");
    let _plain = c.new_session(&dir, "plain").await.unwrap();
    assert!(!hub.cpu_pressure_has_dynamic(), "a normal-class session reads as dynamic");
    assert!(!hub.cpu_pressure_wants_samples(), "a normal-class session made the daemon sample");

    let dyn_dir = scratch("pd");
    let (dyn_hub, mut d) =
        daemon(logged(&dyn_dir, &[("ACPMUX_SESSION_CPU_CLASS", "dynamic")])).await;
    let id = d.new_session(&dyn_dir, "dyn").await.unwrap();
    assert!(dyn_hub.cpu_pressure_has_dynamic(), "the loop does not look for its turns");
    assert!(!dyn_hub.cpu_pressure_wants_samples(), "an idle dynamic chat made the daemon sample");

    // A turn runs: the samples are wanted until it ends.
    let out = dyn_dir.join("wait.json");
    let gate = dyn_dir.join("wait.json.gate");
    let path = std::ffi::CString::new(gate.as_os_str().as_encoded_bytes()).unwrap();
    // SAFETY: valid NUL-terminated path.
    assert_eq!(unsafe { libc::mkfifo(path.as_ptr(), 0o600) }, 0);
    let text = format!("class-wait: {}", out.display());
    let prompt = json!({"sessionId": id, "prompt": [{"type": "text", "text": text}]});
    d.tx.send(Message::request(9_999, method::SESSION_PROMPT, prompt).to_line()).await.unwrap();
    let deadline = std::time::Instant::now() + Duration::from_secs(30);
    while !out.exists() {
        assert!(std::time::Instant::now() < deadline, "the turn never started its tool");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let tool = read_json(&out)["sleeper"].as_i64().unwrap() as i32;
    let working = dyn_hub.cpu_pressure_wants_samples();
    let open =
        |gate: PathBuf| tokio::task::spawn_blocking(move || std::fs::write(gate, b"go\n").unwrap());
    tokio::time::timeout(Duration::from_secs(20), open(gate.clone())).await.unwrap().unwrap();
    tokio::time::timeout(Duration::from_secs(20), open(gate)).await.unwrap().unwrap();
    let deadline = std::time::Instant::now() + Duration::from_secs(30);
    while dyn_hub.cpu_pressure_wants_samples() {
        assert!(std::time::Instant::now() < deadline, "the ended turn kept the sampler on");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    // Demoted, it samples on after its turn until the host clears, then stops.
    for _ in 0..DEMOTE_AFTER {
        dyn_hub.cpu_pressure_tick(Some(HOT)).await;
    }
    let demoted = dyn_hub.cpu_pressure_wants_samples();
    for _ in 0..PROMOTE_AFTER {
        dyn_hub.cpu_pressure_tick(Some(EIGHTY)).await;
    }
    let promoted = dyn_hub.cpu_pressure_wants_samples();
    kill(tool);
    assert!(working, "a dynamic chat's running turn did not make the daemon sample");
    assert!(demoted, "a demoted chat stopped the samples that would promote it");
    assert!(!promoted, "a promoted idle chat kept the daemon sampling");
    let _ = std::fs::remove_dir_all(&dir);
    let _ = std::fs::remove_dir_all(&dyn_dir);
}
