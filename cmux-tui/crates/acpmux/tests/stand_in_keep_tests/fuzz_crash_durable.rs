//! Fuzz row g: random chat, session, queue, outbox, watch and permission operations from several
//! concurrent clients against a real acpmux daemon, with `kill -9` of that daemon at random
//! points (between requests, and while other clients' requests are in flight), then a restart on
//! the same `ACPMUX_HOME`.
//!
//! Oracles:
//! 1. Every answer the daemon's documents call durable survives the crash and the restart:
//!    - `_acpmux/draft_set`: "the one durable shared draft" (docs/acpmux-schema.json,
//!      `_acpmux/composer_set` note);
//!    - an accepted prompt (`_acpmux/prompt_accepted`, queued or not) is still queued or ran, and
//!      a prompt `_acpmux/queue_remove` answered `removed` never comes back: "the queue is rebuilt
//!      from the log" (schema, `_acpmux/prompt_withdraw` note);
//!    - `_acpmux/send_queue`: "That answer is the ack: the message is the daemon's to deliver from
//!      then on, across a restart too" (README, the outbox);
//!    - `_acpmux/watch_add` / `_acpmux/watch_rm`: "Watches and undelivered messages survive
//!      restart" (README, `durable-watches-v1`);
//!    - `session/new`: a created chat is still listed ("a daemon restart before then keeps it",
//!      schema `session/new`; `store.mode` `local` writes `sessions/<id>/session.json`).
//!
//!    Losses of answers no document promises (a rename, `_acpmux/markUnread`, `session/set_mode`,
//!    a permission answer's `permission_decision` record) are printed as `FUZZ-G NOTE` lines,
//!    not violations.
//! 2. No request waits more than 2 s for its answer while the daemon is up (a prompt's answer is
//!    its `_acpmux/prompt_accepted`, not its turn's end).
//! 3. The restarted daemon answers, lists no session twice and none this test did not create,
//!    and is still running after the checks (no crash loop).
//!
//! On a violation the test prints `FUZZ-G VIOLATION seed=.. step=.. op=.. what=..`, replays the
//! issued operations one at a time (kills included) and shrinks them by dropping operations,
//! and prints the shortest list that still shows the same kind of violation.
//!
//! These are measurements a fuzz owner runs on the fleet, not CI tests (kept out of CI under the
//! 2026-10-23 no-new-CI rule, since lifted): each test runs only in a fleet step whose key names
//! it (`CMUX_CI_STEP_KEY` contains `fuzz-g`), or when `ACPMUX_FUZZ_SEED` is set; elsewhere it
//! prints `FUZZ-G SKIP` and passes.
//! `ACPMUX_FUZZ_SEED` (a u64) and `ACPMUX_FUZZ_ROUNDS` (kills per seed) choose the run; without
//! them each test runs its three seeds, 12 kills each, at most 70 s a seed.
//!
//! The `fuzz_g_oracle_*` tests at the end are not gated: they start no daemon, take about 15 ms
//! each and run in every test run. Each builds the model state a fault leaves and asserts that
//! the oracle reports it.
use crate::daemon_env;

use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};
use std::io::{BufRead, BufReader, ErrorKind, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Child, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// The longest a request may wait for its answer while the daemon is up.
const STALL_MS: u64 = 2_000;
/// Clients that send at once.
const CLIENTS: usize = 3;
/// Operations one client sends at most between two kills.
const OPS_PER_CLIENT: usize = 24;

// ------------------------------------------------------------------ PRNG

/// SplitMix64: small, seeded, and the same on every host.
#[derive(Clone)]
struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }
    fn below(&mut self, n: u64) -> u64 {
        if n == 0 { 0 } else { self.next() % n }
    }
    fn pick<'a, T>(&mut self, items: &'a [T]) -> Option<&'a T> {
        if items.is_empty() {
            return None;
        }
        items.get(self.below(items.len() as u64) as usize)
    }
}

// ------------------------------------------------------------------ operations

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Role {
    /// Idle between prompts: echo turns.
    Plain,
    /// A turn that runs until cancelled, so prompts queue behind it.
    Busy,
    /// A turn that waits on a permission answer.
    Ask,
}

/// One operation. Chats are named by their creation label, so a replay that drops a create
/// skips the operations on that chat.
#[derive(Clone, Debug)]
enum Op {
    NewChat {
        label: u32,
        role: Role,
    },
    DraftSet {
        chat: u32,
        text: String,
    },
    Rename {
        chat: u32,
        name: String,
    },
    MarkUnread {
        chat: u32,
    },
    SetMode {
        chat: u32,
        mode: String,
    },
    Prompt {
        chat: u32,
        pid: String,
    },
    QueueRemove {
        chat: u32,
        pid: String,
    },
    SendQueue {
        chat: u32,
        pid: String,
    },
    WatchAdd {
        to: u32,
        watched: u32,
        tag: u32,
    },
    WatchRm {
        tag: u32,
    },
    PermissionAnswer {
        chat: u32,
    },
    /// `kill -9` of the daemon, then a restart and the checks (replays only; the fuzz run kills
    /// from its own thread).
    Kill,
}

impl Op {
    fn name(&self) -> &'static str {
        match self {
            Op::NewChat { .. } => "session/new",
            Op::DraftSet { .. } => "_acpmux/draft_set",
            Op::Rename { .. } => "_acpmux/rename",
            Op::MarkUnread { .. } => "_acpmux/markUnread",
            Op::SetMode { .. } => "session/set_mode",
            Op::Prompt { .. } => "session/prompt",
            Op::QueueRemove { .. } => "_acpmux/queue_remove",
            Op::SendQueue { .. } => "_acpmux/send_queue",
            Op::WatchAdd { .. } => "_acpmux/watch_add",
            Op::WatchRm { .. } => "_acpmux/watch_rm",
            Op::PermissionAnswer { .. } => "_acpmux/permission_respond",
            Op::Kill => "kill -9",
        }
    }
}

// ------------------------------------------------------------------ the client

enum Reply {
    Ok(Value),
    Err(Value),
    /// The socket closed (the daemon died) before the answer.
    Dead,
    /// No answer within the read timeout while the socket stayed open.
    Timeout,
}

struct Client {
    reader: BufReader<UnixStream>,
    writer: UnixStream,
    next: u64,
}

enum Line {
    Msg(Value),
    Dead,
    Timeout,
}

impl Client {
    fn connect(socket: &Path) -> Option<Self> {
        let stream = UnixStream::connect(socket).ok()?;
        stream.set_read_timeout(Some(Duration::from_secs(20))).ok()?;
        let reader = BufReader::new(stream.try_clone().ok()?);
        let mut client = Self { reader, writer: stream, next: 0 };
        let hello = json!({"protocolVersion": 1, "clientInfo": {"name": "fuzz-g"}});
        match client.call("initialize", hello) {
            Reply::Ok(_) => Some(client),
            _ => None,
        }
    }

    fn send(&mut self, method: &str, params: Value) -> Option<u64> {
        self.next += 1;
        let line = json!({"jsonrpc": "2.0", "id": self.next, "method": method, "params": params});
        self.writer.write_all(format!("{line}\n").as_bytes()).ok()?;
        Some(self.next)
    }

    fn line(&mut self) -> Line {
        let mut text = String::new();
        match self.reader.read_line(&mut text) {
            Ok(0) => Line::Dead,
            Ok(_) => Line::Msg(serde_json::from_str(&text).unwrap_or(Value::Null)),
            Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => {
                Line::Timeout
            }
            Err(_) => Line::Dead,
        }
    }

    fn is_answer(v: &Value, id: u64) -> bool {
        v.get("method").is_none() && v.get("id") == Some(&json!(id))
    }

    fn call(&mut self, method: &str, params: Value) -> Reply {
        let Some(id) = self.send(method, params) else { return Reply::Dead };
        loop {
            match self.line() {
                Line::Dead => return Reply::Dead,
                Line::Timeout => return Reply::Timeout,
                Line::Msg(v) if Self::is_answer(&v, id) => {
                    return match v.get("error") {
                        Some(e) => Reply::Err(e.clone()),
                        None => Reply::Ok(v["result"].clone()),
                    };
                }
                Line::Msg(_) => {}
            }
        }
    }

    /// Sends a prompt and waits for its `_acpmux/prompt_accepted` (or an early answer).
    fn prompt(&mut self, session: &str, text: &str, pid: &str) -> Reply {
        let params = json!({"sessionId": session, "prompt": [{"type": "text", "text": text}],
                            "_meta": {"acpmux": {"promptId": pid, "steer": false}}});
        let Some(id) = self.send("session/prompt", params) else { return Reply::Dead };
        loop {
            match self.line() {
                Line::Dead => return Reply::Dead,
                Line::Timeout => return Reply::Timeout,
                Line::Msg(v)
                    if v["method"] == "_acpmux/prompt_accepted"
                        && v["params"]["promptId"] == pid =>
                {
                    return Reply::Ok(v["params"].clone());
                }
                Line::Msg(v) if Self::is_answer(&v, id) => {
                    return match v.get("error") {
                        Some(e) => Reply::Err(e.clone()),
                        None => Reply::Ok(v["result"].clone()),
                    };
                }
                Line::Msg(_) => {}
            }
        }
    }

    /// A prompt whose answer nobody waits for (a turn that runs until cancelled).
    fn prompt_async(&mut self, session: &str, text: &str, pid: &str) {
        let params = json!({"sessionId": session, "prompt": [{"type": "text", "text": text}],
                            "_meta": {"acpmux": {"promptId": pid, "steer": false}}});
        let _ = self.send("session/prompt", params);
    }

    /// `call`, retried on a fresh connection only to read state after a restart.
    fn get(&mut self, method: &str, params: Value) -> Result<Value, String> {
        match self.call(method, params) {
            Reply::Ok(v) => Ok(v),
            Reply::Err(e) => Err(format!("{method} error {e}")),
            Reply::Dead => Err(format!("{method}: the daemon closed the socket")),
            Reply::Timeout => Err(format!("{method}: no answer in 20 s")),
        }
    }
}

// ------------------------------------------------------------------ the daemon

struct Daemon {
    home: PathBuf,
    socket: PathBuf,
    child: Option<Child>,
    starts: u32,
    /// The pid of the daemon killed last, and its child pids just before the kill (Linux).
    killed: Option<(u32, Vec<u32>)>,
    /// A start failed on the lock: the home stays for the diagnosis (candidate g3).
    keep_home: bool,
    /// The daemon had already exited by itself when the test came to kill it: its status.
    self_exit: Option<String>,
}

impl Daemon {
    fn new(tag: &str) -> Self {
        // Short, under /tmp: the socket path must stay under the macOS limit.
        // A counter too: tests of one process (plain `cargo test`) may use one seed or tag.
        static HOMES: AtomicU64 = AtomicU64::new(0);
        let n = HOMES.fetch_add(1, Ordering::SeqCst);
        let home = PathBuf::from("/tmp").join(format!("amx-fg-{tag}-{}-{n}", std::process::id()));
        let _ = std::fs::remove_dir_all(&home);
        std::fs::create_dir_all(home.join("p")).expect("home");
        // The daemon refuses a state folder others may write to.
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&home, std::fs::Permissions::from_mode(0o700)).unwrap();
        let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
        let config = json!({"harnesses": {"fake": {"argv": ["python3", fake]}},
                            "defaultHarness": "fake", "permissionPolicy": "ask",
                            "agentInbox": false, "autoResumeDelaysMs": []});
        std::fs::write(home.join("config.json"), config.to_string()).expect("config");
        std::fs::set_permissions(home.join("config.json"), std::fs::Permissions::from_mode(0o600))
            .unwrap();
        let socket = home.join("s.sock");
        Self {
            home,
            socket,
            child: None,
            starts: 0,
            killed: None,
            keep_home: false,
            self_exit: None,
        }
    }

    /// Starts the daemon and waits until it answers `initialize`; the time it took.
    fn start(&mut self) -> Result<Duration, String> {
        let began = Instant::now();
        self.starts += 1;
        let log = std::fs::File::create(self.home.join(format!("stderr-{}.log", self.starts)))
            .map_err(|e| e.to_string())?;
        let child = daemon_env::command(&self.home, daemon_env::Agents::StandIn, &[])
            .args(["daemon", "run", "--log", "warn"])
            .env("ACPMUX_HOME", &self.home)
            .env("ACPMUX_SOCKET", &self.socket)
            // No agent hosts: a host outlives its daemon, and this test kills only the daemon.
            .env("ACPMUX_AGENT_HOSTS", "0")
            .env("ACPMUX_LOGIN_ENV", "0")
            .current_dir(self.home.join("p"))
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::from(log))
            .spawn()
            .map_err(|e| format!("spawn: {e}"))?;
        self.child = Some(child);
        let deadline = began + Duration::from_secs(30);
        loop {
            if Client::connect(&self.socket).is_some() {
                return Ok(began.elapsed());
            }
            if let Some(child) = self.child.as_mut()
                && let Ok(Some(status)) = child.try_wait()
            {
                self.child = None;
                // 75: another daemon holds daemon.lock (`cli/entry.rs`). Find who (g3).
                if status.code() == Some(75) {
                    self.keep_home = true;
                    self.lock_diagnosis();
                }
                return Err(format!("the daemon exited at start: {status}"));
            }
            if Instant::now() > deadline {
                return Err("the daemon did not answer within 30 s of its start".into());
            }
            std::thread::sleep(Duration::from_millis(25));
        }
    }

    /// `kill -9` of the daemon child this test started.
    fn kill9(&mut self) {
        if let Some(mut child) = self.child.take() {
            self.killed = Some((child.id(), children_of(child.id())));
            if let Ok(Some(status)) = child.try_wait() {
                self.self_exit = Some(status.to_string());
            } else {
                // SAFETY: the unreaped daemon child this test started.
                unsafe { libc::kill(child.id() as i32, libc::SIGKILL) };
            }
            let _ = child.wait();
        }
    }

    fn running(&mut self) -> bool {
        self.child.as_mut().is_some_and(|c| matches!(c.try_wait(), Ok(None)))
    }

    fn stderr_tail(&self) -> String {
        let text = std::fs::read_to_string(self.home.join(format!("stderr-{}.log", self.starts)))
            .unwrap_or_default();
        let lines: Vec<&str> = text.lines().collect();
        lines[lines.len().saturating_sub(8)..].join(" | ")
    }
}

impl Daemon {
    /// Who holds `daemon.lock` now: every process with the file open (`/proc/*/fd`), each with
    /// `ps -o pid,ppid,lstart,command` and whether it was a child of the daemon killed last;
    /// the lock file's text (the pid the last holder wrote), its `/proc/locks` lines, and the
    /// failed daemon's whole stderr. Printed as `FUZZ-G G3-DIAG` lines (candidate g3).
    fn lock_diagnosis(&self) {
        let lock = self.home.join("daemon.lock");
        let say = |line: String| println!("FUZZ-G G3-DIAG {line}");
        say(format!("killed daemon: {:?}", self.killed));
        say(format!("daemon.lock text: {:?}", std::fs::read_to_string(&lock).unwrap_or_default()));
        for pid in fd_holders(&lock) {
            let child = self.killed.as_ref().is_some_and(|(_, kids)| kids.contains(&pid));
            let ps = std::process::Command::new("ps")
                .args(["-o", "pid,ppid,lstart,command", "-p", &pid.to_string()])
                .output()
                .map(|o| String::from_utf8_lossy(&o.stdout).replace('\n', " / "))
                .unwrap_or_default();
            say(format!("holder pid={pid} child_of_killed_daemon={child} ps: {ps}"));
        }
        say(format!("proc locks: {}", proc_locks(&lock)));
        let stderr = std::fs::read_to_string(self.home.join(format!("stderr-{}.log", self.starts)))
            .unwrap_or_default();
        for line in stderr.lines() {
            say(format!("stderr: {line}"));
        }
        say(format!("home kept at {}", self.home.display()));
    }
}

/// The child pids of `pid` (Linux `/proc/<pid>/task/*/children`); empty elsewhere.
fn children_of(pid: u32) -> Vec<u32> {
    let mut out = Vec::new();
    let Ok(tasks) = std::fs::read_dir(format!("/proc/{pid}/task")) else { return out };
    for task in tasks.flatten() {
        let text = std::fs::read_to_string(task.path().join("children")).unwrap_or_default();
        out.extend(text.split_whitespace().filter_map(|p| p.parse::<u32>().ok()));
    }
    out
}

/// The pids with `path` open (Linux `/proc/*/fd`); empty elsewhere.
fn fd_holders(path: &Path) -> Vec<u32> {
    let mut out = Vec::new();
    let Ok(procs) = std::fs::read_dir("/proc") else { return out };
    for entry in procs.flatten() {
        let Some(pid) = entry.file_name().to_str().and_then(|n| n.parse::<u32>().ok()) else {
            continue;
        };
        let Ok(fds) = std::fs::read_dir(entry.path().join("fd")) else { continue };
        if fds.flatten().any(|fd| std::fs::read_link(fd.path()).is_ok_and(|t| t == path)) {
            out.push(pid);
        }
    }
    out
}

/// The `/proc/locks` lines for `path`'s inode (Linux); empty elsewhere.
fn proc_locks(path: &Path) -> String {
    use std::os::unix::fs::MetadataExt;
    let Ok(ino) = std::fs::metadata(path).map(|m| m.ino()) else { return String::new() };
    let suffix = format!(":{ino} ");
    std::fs::read_to_string("/proc/locks")
        .unwrap_or_default()
        .lines()
        .filter(|l| l.contains(&suffix))
        .collect::<Vec<_>>()
        .join(" / ")
}

impl Drop for Daemon {
    fn drop(&mut self) {
        self.kill9();
        if !self.keep_home {
            let _ = std::fs::remove_dir_all(&self.home);
        }
    }
}

// ------------------------------------------------------------------ the model

/// One write to a register (a draft, a name, a mode).
#[derive(Clone, Debug)]
struct RegWrite {
    value: Option<String>,
    sent: Instant,
    acked: Option<Instant>,
    /// The write's own number (`Model::next_seq`): its answer finds it by this, never by time.
    seq: u64,
}

/// The values a register may hold after a crash: any write that no acknowledged write followed
/// (one sent after its answer), or the initial value when nothing was acknowledged.
fn allowed(writes: &[RegWrite]) -> Option<Vec<Option<String>>> {
    if !writes.iter().any(|w| w.acked.is_some()) {
        return None;
    }
    let ok = writes
        .iter()
        .filter(|w| {
            !writes.iter().any(|t| t.acked.is_some() && w.acked.is_some_and(|a| a < t.sent))
        })
        .map(|w| w.value.clone())
        .collect();
    Some(ok)
}

#[derive(Clone, Default)]
struct ChatModel {
    id: Option<String>,
    role: Option<Role>,
    /// The create was sent but not answered (the daemon died).
    unsure: bool,
    drafts: Vec<RegWrite>,
    names: Vec<RegWrite>,
    modes: Vec<RegWrite>,
    unread_acked: bool,
    /// A `draft_set` was sent for this chat: only then does its draft check count as one.
    draft_written: bool,
    /// Prompt ids the daemon accepted, and those it may have taken.
    accepted: BTreeSet<String>,
    maybe: BTreeSet<String>,
    /// Prompt ids `_acpmux/queue_remove` answered `removed: true` for.
    removed: BTreeSet<String>,
    /// Prompt ids a `_acpmux/queue_remove` was sent for: the daemon may have removed them,
    /// whatever the answer (a kill can cut it), so their absence after a restart is no loss.
    remove_sent: BTreeSet<String>,
    /// Permission ids answered.
    answered: BTreeSet<String>,
}

impl ChatModel {
    /// A `queue_remove` answered: the request is settled either way.
    fn remove_answered(&mut self, pid: &str, removed: bool) {
        self.remove_sent.remove(pid);
        if removed {
            self.accepted.remove(pid);
            self.removed.insert(pid.to_owned());
        }
    }
}

/// What a restart check finds for one chat's prompts, from its queue (JSON) and its
/// `user_message` records (`ran`).
#[derive(Clone, Debug, Default, PartialEq)]
struct PromptVerdict {
    /// Accepted, no removal sent, neither queued nor run: lost.
    lost: Vec<String>,
    /// Removed (`removed: true`, or a cut removal seen to land), yet queued or run: the
    /// removal was lost.
    back: Vec<String>,
    /// A removal was sent and its answer cut, and the prompt is gone: the removal landed.
    cut: Vec<String>,
    /// A removal was sent and its answer cut, and the prompt is still there: it did not.
    kept: Vec<String>,
}

impl PromptVerdict {
    /// Nothing to read again: no loss, no prompt back, and no cut removal that seems to have
    /// landed. A prompt moving from the queue to its turn between the two reads looks absent;
    /// read as a landed removal, a later check would report it back.
    fn settled(&self) -> bool {
        self.lost.is_empty() && self.back.is_empty() && self.cut.is_empty()
    }
}

/// Whether a restart check reads a chat's prompts again after read `attempt` (0-based) gave
/// `now`, the read before it having given `before`.
fn read_again(attempt: usize, now: &PromptVerdict, before: Option<&PromptVerdict>) -> bool {
    // Two reads in a row that agree are the chat's state: a prompt moving from its queue to
    // its turn changes between them. More reads only add chances to read it mid-move.
    !now.settled() && attempt < 5 && before != Some(now)
}

/// Whether a restart check counts this chat as a checked draft.
fn counts_as_draft_check(c: &ChatModel) -> bool {
    allowed(&c.drafts).is_some() && c.draft_written
}

fn classify_prompts(c: &ChatModel, queue: &str, ran: &str) -> PromptVerdict {
    let key = |p: &str| format!("\"promptId\":\"{p}\"");
    let present = |p: &str| queue.contains(&key(p)) || ran.contains(&key(p));
    let mut v = PromptVerdict::default();
    for p in &c.accepted {
        match (present(p), c.remove_sent.contains(p)) {
            (true, true) => v.kept.push(p.clone()),
            (true, false) => {}
            (false, true) => v.cut.push(p.clone()),
            (false, false) => v.lost.push(p.clone()),
        }
    }
    v.back = c.removed.iter().filter(|p| present(p)).cloned().collect();
    v
}

/// What a restart check read for one chat, to settle the model with ([`settle`]).
#[derive(Debug, Default)]
struct Seen {
    label: u32,
    draft: Option<Option<String>>,
    name: Option<Option<String>>,
    mode: Option<Option<String>>,
    prompts: PromptVerdict,
}

/// After a restart check: each register holds what the check read, as one acknowledged write
/// at `at` (an unanswered older write can no longer come back); a removal whose answer the
/// kill cut is settled by what the check found.
fn settle(m: &mut Model, seen: &[Seen], at: Instant) {
    m.next_seq += 1;
    let seq = m.next_seq;
    for s in seen {
        let Some(c) = m.chats.get_mut(&s.label) else { continue };
        let rebase = |writes: &mut Vec<RegWrite>, v: &Option<Option<String>>| {
            if let Some(v) = v {
                *writes = vec![RegWrite { value: v.clone(), sent: at, acked: Some(at), seq }];
            }
        };
        rebase(&mut c.drafts, &s.draft);
        rebase(&mut c.names, &s.name);
        rebase(&mut c.modes, &s.mode);
        for p in &s.prompts.cut {
            c.remove_sent.remove(p);
            c.accepted.remove(p);
            c.removed.insert(p.clone());
        }
        for p in &s.prompts.kept {
            c.remove_sent.remove(p);
        }
    }
}

/// Every request (answered, failed, timed out or cut by a kill) that waited over `STALL_MS`.
fn stall_findings(issued: &[Issued]) -> Vec<Finding> {
    issued
        .iter()
        .enumerate()
        .filter(|(_, i)| !matches!(i.op, Op::Kill))
        .filter_map(|(step, i)| {
            let ms = i.latency_ms?;
            (ms > STALL_MS).then(|| Finding {
                step,
                op: i.op.name().into(),
                kind: "stall",
                what: format!("{ms} ms ({})", i.outcome),
            })
        })
        .collect()
}

/// Why a run proves nothing: it did no operation, no kill, or checked no prompt or draft.
fn work_findings(ops: u64, kills: u64, checked: &BTreeMap<&'static str, u64>) -> Vec<String> {
    let mut out = Vec::new();
    if ops == 0 {
        out.push("no operation ran".to_owned());
    }
    if kills == 0 {
        out.push("no kill happened".to_owned());
    }
    for kind in ["prompts", "drafts"] {
        if checked.get(kind).copied().unwrap_or(0) == 0 {
            out.push(format!("no {kind} were checked after a restart"));
        }
    }
    out
}

#[derive(Default)]
struct WatchModel {
    id: Option<String>,
    to: u32,
    removed: bool,
    maybe_removed: bool,
}

/// What one issued operation did.
#[derive(Clone, Debug)]
struct Issued {
    op: Op,
    outcome: &'static str,
    latency_ms: Option<u64>,
}

#[derive(Default)]
struct Model {
    chats: BTreeMap<u32, ChatModel>,
    /// The outbox's acknowledged deliveries: (delivery id, step).
    deliveries: Vec<(String, usize)>,
    watches: BTreeMap<u32, WatchModel>,
    issued: Vec<Issued>,
    next_label: u32,
    next_tag: u32,
    next_pid: u64,
    /// The last number a register write took (`RegWrite::seq`).
    next_seq: u64,
    /// When the test last killed the daemon: a request cut by that kill waited until then.
    killed_at: Option<Instant>,
}

impl Model {
    fn chats_with(&self, role: Option<Role>) -> Vec<u32> {
        self.chats
            .iter()
            .filter(|(_, c)| c.id.is_some() && (role.is_none() || c.role == role))
            .map(|(k, _)| *k)
            .collect()
    }

    fn id(&self, label: u32) -> Option<String> {
        self.chats.get(&label).and_then(|c| c.id.clone())
    }
}

/// A violation or a note, with the step it is about.
#[derive(Clone, Debug)]
struct Finding {
    step: usize,
    op: String,
    kind: &'static str,
    what: String,
}

// ------------------------------------------------------------------ generating and running ops

/// Picks the next operation for the current model.
fn generate(rng: &mut Rng, model: &mut Model, seed: u64) -> Op {
    let chats = model.chats_with(None);
    let roll = rng.below(100);
    if chats.len() < 2 || roll < 8 {
        model.next_label += 1;
        let role = match rng.below(3) {
            0 => Role::Plain,
            1 => Role::Busy,
            _ => Role::Ask,
        };
        return Op::NewChat { label: model.next_label, role };
    }
    let chat = *rng.pick(&chats).unwrap();
    model.next_pid += 1;
    let pid = format!("fg-{seed:x}-{}", model.next_pid);
    match roll {
        8..=25 => {
            let text = if rng.below(6) == 0 { String::new() } else { format!("draft {pid}") };
            Op::DraftSet { chat, text }
        }
        26..=31 => Op::Rename { chat, name: format!("n-{pid}") },
        32..=35 => Op::MarkUnread { chat },
        36..=41 => {
            let mode = if rng.below(2) == 0 { "normal" } else { "strict" };
            Op::SetMode { chat, mode: mode.into() }
        }
        42..=61 => {
            let busy = model.chats_with(Some(Role::Busy));
            let chat = rng.pick(&busy).copied().unwrap_or(chat);
            Op::Prompt { chat, pid }
        }
        62..=69 => {
            let pending: Vec<(u32, String)> = model
                .chats
                .iter()
                .flat_map(|(k, c)| c.accepted.iter().map(move |p| (*k, p.clone())))
                .collect();
            match rng.pick(&pending) {
                Some((chat, pid)) => Op::QueueRemove { chat: *chat, pid: pid.clone() },
                None => Op::DraftSet { chat, text: format!("draft {pid}") },
            }
        }
        70..=81 => Op::SendQueue { chat, pid },
        82..=89 => {
            let other: Vec<u32> = chats.iter().copied().filter(|c| *c != chat).collect();
            let watched = *rng.pick(&other).unwrap();
            model.next_tag += 1;
            Op::WatchAdd { to: chat, watched, tag: model.next_tag }
        }
        90..=93 => {
            let live: Vec<u32> = model
                .watches
                .iter()
                .filter(|(_, w)| w.id.is_some() && !w.removed)
                .map(|(k, _)| *k)
                .collect();
            match rng.pick(&live) {
                Some(tag) => Op::WatchRm { tag: *tag },
                None => Op::MarkUnread { chat },
            }
        }
        _ => {
            let ask = model.chats_with(Some(Role::Ask));
            match rng.pick(&ask) {
                Some(chat) => Op::PermissionAnswer { chat: *chat },
                None => Op::MarkUnread { chat },
            }
        }
    }
}

/// The turn a chat of `role` runs while it waits: Busy runs until cancelled, Ask waits on a
/// permission answer.
fn arm(client: &mut Client, id: &str, role: Role, n: u64) {
    match role {
        Role::Busy => client.prompt_async(id, "until-cancel", &format!("arm-busy-{n}")),
        Role::Ask => client.prompt_async(id, "ask: fuzz", &format!("arm-ask-{n}")),
        Role::Plain => {}
    }
}

/// Sends `op` and records what came back. Returns false once the daemon is gone.
fn run_op(client: &mut Client, model: &Mutex<Model>, op: Op, home: &Path) -> bool {
    let sent = Instant::now();
    // Register writes are noted before they go, so a write the daemon may have taken counts.
    let (step, seq) = {
        let mut m = model.lock().unwrap();
        m.next_seq += 1;
        let seq = m.next_seq;
        match &op {
            Op::DraftSet { chat, text } => {
                let value = (!text.trim().is_empty()).then(|| text.clone());
                if let Some(c) = m.chats.get_mut(chat) {
                    c.drafts.push(RegWrite { value, sent, acked: None, seq });
                    c.draft_written = true;
                }
            }
            Op::Rename { chat, name } => {
                if let Some(c) = m.chats.get_mut(chat) {
                    c.names.push(RegWrite { value: Some(name.clone()), sent, acked: None, seq });
                }
            }
            Op::SetMode { chat, mode } => {
                if let Some(c) = m.chats.get_mut(chat) {
                    c.modes.push(RegWrite { value: Some(mode.clone()), sent, acked: None, seq });
                }
            }
            Op::NewChat { label, role } => {
                let c = m.chats.entry(*label).or_default();
                c.role = Some(*role);
                c.unsure = true;
            }
            Op::Prompt { chat, pid } => {
                if let Some(c) = m.chats.get_mut(chat) {
                    c.maybe.insert(pid.clone());
                    // A prompt subscribes this connection as showing the chat
                    // (`server/view.rs` `subscribe_local`), which is seeing it: unread clears.
                    c.unread_acked = false;
                }
            }
            Op::QueueRemove { chat, pid } => {
                if let Some(c) = m.chats.get_mut(chat) {
                    c.remove_sent.insert(pid.clone());
                }
            }
            Op::PermissionAnswer { chat } => {
                // Its next waiting turn is a prompt too (`arm`).
                if let Some(c) = m.chats.get_mut(chat) {
                    c.unread_acked = false;
                }
            }
            _ => {}
        }
        m.issued.push(Issued { op: op.clone(), outcome: "sent", latency_ms: None });
        (m.issued.len() - 1, seq)
    };
    let id_of = |label: &u32| model.lock().unwrap().id(*label);
    let (reply, after): (Reply, After) = match &op {
        Op::Kill => return true,
        Op::NewChat { label, role } => {
            let params = json!({"cwd": home.join("p"), "mcpServers": [],
                                "_meta": {"acpmux": {"name": format!("c{label}")}}});
            let (label, role) = (*label, *role);
            (
                client.call("session/new", params),
                then(move |m: &mut Model, v: &Value| {
                    let c = m.chats.entry(label).or_default();
                    c.id = v["sessionId"].as_str().map(str::to_owned);
                    c.role = Some(role);
                    c.unsure = false;
                    c.names.push(RegWrite {
                        value: Some(format!("c{label}")),
                        sent,
                        acked: Some(sent),
                        seq,
                    });
                }),
            )
        }
        Op::DraftSet { chat, text } => {
            let Some(id) = id_of(chat) else { return true };
            let chat = *chat;
            (
                client.call("_acpmux/draft_set", json!({"sessionId": id, "text": text})),
                then(move |m: &mut Model, _v: &Value| ack_last(m, chat, Reg::Draft, seq)),
            )
        }
        Op::Rename { chat, name } => {
            let Some(id) = id_of(chat) else { return true };
            let chat = *chat;
            (
                client.call("_acpmux/rename", json!({"sessionId": id, "newName": name})),
                then(move |m: &mut Model, _v: &Value| ack_last(m, chat, Reg::Name, seq)),
            )
        }
        Op::MarkUnread { chat } => {
            let Some(id) = id_of(chat) else { return true };
            let chat = *chat;
            (
                client.call("_acpmux/markUnread", json!({"sessionId": id})),
                then(move |m: &mut Model, _v: &Value| {
                    if let Some(c) = m.chats.get_mut(&chat) {
                        c.unread_acked = true;
                    }
                }),
            )
        }
        Op::SetMode { chat, mode } => {
            let Some(id) = id_of(chat) else { return true };
            let chat = *chat;
            (
                client.call("session/set_mode", json!({"sessionId": id, "modeId": mode})),
                then(move |m: &mut Model, _v: &Value| ack_last(m, chat, Reg::Mode, seq)),
            )
        }
        Op::Prompt { chat, pid } => {
            let Some(id) = id_of(chat) else { return true };
            let (chat, p) = (*chat, pid.clone());
            (
                client.prompt(&id, &format!("q {pid}"), pid),
                then(move |m: &mut Model, _v: &Value| {
                    if let Some(c) = m.chats.get_mut(&chat) {
                        c.accepted.insert(p);
                    }
                }),
            )
        }
        Op::QueueRemove { chat, pid } => {
            let Some(id) = id_of(chat) else { return true };
            let (chat, p) = (*chat, pid.clone());
            (
                client.call("_acpmux/queue_remove", json!({"sessionId": id, "promptId": pid})),
                then(move |m: &mut Model, v: &Value| {
                    if let Some(c) = m.chats.get_mut(&chat) {
                        c.remove_answered(&p, v["removed"] == true);
                    }
                }),
            )
        }
        Op::SendQueue { chat, pid } => {
            let Some(id) = id_of(chat) else { return true };
            let request = json!({"sessionId": id, "prompt": [{"type": "text", "text": format!("o {pid}")}],
                                 "_meta": {"acpmux": {"promptId": pid, "steer": false, "resend": false}}});
            (
                client.call("_acpmux/send_queue", json!({"request": request})),
                then(move |m: &mut Model, v: &Value| {
                    if let Some(d) = v["deliveryId"].as_str() {
                        m.deliveries.push((d.to_owned(), step));
                    }
                }),
            )
        }
        Op::WatchAdd { to, watched, tag } => {
            let (Some(to_id), Some(watched_id)) = (id_of(to), id_of(watched)) else { return true };
            let (to, tag) = (*to, *tag);
            model.lock().unwrap().watches.insert(tag, WatchModel { to, ..Default::default() });
            (
                client.call(
                    "_acpmux/watch_add",
                    json!({"to": to_id, "sessions": [watched_id], "once": true}),
                ),
                then(move |m: &mut Model, v: &Value| {
                    if let Some(w) = m.watches.get_mut(&tag) {
                        w.id = v["id"].as_str().map(str::to_owned);
                    }
                }),
            )
        }
        Op::WatchRm { tag } => {
            let Some(wid) = model.lock().unwrap().watches.get(tag).and_then(|w| w.id.clone())
            else {
                return true;
            };
            let tag = *tag;
            if let Some(w) = model.lock().unwrap().watches.get_mut(&tag) {
                w.maybe_removed = true;
            }
            (
                client.call("_acpmux/watch_rm", json!({"id": wid})),
                then(move |m: &mut Model, _v: &Value| {
                    if let Some(w) = m.watches.get_mut(&tag) {
                        w.removed = true;
                    }
                }),
            )
        }
        Op::PermissionAnswer { chat } => {
            let Some(id) = id_of(chat) else { return true };
            let info = match client.call("_acpmux/info", json!({"sessionId": id})) {
                Reply::Ok(v) => v,
                Reply::Dead => return finish(model, step, "dead", Some(cut_ms(model, sent))),
                Reply::Timeout => {
                    return finish(model, step, "timeout", Some(sent.elapsed().as_millis() as u64));
                }
                Reply::Err(_) => return finish(model, step, "error", None) | true,
            };
            let Some(pid) = info["pending"]
                .as_array()
                .and_then(|p| p.first())
                .and_then(|p| p["permissionId"].as_str())
                .map(str::to_owned)
            else {
                return finish(model, step, "nothing pending", None) | true;
            };
            let chat = *chat;
            // A reject: only the person's proof allows (`hub/person.rs`).
            let params = json!({"sessionId": id, "permissionId": pid, "optionId": "no"});
            let reply = client.call("_acpmux/permission_respond", params);
            if matches!(reply, Reply::Ok(_)) {
                let n = model.lock().unwrap().next_pid;
                arm(client, &id, Role::Ask, n);
            }
            (
                reply,
                then(move |m: &mut Model, _v: &Value| {
                    if let Some(c) = m.chats.get_mut(&chat) {
                        c.answered.insert(pid);
                    }
                }),
            )
        }
    };
    let latency = sent.elapsed().as_millis() as u64;
    match reply {
        Reply::Ok(v) => {
            let mut m = model.lock().unwrap();
            after(&mut m, &v);
            drop(m);
            // A new waiting chat starts its waiting turn.
            if let Op::NewChat { role, label } = &op
                && let Some(id) = v["sessionId"].as_str()
            {
                arm(client, id, *role, u64::from(*label));
            }
            finish(model, step, "ok", Some(latency))
        }
        Reply::Err(_) => finish(model, step, "error", Some(latency)),
        Reply::Dead => finish(model, step, "dead", Some(cut_ms(model, sent))),
        Reply::Timeout => finish(model, step, "timeout", Some(latency)),
    }
}

/// How long a request the kill cut waited while the daemon was up: from `sent` to the kill.
fn cut_ms(model: &Mutex<Model>, sent: Instant) -> u64 {
    // A kill before the request was sent (an earlier epoch's) did not cut it: the daemon went
    // away by itself, and the request waited until it learned that, now.
    match model.lock().unwrap().killed_at {
        Some(k) if k >= sent => k.duration_since(sent),
        _ => sent.elapsed(),
    }
    .as_millis() as u64
}

#[derive(Clone, Copy)]
enum Reg {
    Draft,
    Name,
    Mode,
}

fn ack_last(m: &mut Model, chat: u32, reg: Reg, seq: u64) {
    let Some(c) = m.chats.get_mut(&chat) else { return };
    let writes = match reg {
        Reg::Draft => &mut c.drafts,
        Reg::Name => &mut c.names,
        Reg::Mode => &mut c.modes,
    };
    if let Some(w) = writes.iter_mut().rev().find(|w| w.seq == seq) {
        w.acked = Some(Instant::now());
    }
}

/// What a request's answer changes in the model.
type After = Box<dyn FnOnce(&mut Model, &Value)>;

fn then(f: impl FnOnce(&mut Model, &Value) + 'static) -> After {
    Box::new(f)
}

/// Records the outcome of step `step`; false when the daemon is gone.
fn finish(model: &Mutex<Model>, step: usize, outcome: &'static str, latency: Option<u64>) -> bool {
    let mut m = model.lock().unwrap();
    if let Some(i) = m.issued.get_mut(step) {
        i.outcome = outcome;
        i.latency_ms = latency;
    }
    outcome != "dead"
}

#[path = "fuzz_crash_durable_run.rs"]
mod run;
