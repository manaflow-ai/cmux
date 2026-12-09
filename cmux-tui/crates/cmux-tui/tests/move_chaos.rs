//! Automated chaos tests for Move to Cloud (`local -> cloud`) and Bring Back Local
//! (`cloud -> local`) run in CI: kill the network, the VM, or the app/pump mid-move in each phase.
//!
//! Every case must end in a clear state — **done**, or **back where it started with a plain error
//! that names the failing step and its own words, offering Retry** — and never leave a half-moved
//! or stuck/frozen session. After recovery and Retry, the chat must be open on exactly the target
//! machine with its history, queued prompt (run once), draft, and folder changes intact.
//!
//! Linux only: a Cloud host is a Linux machine (`cloud_fs::is_cloud_host`).
#![cfg(target_os = "linux")]

use crate::journey_support;

use std::collections::BTreeSet;
use std::fs;
use std::io::{BufRead as _, BufReader, Write as _};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use cmux_cloud_start_core::moves::{cli, failure, ledger};
use journey_support::*;
use serde_json::{Value, json};

const HISTORY: &str = "hello from the mac";
const CLOUD_HISTORY: &str = "hello from the cloud";
const QUEUED: &str = "queued across fault";
const QUEUED_ID: &str = "p-chaos-queued";
const BACK_QUEUED: &str = "queued coming home";
const BACK_QUEUED_ID: &str = "p-chaos-back-queued";
const DRAFT: &str = "unsent chaos draft";
const UNCOMMITTED: &str = "committed\nuncommitted change\n";
const MID_TURN_FILE: &str = "written while the turn ran\n";
const CLOUD_EDIT: &str = "committed\nedited on cloud vm\n";
const CLOUD_MID_TURN: &str = "written on cloud mid turn\n";

/// Longest a single CLI pump call may run in a chaos case.
const PUMP_BOUND: Duration = Duration::from_secs(60);
/// Time for the chat's queued prompt to settle after a successful move or rollback.
const SETTLE: Duration = Duration::from_secs(30);

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Direction {
    ToCloud,
    BringBack,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Fault {
    /// Drop the network link to the Cloud VM and refuse new connections.
    Network,
    /// SIGKILL the Cloud VM's cmux-tui daemon and acpmux daemon.
    Vm,
    /// SIGKILL the move driver process (the app's pump) mid-phase.
    App,
    /// SIGKILL the Mac's daemons and the move driver (full Mac/app crash).
    MacPowerOff,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Phase {
    /// Pre-freeze folder sync (`seed push` for to-cloud, `seed pull --or-copy` for bring-back).
    Seed,
    BeforeBegin,
    AfterBegin,
    FrozenSync,
    AfterReceive,
    MidCopy,
    BeforeFinish,
    AfterFinish,
    AfterCommit,
}

impl Phase {
    fn name(self) -> &'static str {
        match self {
            Self::Seed => "seed",
            Self::BeforeBegin => "before-begin",
            Self::AfterBegin => "after-begin",
            Self::FrozenSync => "frozen-sync",
            Self::AfterReceive => "after-receive",
            Self::MidCopy => "mid-copy",
            Self::BeforeFinish => "before-finish",
            Self::AfterFinish => "after-finish",
            Self::AfterCommit => "after-commit",
        }
    }

    /// True when the fault lands before `agent-transfer-finish` is ever sent.
    fn before_finish_sent(self) -> bool {
        matches!(
            self,
            Self::Seed
                | Self::BeforeBegin
                | Self::AfterBegin
                | Self::FrozenSync
                | Self::AfterReceive
                | Self::MidCopy
                | Self::BeforeFinish
        )
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Side {
    Src,
    Dst,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum When {
    Before,
    After,
}

#[derive(Clone, Copy, Debug)]
enum Trigger {
    Cmd { side: Side, cmd: &'static str, when: When },
    FirstOnSideAfterBegin(Side),
    FirstRequestOn(Side),
}

fn trigger_for(phase: Phase, direction: Direction) -> Trigger {
    use When::*;
    let vm_side = match direction {
        Direction::ToCloud => Side::Dst,
        Direction::BringBack => Side::Src,
    };
    match phase {
        Phase::Seed => Trigger::FirstRequestOn(vm_side),
        Phase::BeforeBegin => {
            Trigger::Cmd { side: Side::Src, cmd: "agent-transfer-begin", when: Before }
        }
        Phase::AfterBegin => {
            Trigger::Cmd { side: Side::Src, cmd: "agent-transfer-begin", when: After }
        }
        Phase::FrozenSync => Trigger::FirstOnSideAfterBegin(vm_side),
        Phase::AfterReceive => {
            Trigger::Cmd { side: Side::Dst, cmd: "agent-transfer-receive", when: After }
        }
        Phase::MidCopy => {
            Trigger::Cmd { side: Side::Dst, cmd: "agent-transfer-write", when: Before }
        }
        Phase::BeforeFinish => {
            Trigger::Cmd { side: Side::Dst, cmd: "agent-transfer-finish", when: Before }
        }
        Phase::AfterFinish => {
            Trigger::Cmd { side: Side::Dst, cmd: "agent-transfer-finish", when: After }
        }
        Phase::AfterCommit => {
            Trigger::Cmd { side: Side::Src, cmd: "agent-transfer-commit", when: After }
        }
    }
}

struct Shared {
    trigger: Trigger,
    fired: AtomicBool,
    begin_answered: AtomicBool,
    counts: Mutex<std::collections::HashMap<(u8, String), usize>>,
    fault: Box<dyn Fn() + Send + Sync>,
}

impl Shared {
    fn fire(&self) {
        if !self.fired.swap(true, Ordering::SeqCst) {
            (self.fault)();
        }
    }

    fn request(&self, side: Side, cmd: Option<&str>) -> Option<When> {
        if self.fired.load(Ordering::SeqCst) {
            return None;
        }
        match self.trigger {
            Trigger::FirstRequestOn(want) => (side == want).then_some(When::Before),
            Trigger::FirstOnSideAfterBegin(want) => {
                (side == want && self.begin_answered.load(Ordering::SeqCst)).then_some(When::Before)
            }
            Trigger::Cmd { side: s, cmd: c, when } => {
                let cmd = cmd?;
                let mut counts = self.counts.lock().unwrap();
                let n = counts.entry((side as u8, cmd.to_owned())).or_default();
                *n += 1;
                (s == side && c == cmd && *n == 1).then_some(when)
            }
        }
    }
}

#[derive(Clone, Default)]
struct Link {
    cut: Arc<AtomicBool>,
    open: Arc<Mutex<Vec<UnixStream>>>,
}

impl Link {
    fn set_cut(&self, cut: bool) {
        let mut open = self.open.lock().unwrap();
        self.cut.store(cut, Ordering::SeqCst);
        if cut {
            for stream in open.drain(..) {
                let _ = stream.shutdown(std::net::Shutdown::Both);
            }
        }
    }
}

struct Tap {
    path: PathBuf,
}

fn request_cmd(line: &[u8]) -> Option<String> {
    let text = std::str::from_utf8(line).ok()?;
    let value: Value = serde_json::from_str(text.trim()).ok()?;
    value.get("cmd").and_then(Value::as_str).map(str::to_owned)
}

impl Tap {
    fn start(
        path: PathBuf,
        upstream: PathBuf,
        side: Side,
        shared: Arc<Shared>,
        link: Link,
    ) -> Self {
        let _ = fs::remove_file(&path);
        let listener = UnixListener::bind(&path).unwrap();
        let Link { cut: cut2, open: open2 } = link;
        std::thread::spawn(move || {
            for client in listener.incoming() {
                let Ok(client) = client else { continue };
                if cut2.load(Ordering::SeqCst) {
                    let _ = client.shutdown(std::net::Shutdown::Both);
                    continue;
                }
                let Ok(server) = UnixStream::connect(&upstream) else {
                    let _ = client.shutdown(std::net::Shutdown::Both);
                    continue;
                };
                {
                    let mut open = open2.lock().unwrap();
                    if cut2.load(Ordering::SeqCst) {
                        let _ = client.shutdown(std::net::Shutdown::Both);
                        let _ = server.shutdown(std::net::Shutdown::Both);
                        continue;
                    }
                    open.push(client.try_clone().unwrap());
                    open.push(server.try_clone().unwrap());
                }
                let pending = Arc::new(AtomicBool::new(false));
                let saw_begin = Arc::new(AtomicBool::new(false));
                {
                    let (shared, cut, pending, saw_begin) =
                        (shared.clone(), cut2.clone(), pending.clone(), saw_begin.clone());
                    let mut reader = BufReader::new(client.try_clone().unwrap());
                    let mut server = server.try_clone().unwrap();
                    std::thread::spawn(move || {
                        let mut line = Vec::new();
                        loop {
                            line.clear();
                            match reader.read_until(b'\n', &mut line) {
                                Ok(0) | Err(_) => break,
                                Ok(_) => {}
                            }
                            let cmd = request_cmd(&line);
                            if cmd.as_deref() == Some("agent-transfer-begin") {
                                saw_begin.store(true, Ordering::SeqCst);
                            }
                            match shared.request(side, cmd.as_deref()) {
                                Some(When::Before) => shared.fire(),
                                Some(When::After) => pending.store(true, Ordering::SeqCst),
                                None => {}
                            }
                            if cut.load(Ordering::SeqCst) || server.write_all(&line).is_err() {
                                break;
                            }
                        }
                        let _ = server.shutdown(std::net::Shutdown::Write);
                    });
                }
                {
                    let (shared, cut) = (shared.clone(), cut2.clone());
                    let mut reader = BufReader::new(server);
                    let mut client = client;
                    std::thread::spawn(move || {
                        let mut line = Vec::new();
                        loop {
                            line.clear();
                            match reader.read_until(b'\n', &mut line) {
                                Ok(0) | Err(_) => break,
                                Ok(_) => {}
                            }
                            let answer = serde_json::from_slice::<Value>(&line)
                                .ok()
                                .filter(|v| v.get("event").is_none() && v.get("ok").is_some());
                            if answer.is_some() {
                                if saw_begin.swap(false, Ordering::SeqCst) {
                                    shared.begin_answered.store(true, Ordering::SeqCst);
                                }
                                if pending.swap(false, Ordering::SeqCst) {
                                    shared.fire();
                                }
                            }
                            if cut.load(Ordering::SeqCst) || client.write_all(&line).is_err() {
                                break;
                            }
                        }
                        let _ = client.shutdown(std::net::Shutdown::Both);
                    });
                }
            }
        });
        Self { path }
    }
}

fn machine_pids(home: &Path) -> Vec<libc::pid_t> {
    let needle = format!("HOME={}", home.display());
    let mut pids = Vec::new();
    let Ok(dir) = fs::read_dir("/proc") else { return pids };
    for entry in dir.flatten() {
        let Some(pid) = entry.file_name().to_str().and_then(|s| s.parse::<libc::pid_t>().ok())
        else {
            continue;
        };
        let Ok(environ) = fs::read(entry.path().join("environ")) else { continue };
        if environ.split(|b| *b == 0).any(|var| var == needle.as_bytes()) {
            pids.push(pid);
        }
    }
    pids
}

fn daemon_pids(machine: &Machine) -> Vec<libc::pid_t> {
    let identity = machine.rpc(json!({"id": 1, "cmd": "identify"}));
    let mut pids = Vec::new();
    if let Some(pid) = identity["data"]["pid"].as_i64() {
        pids.push(pid as libc::pid_t);
    }
    if let Some(pid) = fs::read_to_string(machine.dir.join("acpmux/daemon.pid"))
        .ok()
        .and_then(|s| s.trim().parse::<libc::pid_t>().ok())
    {
        pids.push(pid);
    }
    pids
}

fn signal(pids: &[libc::pid_t], sig: libc::c_int) {
    for &pid in pids {
        assert!(pid > 1, "refusing to signal pid {pid}");
        // SAFETY: pids belong to the test's own isolated Machine homes or spawned child process.
        unsafe {
            libc::kill(pid, sig);
        }
    }
}

/// Ensures every isolated machine process is terminated on drop so CI runners never keep busy
/// mount holders or orphaned daemons.
struct KillAllOnDrop {
    homes: Vec<PathBuf>,
}

impl Drop for KillAllOnDrop {
    fn drop(&mut self) {
        for home in &self.homes {
            let pids = machine_pids(home);
            if !pids.is_empty() {
                signal(&pids, libc::SIGKILL);
            }
        }
    }
}

fn revive(machine: &Machine) {
    let ensure = machine.server("ensure").output().unwrap();
    assert!(ensure.status.success(), "ensure: {}", String::from_utf8_lossy(&ensure.stderr));
    let started = machine.command().args(["acp", "daemon", "start"]).output().unwrap();
    assert!(started.status.success(), "acp: {}", String::from_utf8_lossy(&started.stderr));
}

fn dirty_repo(at: &Path, github: &Path) -> (PathBuf, String) {
    let repo = at.join("app");
    fs::create_dir_all(repo.join("src")).unwrap();
    git(&repo, &["init", "-q", "-b", "main"]);
    fs::write(repo.join("src/lib.txt"), "committed\n").unwrap();
    git(&repo, &["add", "-A"]);
    git(&repo, &["commit", "-q", "-m", "first"]);
    let bare = github.join("acme/app.git");
    fs::create_dir_all(&bare).unwrap();
    git(&bare, &["init", "-q", "--bare"]);
    git(&bare, &["config", "uploadpack.allowFilter", "true"]);
    git(&repo, &["remote", "add", "origin", "https://github.com/acme/app.git"]);
    let local = format!("url.file://{}/.insteadOf", github.display());
    git(&repo, &["config", &local, "https://github.com/"]);
    git(&repo, &["-c", "protocol.file.allow=always", "push", "-q", "-u", "origin", "main"]);
    fs::write(repo.join("src/unpushed.txt"), "only on the mac\n").unwrap();
    git(&repo, &["add", "-A"]);
    git(&repo, &["commit", "-q", "-m", "not pushed"]);
    let unpushed = git(&repo, &["rev-parse", "HEAD"]).trim().to_owned();
    fs::write(repo.join("src/lib.txt"), UNCOMMITTED).unwrap();
    fs::write(repo.join("notes.txt"), "untracked\n").unwrap();
    (repo, unpushed)
}

fn chat_with_active_turn_queue_and_draft(
    acpmux: &mut Acpmux,
    cwd: &Path,
    history_text: &str,
    queued_text: &str,
    queued_id: &str,
) -> String {
    let created = acpmux.call("session/new", json!({"cwd": cwd, "mcpServers": []}));
    let session = created["sessionId"].as_str().unwrap().to_owned();
    acpmux.call("session/prompt", prompt(&session, history_text, "p-chaos-history"));
    acpmux.send("session/prompt", prompt(&session, "until-cancel", "p-chaos-running"));
    wait_until(20, "the running turn", || {
        acpmux.summary(&session).filter(|s| s["turn"].is_object()).map(|_| ())
    });
    acpmux.send("session/prompt", prompt(&session, queued_text, queued_id));
    wait_until(20, "the queued prompt", || {
        acpmux.summary(&session).filter(|s| s["queued"].as_u64() == Some(1)).map(|_| ())
    });
    acpmux.call("_acpmux/draft_set", json!({"sessionId": session, "text": DRAFT}));
    session
}

fn store_id(machine: &Machine) -> String {
    let identity = machine.rpc(json!({"id": 1, "cmd": "identify"}));
    identity["data"]["session_id"].as_str().unwrap().to_owned()
}

fn moved_chat_tab(machine: &Machine, session: &str) -> u64 {
    assert_eq!(machine.rpc(json!({"id": 2, "cmd": "new-workspace"}))["ok"], true);
    let tab = machine.rpc(json!({"id": 3, "cmd": "new-conversation-tab",
        "agent_session": {"host": format!("registry:{}", store_id(machine)), "session": session}}));
    assert_eq!(tab["ok"], true, "{tab}");
    tab["data"]["surface"].as_u64().unwrap()
}

struct RunOut {
    stdout: String,
    stderr: String,
    status: i32,
    killed: bool,
    answer: Option<Value>,
}

fn wait_child(mut child: Child) -> RunOut {
    let started = Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(_)) => break,
            Ok(None) if started.elapsed() > PUMP_BOUND => {
                let _ = child.kill();
                let _ = child.wait();
                panic!("chaos command hung past {PUMP_BOUND:?}");
            }
            Ok(None) => std::thread::sleep(Duration::from_millis(40)),
            Err(e) => panic!("wait child: {e}"),
        }
    }
    let output = child.wait_with_output().unwrap();
    let stdout = String::from_utf8_lossy(&output.stdout).into_owned();
    let stderr = String::from_utf8_lossy(&output.stderr).into_owned();
    let answer = stdout.lines().rev().find_map(|line| serde_json::from_str::<Value>(line).ok());
    let (status, killed) = match output.status.code() {
        Some(code) => (code, false),
        None => (137, true),
    };
    RunOut { stdout, stderr, status, killed, answer }
}

fn open_on(acpmux: &mut Acpmux, session: &str) -> bool {
    acpmux.summary(session).is_some_and(|s| s["status"] != json!("closed"))
}

fn last_move_record(events: &[Value]) -> Option<String> {
    events
        .iter()
        .filter_map(|e| e["kind"].as_str())
        .filter(|k| matches!(*k, "transfer_out" | "transfer_aborted" | "transferred"))
        .last()
        .map(str::to_owned)
}

fn turn_results(events: &[Value], prompt_id: &str) -> usize {
    events
        .iter()
        .filter(|e| e["kind"] == "turn_result" && e["msg"]["promptId"] == prompt_id)
        .count()
}

fn has_commit(dir: &Path, sha: &str) -> bool {
    Command::new("git")
        .args(["cat-file", "-e", &format!("{sha}^{{commit}}")])
        .current_dir(dir)
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .status()
        .is_ok_and(|s| s.success())
}

/// Verifies the failure output through Rust's `moves::cli::parse` + `moves::failure::classify`:
/// every failed step must name the failing step, preserve its underlying error words, and offer
/// Retry.
fn assert_clear_failure(label: &str, direction: Direction, stage: failure::Stage, out: &RunOut) {
    let (parsed, _) = cli::parse(&cli::Output {
        stdout: out.stdout.clone(),
        stderr: out.stderr.clone(),
        status: out.status,
    });
    if !out.killed && stage == failure::Stage::Agent {
        assert!(
            parsed.failed_step.as_deref().is_some_and(|s| !s.is_empty()),
            "{label}: agent move failure missing failed_step: stdout={} stderr={}",
            out.stdout,
            out.stderr
        );
        assert!(
            parsed.error.as_deref().is_some_and(|s| !s.is_empty()),
            "{label}: agent move failure missing own error words: stdout={}",
            out.stdout
        );
    }
    let verdict = failure::classify(&failure::Request {
        direction: match direction {
            Direction::ToCloud => failure::Direction::Move,
            Direction::BringBack => failure::Direction::BringBack,
        },
        stage,
        machine: "chaos-vm".to_owned(),
        answer: if out.killed && out.answer.is_none() { None } else { Some(parsed) },
        raw_error: out.killed.then(|| "move process terminated by SIGKILL".to_owned()),
        retry_target: Some(ledger::Retry::Move { machine_id: "vm-chaos".to_owned() }),
        asked_first: false,
    });
    assert!(
        verdict.message.contains(&verdict.step_label),
        "{label}: message {:?} does not name failing step {:?}",
        verdict.message,
        verdict.step_label
    );
    let detail = verdict
        .detail
        .as_deref()
        .unwrap_or_else(|| panic!("{label}: verdict missing underlying error words: {verdict:?}"));
    assert!(
        verdict.message.contains(detail),
        "{label}: message {:?} does not include underlying error words {:?}",
        verdict.message,
        detail
    );
    assert!(verdict.retry.is_some(), "{label}: recoverable fault must offer Retry: {verdict:?}");
}

fn make_root(tag: &str) -> (PathBuf, Cleanup) {
    static NEXT: AtomicUsize = AtomicUsize::new(0);
    let n = NEXT.fetch_add(1, Ordering::SeqCst);
    let stamp = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos() % 1_000_000_000;
    let root = PathBuf::from("/tmp").join(format!("mch-{tag}-{}-{n}-{stamp}", std::process::id()));
    fs::create_dir_all(&root).unwrap();
    let root = fs::canonicalize(&root).unwrap();
    (root.clone(), Cleanup(root))
}

fn run_to_cloud_case(phase: Phase, fault_kind: Fault) {
    let label = format!("to-cloud/{}/{fault_kind:?}", phase.name());
    eprintln!("case {label}");
    let (root, _cleanup) = make_root("tc");
    let github = root.join("github");
    let mac = Machine::start(&root, "mac", Vec::new());
    let vm = Machine::start(
        &root,
        "vm",
        vec![
            ("CMUX_TEST_CLOUD_ETC", cloud_etc(&root).to_string_lossy().into_owned()),
            ("CMUX_TEST_GIT_SEED_GITHUB", github.to_string_lossy().into_owned()),
            ("CMUX_VM_ID", "vm-move-chaos".to_owned()),
            ("CMUX_CODEROUTER_URL", "http://127.0.0.1:9".to_owned()),
        ],
    );
    let _kill_guard = KillAllOnDrop { homes: vec![mac.home(), vm.home()] };

    let (repo, unpushed) = dirty_repo(&mac.home(), &github);
    let synced = vm.home().join("work/app");

    // Set up taps before seed-push when faulting Seed, otherwise run seed-push cleanly first.
    let dst_link = Link::default();
    let child_pid = Arc::new(AtomicI32::new(0));
    let killed_mask = Arc::new(AtomicUsize::new(0)); // 1: mac, 2: vm
    let src_daemons = daemon_pids(&mac);
    let dst_daemons = daemon_pids(&vm);
    let mac_home = mac.home();
    let fault_fn: Box<dyn Fn() + Send + Sync> = {
        let dst_link = dst_link.clone();
        let child_pid = child_pid.clone();
        let killed_mask = killed_mask.clone();
        Box::new(move || match fault_kind {
            Fault::Network => dst_link.set_cut(true),
            Fault::Vm => {
                signal(&dst_daemons, libc::SIGKILL);
                killed_mask.fetch_or(2, Ordering::SeqCst);
            }
            Fault::App => {
                let pid = child_pid.load(Ordering::SeqCst);
                if pid > 1 {
                    signal(&[pid], libc::SIGKILL);
                }
            }
            Fault::MacPowerOff => {
                let pids = machine_pids(&mac_home);
                signal(&pids, libc::SIGKILL);
                signal(&src_daemons, libc::SIGKILL);
                let pid = child_pid.load(Ordering::SeqCst);
                if pid > 1 {
                    signal(&[pid], libc::SIGKILL);
                }
                killed_mask.fetch_or(1, Ordering::SeqCst);
            }
        })
    };
    let shared = Arc::new(Shared {
        trigger: trigger_for(phase, Direction::ToCloud),
        fired: AtomicBool::new(false),
        begin_answered: AtomicBool::new(false),
        counts: Mutex::default(),
        fault: fault_fn,
    });
    let src_tap = Tap::start(
        root.join("t-src.sock"),
        mac.socket.clone(),
        Side::Src,
        shared.clone(),
        Link::default(),
    );
    let dst_tap = Tap::start(
        root.join("t-dst.sock"),
        vm.socket.clone(),
        Side::Dst,
        shared.clone(),
        dst_link.clone(),
    );

    let seed_push = |socket: &Path| {
        let mut cmd = Command::new(bin());
        cmd.env("CMUX_TUI_STATE_DIR", mac.dir.join("state"))
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .args(["link", "seed", "push", "--socket"])
            .arg(socket)
            .arg(&repo)
            .arg(&synced)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        cmd
    };

    if phase == Phase::Seed {
        let child = seed_push(&dst_tap.path).spawn().unwrap();
        child_pid.store(child.id() as i32, Ordering::SeqCst);
        let first = wait_child(child);
        assert!(shared.fired.load(Ordering::SeqCst), "{label}: fault never fired");
        assert!(
            first.answer.as_ref().and_then(|v| v["ok"].as_bool()) != Some(true),
            "{label}: seed push unexpectedly succeeded under fault"
        );
        assert_clear_failure(&label, Direction::ToCloud, failure::Stage::Copy, &first);
        // Recover and retry seed push.
        dst_link.set_cut(false);
        if killed_mask.load(Ordering::SeqCst) & 2 != 0 {
            revive(&vm);
        }
        let retry = wait_child(seed_push(&dst_tap.path).spawn().unwrap());
        assert_eq!(
            retry.answer.as_ref().and_then(|v| v["ok"].as_bool()),
            Some(true),
            "{label}: retry seed push failed: {} {}",
            retry.stdout,
            retry.stderr
        );
        let read = |rel: &str| {
            fs::read_to_string(synced.join(rel)).unwrap_or_else(|e| {
                let listing: Vec<_> = fs::read_dir(&synced)
                    .map(|d| d.flatten().map(|e| e.file_name()).collect())
                    .unwrap_or_default();
                panic!(
                    "{label}: {rel} not on the VM after a retried seed push ({e}); synced has \
                     {listing:?}; retry said {} {}",
                    retry.stdout, retry.stderr
                )
            })
        };
        assert_eq!(read("src/lib.txt"), UNCOMMITTED);
        assert_eq!(read("notes.txt"), "untracked\n");
        return;
    }

    // Seed cleanly, then create chat and fault `cmux link agent move`.
    let seeded = wait_child(seed_push(&vm.socket).spawn().unwrap());
    assert_eq!(
        seeded.answer.as_ref().and_then(|v| v["ok"].as_bool()),
        Some(true),
        "{label}: initial seed push failed: {} {}",
        seeded.stdout,
        seeded.stderr
    );

    let mut mac_acpmux = mac.acpmux();
    let session =
        chat_with_active_turn_queue_and_draft(&mut mac_acpmux, &repo, HISTORY, QUEUED, QUEUED_ID);
    let surface = bound_agent_tab(&mac, &session);
    fs::write(repo.join("src/turn.txt"), MID_TURN_FILE).unwrap();
    let before: BTreeSet<(u64, String)> = mac_acpmux
        .events(&session)
        .iter()
        .filter_map(|e| Some((e["seq"].as_u64()?, e["kind"].as_str()?.to_owned())))
        .collect();
    drop(mac_acpmux);

    let state = root.join("pump");
    let make_pump = || {
        let mut cmd = Command::new(bin());
        cmd.env("CMUX_TUI_STATE_DIR", mac.dir.join("state"))
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .args(["link", "agent", "move", "--from-socket"])
            .arg(&src_tap.path)
            .args(["--surface", &surface.to_string(), "--to-socket"])
            .arg(&dst_tap.path)
            .arg("--cwd")
            .arg(&synced)
            .arg("--interrupt")
            .args(["--vm-kind", "owner"])
            .args(["--sync", "seed", "--sync-socket"])
            .arg(&dst_tap.path)
            .arg("--sync-local")
            .arg(&repo)
            .arg("--sync-remote")
            .arg(&synced)
            .arg("--state-dir")
            .arg(&state)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        cmd
    };

    let child = make_pump().spawn().unwrap();
    child_pid.store(child.id() as i32, Ordering::SeqCst);
    let first = wait_child(child);
    assert!(shared.fired.load(Ordering::SeqCst), "{label}: fault never fired");

    let first_ok = first.answer.as_ref().and_then(|v| v["ok"].as_bool()) == Some(true);
    if !first_ok {
        assert_clear_failure(&label, Direction::ToCloud, failure::Stage::Agent, &first);
        // For pre-finish network/VM faults where the pump was not killed, the chat must ALREADY
        // be back where it started and unfrozen on the Mac before Retry even runs.
        if phase.before_finish_sent() && matches!(fault_kind, Fault::Network | Fault::Vm) {
            let mut mac_check = mac.acpmux();
            assert!(
                open_on(&mut mac_check, &session),
                "{label}: chat missing on Mac after rollback"
            );
            let ev = mac_check.events(&session);
            assert_ne!(
                last_move_record(&ev).as_deref(),
                Some("transfer_out"),
                "{label}: chat left frozen on Mac after pre-finish {fault_kind:?} fault"
            );
        }
    }

    // Recover faulted components and run Retry (if first run did not already succeed).
    dst_link.set_cut(false);
    let k = killed_mask.load(Ordering::SeqCst);
    if k & 1 != 0 {
        revive(&mac);
    }
    if k & 2 != 0 {
        revive(&vm);
    }

    let final_run = if first_ok { first } else { wait_child(make_pump().spawn().unwrap()) };
    let final_ok = final_run.answer.as_ref().and_then(|v| v["ok"].as_bool()) == Some(true);
    assert!(
        final_ok,
        "{label}: Retry did not finish cleanly: stdout={} stderr={}",
        final_run.stdout, final_run.stderr
    );

    // Settle and verify zero loss, zero duplicates, zero stuck/frozen state.
    let mut mac_acpmux = mac.acpmux();
    let mut vm_acpmux = vm.acpmux();
    wait_until(SETTLE.as_secs(), &format!("{label}: settled on VM"), || {
        let on_vm = open_on(&mut vm_acpmux, &session);
        let on_mac = open_on(&mut mac_acpmux, &session);
        let ran = if on_vm { turn_results(&vm_acpmux.events(&session), QUEUED_ID) } else { 0 };
        (on_vm && !on_mac && ran >= 1).then_some(())
    });
    std::thread::sleep(Duration::from_millis(500));

    assert!(!open_on(&mut mac_acpmux, &session), "{label}: chat still open on Mac");
    assert!(open_on(&mut vm_acpmux, &session), "{label}: chat not open on VM");
    let mac_events = mac_acpmux.events(&session);
    assert_ne!(
        last_move_record(&mac_events).as_deref(),
        Some("transfer_out"),
        "{label}: chat still frozen on Mac"
    );
    let vm_events = vm_acpmux.events(&session);
    assert_eq!(turn_results(&vm_events, QUEUED_ID), 1, "{label}: queued prompt count on VM");
    assert_eq!(turn_results(&mac_events, QUEUED_ID), 0, "{label}: queued prompt ran on Mac too");
    assert_eq!(count(&vm_events, "user_message", USER_TEXT, HISTORY), 1, "{label}: history lost");
    let have: BTreeSet<(u64, String)> = vm_events
        .iter()
        .filter_map(|e| Some((e["seq"].as_u64()?, e["kind"].as_str()?.to_owned())))
        .collect();
    assert_eq!(before.difference(&have).count(), 0, "{label}: pre-move journal records missing");
    let draft = vm_acpmux.call("_acpmux/draft_get", json!({"sessionId": session}));
    assert_eq!(draft["draft"], json!(DRAFT), "{label}: draft lost");
    assert_eq!(fs::read_to_string(synced.join("src/lib.txt")).unwrap(), UNCOMMITTED);
    assert_eq!(fs::read_to_string(synced.join("notes.txt")).unwrap(), "untracked\n");
    assert_eq!(fs::read_to_string(synced.join("src/turn.txt")).unwrap(), MID_TURN_FILE);
    assert!(has_commit(&synced, &unpushed), "{label}: unpushed commit missing on VM");
}

fn run_bring_back_case(phase: Phase, fault_kind: Fault) {
    let label = format!("bring-back/{}/{fault_kind:?}", phase.name());
    eprintln!("case {label}");
    let (root, _cleanup) = make_root("bb");
    let github = root.join("github");
    let mac = Machine::start(&root, "mac", Vec::new());
    let vm = Machine::start(
        &root,
        "vm",
        vec![
            ("CMUX_TEST_CLOUD_ETC", cloud_etc(&root).to_string_lossy().into_owned()),
            ("CMUX_TEST_GIT_SEED_GITHUB", github.to_string_lossy().into_owned()),
            ("CMUX_VM_ID", "vm-move-chaos-back".to_owned()),
            ("CMUX_CODEROUTER_URL", "http://127.0.0.1:9".to_owned()),
        ],
    );
    let _kill_guard = KillAllOnDrop { homes: vec![mac.home(), vm.home()] };

    // 1. Move a chat cleanly from Mac -> Cloud VM first.
    let (repo, _) = dirty_repo(&mac.home(), &github);
    let synced = vm.home().join("work/app");
    let seeded = wait_child(
        Command::new(bin())
            .env("CMUX_TUI_STATE_DIR", mac.dir.join("state"))
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .args(["link", "seed", "push", "--socket"])
            .arg(&vm.socket)
            .arg(&repo)
            .arg(&synced)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap(),
    );
    assert_eq!(
        seeded.answer.as_ref().and_then(|v| v["ok"].as_bool()),
        Some(true),
        "{label}: setup seed push failed: {}",
        seeded.stdout
    );

    let mut mac_acpmux = mac.acpmux();
    let created = mac_acpmux.call("session/new", json!({"cwd": &repo, "mcpServers": []}));
    let session = created["sessionId"].as_str().unwrap().to_owned();
    mac_acpmux.call("session/prompt", prompt(&session, HISTORY, "p-setup-history"));
    let mac_surface = bound_agent_tab(&mac, &session);
    drop(mac_acpmux);

    let to_cloud = wait_child(
        Command::new(bin())
            .env("CMUX_TUI_STATE_DIR", mac.dir.join("state"))
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .args(["link", "agent", "move", "--from-socket"])
            .arg(&mac.socket)
            .args(["--surface", &mac_surface.to_string(), "--to-socket"])
            .arg(&vm.socket)
            .arg("--cwd")
            .arg(&synced)
            .arg("--interrupt")
            .args(["--vm-kind", "owner"])
            .args(["--sync", "seed", "--sync-socket"])
            .arg(&vm.socket)
            .arg("--sync-local")
            .arg(&repo)
            .arg("--sync-remote")
            .arg(&synced)
            .arg("--state-dir")
            .arg(root.join("pump-out"))
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap(),
    );
    assert_eq!(
        to_cloud.answer.as_ref().and_then(|v| v["ok"].as_bool()),
        Some(true),
        "{label}: setup move to cloud failed: {}",
        to_cloud.stdout
    );

    // 2. Do work on the Cloud VM before bringing back: edit files, add a turn, active turn +
    // queued prompt + draft, and bind the VM tab.
    let vm_surface = moved_chat_tab(&vm, &session);
    fs::write(synced.join("src/lib.txt"), CLOUD_EDIT).unwrap();
    let mut vm_acpmux = vm.acpmux();
    vm_acpmux.call("session/prompt", prompt(&session, CLOUD_HISTORY, "p-chaos-cloud-history"));
    vm_acpmux.send("session/prompt", prompt(&session, "until-cancel", "p-chaos-back-running"));
    wait_until(20, "cloud running turn", || {
        vm_acpmux.summary(&session).filter(|s| s["turn"].is_object()).map(|_| ())
    });
    vm_acpmux.send("session/prompt", prompt(&session, BACK_QUEUED, BACK_QUEUED_ID));
    wait_until(20, "cloud queued prompt", || {
        vm_acpmux.summary(&session).filter(|s| s["queued"].as_u64() == Some(1)).map(|_| ())
    });
    vm_acpmux.call("_acpmux/draft_set", json!({"sessionId": session, "text": DRAFT}));
    let before: BTreeSet<(u64, String)> = vm_acpmux
        .events(&session)
        .iter()
        .filter_map(|e| Some((e["seq"].as_u64()?, e["kind"].as_str()?.to_owned())))
        .collect();
    drop(vm_acpmux);

    // 3. Configure taps for Bring Back Local (VM = Src, Mac = Dst).
    let vm_link = Link::default();
    let child_pid = Arc::new(AtomicI32::new(0));
    let killed_vm = Arc::new(AtomicBool::new(false));
    let vm_daemons = daemon_pids(&vm);
    let fault_fn: Box<dyn Fn() + Send + Sync> = {
        let vm_link = vm_link.clone();
        let child_pid = child_pid.clone();
        let killed_vm = killed_vm.clone();
        Box::new(move || match fault_kind {
            Fault::Network => vm_link.set_cut(true),
            Fault::Vm => {
                signal(&vm_daemons, libc::SIGKILL);
                killed_vm.store(true, Ordering::SeqCst);
            }
            Fault::App | Fault::MacPowerOff => {
                let pid = child_pid.load(Ordering::SeqCst);
                if pid > 1 {
                    signal(&[pid], libc::SIGKILL);
                }
            }
        })
    };
    let shared = Arc::new(Shared {
        trigger: trigger_for(phase, Direction::BringBack),
        fired: AtomicBool::new(false),
        begin_answered: AtomicBool::new(false),
        counts: Mutex::default(),
        fault: fault_fn,
    });
    let vm_tap = Tap::start(
        root.join("t-vm.sock"),
        vm.socket.clone(),
        Side::Src,
        shared.clone(),
        vm_link.clone(),
    );
    let mac_tap = Tap::start(
        root.join("t-mac.sock"),
        mac.socket.clone(),
        Side::Dst,
        shared.clone(),
        Link::default(),
    );

    let seed_pull = |socket: &Path| {
        let mut cmd = Command::new(bin());
        cmd.env("CMUX_TUI_STATE_DIR", mac.dir.join("state"))
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .args(["link", "seed", "pull", "--socket"])
            .arg(socket)
            .arg(&repo)
            .arg(&synced)
            .arg("--or-copy")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        cmd
    };

    if phase == Phase::Seed {
        let child = seed_pull(&vm_tap.path).spawn().unwrap();
        child_pid.store(child.id() as i32, Ordering::SeqCst);
        let first = wait_child(child);
        assert!(shared.fired.load(Ordering::SeqCst), "{label}: fault never fired");
        assert!(
            first.answer.as_ref().and_then(|v| v["ok"].as_bool()) != Some(true),
            "{label}: seed pull unexpectedly succeeded under fault"
        );
        assert_clear_failure(&label, Direction::BringBack, failure::Stage::Copy, &first);
        vm_link.set_cut(false);
        if killed_vm.load(Ordering::SeqCst) {
            revive(&vm);
        }
        let retry = wait_child(seed_pull(&vm_tap.path).spawn().unwrap());
        assert_eq!(
            retry.answer.as_ref().and_then(|v| v["ok"].as_bool()),
            Some(true),
            "{label}: retry seed pull failed: {} {}",
            retry.stdout,
            retry.stderr
        );
        assert_eq!(fs::read_to_string(repo.join("src/lib.txt")).unwrap(), CLOUD_EDIT);
        return;
    }

    // Run pre-freeze pull cleanly, then write a mid-turn change on VM and fault `link agent move`.
    let pulled = wait_child(seed_pull(&vm.socket).spawn().unwrap());
    assert_eq!(
        pulled.answer.as_ref().and_then(|v| v["ok"].as_bool()),
        Some(true),
        "{label}: initial seed pull failed: {} {}",
        pulled.stdout,
        pulled.stderr
    );
    fs::write(synced.join("src/cloud_turn.txt"), CLOUD_MID_TURN).unwrap();

    let state = root.join("pump-back");
    let make_pump = |short_wait: bool| {
        let mut cmd = Command::new(bin());
        cmd.env("CMUX_TUI_STATE_DIR", mac.dir.join("state")).env("GIT_CONFIG_GLOBAL", "/dev/null");
        if short_wait {
            cmd.env("CMUX_TEST_SOURCE_RESTART_WAIT_MS", "1500");
        }
        cmd.args(["link", "agent", "move", "--from-socket"])
            .arg(&vm_tap.path)
            .args(["--surface", &vm_surface.to_string(), "--to-socket"])
            .arg(&mac_tap.path)
            .arg("--cwd")
            .arg(&repo)
            .arg("--interrupt")
            .args(["--sync", "pull", "--sync-socket"])
            .arg(&vm_tap.path)
            .arg("--sync-local")
            .arg(&repo)
            .arg("--sync-remote")
            .arg(&synced)
            .arg("--state-dir")
            .arg(&state)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        cmd
    };

    let child = make_pump(true).spawn().unwrap();
    child_pid.store(child.id() as i32, Ordering::SeqCst);
    let first = wait_child(child);
    assert!(shared.fired.load(Ordering::SeqCst), "{label}: fault never fired");

    let first_ok = first.answer.as_ref().and_then(|v| v["ok"].as_bool()) == Some(true);
    if !first_ok {
        assert_clear_failure(&label, Direction::BringBack, failure::Stage::Agent, &first);
    }

    // Restore network / revive VM and run Retry.
    vm_link.set_cut(false);
    if killed_vm.load(Ordering::SeqCst) {
        revive(&vm);
    }

    let final_run = if first_ok { first } else { wait_child(make_pump(false).spawn().unwrap()) };
    let final_ok = final_run.answer.as_ref().and_then(|v| v["ok"].as_bool()) == Some(true);
    assert!(
        final_ok,
        "{label}: Retry did not finish cleanly: stdout={} stderr={}",
        final_run.stdout, final_run.stderr
    );

    // Settle and verify chat is back on Mac with zero loss and zero stuck/duplicate state.
    let mut mac_acpmux = mac.acpmux();
    let mut vm_acpmux = vm.acpmux();
    wait_until(SETTLE.as_secs(), &format!("{label}: settled on Mac"), || {
        let on_mac = open_on(&mut mac_acpmux, &session);
        let on_vm = open_on(&mut vm_acpmux, &session);
        let ran =
            if on_mac { turn_results(&mac_acpmux.events(&session), BACK_QUEUED_ID) } else { 0 };
        (on_mac && !on_vm && ran >= 1).then_some(())
    });
    std::thread::sleep(Duration::from_millis(500));

    assert!(open_on(&mut mac_acpmux, &session), "{label}: chat not open on Mac");
    assert!(!open_on(&mut vm_acpmux, &session), "{label}: chat still open on VM");
    let vm_events = vm_acpmux.events(&session);
    assert_ne!(
        last_move_record(&vm_events).as_deref(),
        Some("transfer_out"),
        "{label}: chat still frozen on VM"
    );
    let mac_events = mac_acpmux.events(&session);
    assert_eq!(turn_results(&mac_events, BACK_QUEUED_ID), 1, "{label}: queued prompt count on Mac");
    assert_eq!(turn_results(&vm_events, BACK_QUEUED_ID), 0, "{label}: queued prompt ran on VM too");
    assert_eq!(
        count(&mac_events, "user_message", USER_TEXT, CLOUD_HISTORY),
        1,
        "{label}: cloud history lost"
    );
    let have: BTreeSet<(u64, String)> = mac_events
        .iter()
        .filter_map(|e| Some((e["seq"].as_u64()?, e["kind"].as_str()?.to_owned())))
        .collect();
    assert_eq!(before.difference(&have).count(), 0, "{label}: pre-move journal records missing");
    let draft = mac_acpmux.call("_acpmux/draft_get", json!({"sessionId": session}));
    assert_eq!(draft["draft"], json!(DRAFT), "{label}: draft lost");
    assert_eq!(fs::read_to_string(repo.join("src/lib.txt")).unwrap(), CLOUD_EDIT);
    assert_eq!(fs::read_to_string(repo.join("src/cloud_turn.txt")).unwrap(), CLOUD_MID_TURN);
}

#[test]
fn move_to_cloud_network_kill_in_each_phase() {
    for phase in [
        Phase::Seed,
        Phase::BeforeBegin,
        Phase::FrozenSync,
        Phase::AfterReceive,
        Phase::MidCopy,
        Phase::BeforeFinish,
        Phase::AfterFinish,
        Phase::AfterCommit,
    ] {
        run_to_cloud_case(phase, Fault::Network);
    }
}

#[test]
fn move_to_cloud_vm_kill_in_each_phase() {
    for phase in [
        Phase::Seed,
        Phase::BeforeBegin,
        Phase::FrozenSync,
        Phase::AfterReceive,
        Phase::MidCopy,
        Phase::BeforeFinish,
        Phase::AfterFinish,
        Phase::AfterCommit,
    ] {
        run_to_cloud_case(phase, Fault::Vm);
    }
}

#[test]
fn move_to_cloud_app_kill_in_each_phase() {
    for phase in [
        Phase::Seed,
        Phase::BeforeBegin,
        Phase::AfterBegin,
        Phase::FrozenSync,
        Phase::AfterReceive,
        Phase::MidCopy,
        Phase::BeforeFinish,
        Phase::AfterFinish,
        Phase::AfterCommit,
    ] {
        run_to_cloud_case(phase, Fault::App);
    }
    // Full Mac + app power-off right after freeze and right after commit (previously KNOWN bugs).
    run_to_cloud_case(Phase::AfterBegin, Fault::MacPowerOff);
    run_to_cloud_case(Phase::AfterCommit, Fault::MacPowerOff);
}

#[test]
fn bring_back_local_faults_in_each_phase() {
    for phase in [
        Phase::Seed,
        Phase::BeforeBegin,
        Phase::FrozenSync,
        Phase::MidCopy,
        Phase::AfterFinish,
        Phase::AfterCommit,
    ] {
        run_bring_back_case(phase, Fault::Network);
    }
    for phase in [
        Phase::Seed,
        Phase::BeforeBegin,
        Phase::AfterBegin,
        Phase::MidCopy,
        Phase::AfterFinish,
        Phase::AfterCommit,
    ] {
        run_bring_back_case(phase, Fault::Vm);
    }
    for phase in [
        Phase::Seed,
        Phase::BeforeBegin,
        Phase::AfterBegin,
        Phase::FrozenSync,
        Phase::MidCopy,
        Phase::AfterFinish,
        Phase::AfterCommit,
    ] {
        run_bring_back_case(phase, Fault::App);
    }
}
