//! The app-server loop: JSON-RPC lines on stdin, answers and notifications on stdout, as
//! `codex app-server` speaks them (no `jsonrpc` field). Requests the bridge sends are answered at
//! once; `turn/start` plays a [`turn`] on its own thread; an approval's answer goes back to the
//! turn that asked it; `turn/interrupt` stops a turn between steps.
//!
//! On stdio there is one client and it gets every line. A shared server ([`Server::shared`], what
//! `--listen unix://PATH` runs, `listen.rs`) has one connection per chat, as Codex's has for
//! acpmux's pool: a request is answered on its own connection, a thread's turns, items and
//! approvals go to the connections subscribed to it (the one that started or resumed it), and
//! every connection is told when any thread starts, changes status or closes. A thread no
//! connection subscribes to is unloaded, and `thread/loaded/list` names the ones that are left.

use std::collections::{BTreeSet, HashMap};
use std::io::{BufRead, Write};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender, channel};
use std::sync::{Arc, Mutex, PoisonError};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use crate::config::Config;
use crate::content;
use crate::rng::Rng;
use crate::turn::{self, Builder, Shape, Step};

/// The model the mock lists. Named as a mock so nobody mistakes its usage for an account's.
pub const MODEL: &str = "gpt-5.5";
/// The version the mock answers as, everywhere Codex says its version.
pub const CLI_VERSION: &str = "0.162.1";

struct Thread {
    cwd: String,
    ephemeral: bool,
    turns: u64,
    cancel: Option<Arc<AtomicBool>>,
    /// The connections of a shared server that get this thread's lines.
    subs: BTreeSet<u64>,
}

impl Thread {
    fn new(cwd: String, ephemeral: bool) -> Self {
        Self { cwd, ephemeral, turns: 0, cancel: None, subs: BTreeSet::new() }
    }
}

/// The one client of a stdio server.
const STDIO: u64 = 0;

/// Everything shared between the reader and the turn threads.
pub struct Server<W: Write + Send + 'static> {
    /// Where each connection's lines go: [`STDIO`] alone, or a shared server's clients.
    outs: Mutex<HashMap<u64, Arc<Mutex<W>>>>,
    /// One server for many connections (`--listen`), not one client on stdio.
    shared: bool,
    cfg: Config,
    threads: Mutex<HashMap<String, Thread>>,
    asks: Arc<Mutex<HashMap<String, Sender<Value>>>>,
    next: AtomicU64,
    /// The turn threads: the server owns them and joins them when its input ends.
    turns: Mutex<Vec<JoinHandle<()>>>,
}

fn fmt_u64_stack(mut n: u64, buf: &mut [u8; 20]) -> &[u8] {
    let mut idx = buf.len();
    loop {
        idx -= 1;
        if let Some(slot) = buf.get_mut(idx) {
            *slot = b'0' + (n % 10) as u8;
        }
        n /= 10;
        if n == 0 {
            break;
        }
    }
    buf.get(idx..).unwrap_or(b"0")
}

/// A thread id shaped as Codex's (a UUID), made from the process and a counter.
fn thread_id(pid: u32, n: u64) -> String {
    let mut pid_buf = [0u8; 20];
    let mut n_buf = [0u8; 20];
    let mut rng = Rng::from_parts(&[
        b"thread:",
        fmt_u64_stack(u64::from(pid), &mut pid_buf),
        b":",
        fmt_u64_stack(n, &mut n_buf),
    ]);
    let (a, b) = (rng.next_u64(), rng.next_u64());
    // The same digits as slicing `{a:016x}{b:016x}` at 0..8, 8..12, 13..16, 17..20 and 20..32.
    format!(
        "{:08x}-{:04x}-7{:03x}-a{:03x}-{:012x}",
        a >> 32,
        (a >> 16) & 0xffff,
        a & 0xfff,
        (b >> 48) & 0xfff,
        b & 0xffff_ffff_ffff
    )
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

impl<W: Write + Send + 'static> Server<W> {
    pub fn new(out: W, cfg: Config) -> Arc<Self> {
        let server = Self::with(cfg, false);
        lock(&server.outs).insert(STDIO, Arc::new(Mutex::new(out)));
        server
    }

    /// A server with no client yet: each connection is [`Self::attach`]ed.
    pub fn shared(cfg: Config) -> Arc<Self> {
        Self::with(cfg, true)
    }

    fn with(cfg: Config, shared: bool) -> Arc<Self> {
        Arc::new(Self {
            outs: Mutex::new(HashMap::new()),
            shared,
            cfg,
            threads: Mutex::new(HashMap::new()),
            asks: Arc::new(Mutex::new(HashMap::new())),
            next: AtomicU64::new(1),
            turns: Mutex::new(Vec::new()),
        })
    }

    /// A new connection of a shared server, writing to `out`: its number.
    pub fn attach(&self, out: Arc<Mutex<W>>) -> u64 {
        let conn = self.next.fetch_add(1, Ordering::SeqCst);
        lock(&self.outs).insert(conn, out);
        conn
    }

    /// The connection `conn` went: it is subscribed to nothing from here on.
    pub fn detach(&self, conn: u64) {
        lock(&self.outs).remove(&conn);
        let closed = {
            let mut threads = lock(&self.threads);
            let ids: Vec<String> = threads
                .iter()
                .filter(|(_, t)| t.subs.contains(&conn))
                .map(|(id, _)| id.clone())
                .collect();
            ids.into_iter()
                .filter(|tid| Self::unsubscribe(&mut threads, tid, conn))
                .collect::<Vec<_>>()
        };
        for tid in closed {
            self.closed(&tid);
        }
    }

    /// Takes `conn` off `tid`. A thread left with no connection is unloaded, as Codex unloads
    /// one: at once when it is idle (true: tell the connections), or when its turn, stopped
    /// here, has ended ([`Self::complete`]).
    fn unsubscribe(threads: &mut HashMap<String, Thread>, tid: &str, conn: u64) -> bool {
        let Some(thread) = threads.get_mut(tid) else { return false };
        if !thread.subs.remove(&conn) || !thread.subs.is_empty() {
            return false;
        }
        match &thread.cancel {
            Some(cancel) => {
                cancel.store(true, Ordering::SeqCst);
                false
            }
            None => {
                threads.remove(tid);
                true
            }
        }
    }

    fn closed(&self, tid: &str) {
        self.broadcast(&json!({"method": "thread/closed", "params": {"threadId": tid}}));
    }

    fn write(&self, conn: u64, msg: &Value) {
        let Some(out) = lock(&self.outs).get(&conn).cloned() else { return };
        let mut out = lock(&out);
        // A closed stdout means the bridge went away; the reader sees EOF and ends the process.
        let _ = writeln!(out, "{msg}");
        let _ = out.flush();
    }

    /// A line about the thread `tid`: to the stdio client, or to the thread's subscribers.
    fn emit(&self, tid: &str, msg: &Value) {
        if !self.shared {
            return self.write(STDIO, msg);
        }
        let subs: Vec<u64> = lock(&self.threads)
            .get(tid)
            .map(|t| t.subs.iter().copied().collect())
            .unwrap_or_default();
        for conn in subs {
            self.write(conn, msg);
        }
    }

    /// A line every connection of a shared server gets; a stdio server says none of these.
    fn broadcast(&self, msg: &Value) {
        if !self.shared {
            return;
        }
        let mut conns: Vec<u64> = lock(&self.outs).keys().copied().collect();
        conns.sort_unstable();
        for conn in conns {
            self.write(conn, msg);
        }
    }

    fn status(&self, tid: &str, status: Value) {
        self.broadcast(
            &json!({"method": "thread/status/changed", "params": {"threadId": tid, "status": status}}),
        );
    }

    fn ok(&self, conn: u64, id: &Value, result: Value) {
        self.write(conn, &json!({"id": id, "result": result}));
    }

    fn fail(&self, conn: u64, id: &Value, code: i64, message: &str) {
        self.write(conn, &json!({"id": id, "error": {"code": code, "message": message}}));
    }

    /// Reads lines until EOF, then stops every turn still playing and joins its thread.
    pub fn serve(self: &Arc<Self>, input: impl BufRead) {
        for line in input.lines() {
            let Ok(line) = line else { break };
            let Ok(msg) = serde_json::from_str::<Value>(&line) else { continue };
            self.handle(&msg);
        }
        self.stop_turns();
    }

    /// Cancels every turn, ends the approvals they wait on, and joins their threads.
    pub fn stop_turns(&self) {
        for t in lock(&self.threads).values() {
            if let Some(cancel) = &t.cancel {
                cancel.store(true, Ordering::SeqCst);
            }
        }
        lock(&self.asks).clear();
        let turns = std::mem::take(&mut *lock(&self.turns));
        for turn in turns {
            let _ = turn.join();
        }
    }

    /// A line from the stdio client.
    pub fn handle(self: &Arc<Self>, msg: &Value) {
        self.handle_from(STDIO, msg);
    }

    /// A line from the connection `conn`.
    pub fn handle_from(self: &Arc<Self>, conn: u64, msg: &Value) {
        let method = msg.get("method").and_then(Value::as_str);
        let Some(id) = msg.get("id") else { return };
        let Some(method) = method else {
            // An answer to one of our approval requests.
            let key = id
                .as_u64()
                .map(|n| n.to_string())
                .or_else(|| id.as_str().map(str::to_owned))
                .unwrap_or_default();
            if let Some(tx) = lock(&self.asks).remove(&key) {
                let _ = tx.send(msg.get("result").cloned().unwrap_or(Value::Null));
            }
            return;
        };
        let p = msg.get("params").unwrap_or(&Value::Null);
        match method {
            "initialize" => self.ok(conn, id, json!({"userAgent": format!("codex_cli_rs/{CLI_VERSION}")})),
            "model/list" => self.ok(conn, id, json!({"data": [{
                "id": MODEL, "model": MODEL, "displayName": MODEL, "isDefault": true,
                "supportedReasoningEfforts": [{"reasoningEffort": "low"}, {"reasoningEffort": "medium"}, {"reasoningEffort": "high"}],
                "defaultReasoningEffort": "medium", "inputModalities": ["text"],
            }], "nextCursor": null})),
            "thread/start" | "thread/fork" => self.thread_start(conn, id, p),
            "thread/resume" => {
                let tid = p.get("threadId").and_then(Value::as_str).unwrap_or_default().to_owned();
                let cwd = p.get("cwd").and_then(Value::as_str).unwrap_or_default().to_owned();
                lock(&self.threads).entry(tid.clone()).or_insert_with(|| Thread::new(cwd.clone(), false)).subs.insert(conn);
                self.ok(conn, id, json!({"thread": {"id": tid, "cwd": cwd, "turns": []}, "model": MODEL, "reasoningEffort": "medium"}));
            }
            "turn/start" => self.turn_start(conn, id, p),
            "turn/interrupt" => {
                let tid = p.get("threadId").and_then(Value::as_str).unwrap_or_default();
                if let Some(c) = lock(&self.threads).get(tid).and_then(|t| t.cancel.clone()) {
                    c.store(true, Ordering::SeqCst);
                }
                self.ok(conn, id, json!({}));
            }
            "turn/steer" => {
                let turn = p.get("expectedTurnId").cloned().unwrap_or(Value::Null);
                self.ok(conn, id, json!({"turnId": turn}));
            }
            "thread/list" => self.ok(conn, id, json!({"data": [], "nextCursor": null})),
            "thread/goal/get" => self.ok(conn, id, json!({"goal": null})),
            "skills/list" => self.ok(conn, id, json!({"data": []})),
            "config/read" => self.ok(conn, id, json!({"config": {}, "origins": {}})),
            "account/rateLimits/read" => self.ok(conn, id, json!({"rateLimits": {
                "limitId": "codex", "primary": {"usedPercent": 0, "windowDurationMins": 300, "resetsAt": null},
                "secondary": null, "credits": null, "planType": null,
            }, "rateLimitsByLimitId": null})),
            "thread/unsubscribe" => {
                let tid = p.get("threadId").and_then(Value::as_str).unwrap_or_default();
                let closed = self.shared && Self::unsubscribe(&mut lock(&self.threads), tid, conn);
                self.ok(conn, id, json!({}));
                if closed {
                    self.closed(tid);
                }
            }
            "thread/loaded/list" if self.shared => {
                let mut loaded: Vec<String> = lock(&self.threads).keys().cloned().collect();
                loaded.sort();
                self.ok(conn, id, json!({"data": loaded, "nextCursor": null}));
            }
            "thread/name/set" | "thread/settings/update" | "account/login/start"
            | "thread/backgroundTerminals/terminate" => self.ok(conn, id, json!({})),
            _ => {
                eprintln!("cmux-mock-codex: {method} is not implemented");
                self.fail(conn, id, -32601, "Method not found");
            }
        }
    }

    fn thread_start(&self, conn: u64, id: &Value, p: &Value) {
        let n = self.next.fetch_add(1, Ordering::SeqCst);
        let tid = thread_id(std::process::id(), n);
        let cwd = p.get("cwd").and_then(Value::as_str).unwrap_or_default().to_owned();
        let ephemeral = p.get("ephemeral").and_then(Value::as_bool).unwrap_or(false);
        let mut thread = Thread::new(cwd.clone(), ephemeral);
        thread.subs.insert(conn);
        lock(&self.threads).insert(tid.clone(), thread);
        let thread =
            json!({"id": tid, "cwd": cwd, "turns": [], "path": null, "cliVersion": CLI_VERSION});
        self.ok(conn, id, json!({"thread": thread, "model": MODEL, "reasoningEffort": "medium"}));
        self.broadcast(&json!({"method": "thread/started", "params": {"thread": thread}}));
        self.status(&tid, json!({"type": "idle"}));
    }

    fn turn_start(self: &Arc<Self>, conn: u64, id: &Value, p: &Value) {
        let tid = p.get("threadId").and_then(Value::as_str).unwrap_or_default().to_owned();
        let mut text = String::new();
        if let Some(items) = p.get("input").and_then(Value::as_array) {
            for part in items.iter().filter_map(|i| i.get("text").and_then(Value::as_str)) {
                if !text.is_empty() {
                    text.push(' ');
                }
                text.push_str(part);
            }
        }
        let cancel = Arc::new(AtomicBool::new(false));
        let (n, cwd, ephemeral) = {
            let mut threads = lock(&self.threads);
            let t = threads.entry(tid.clone()).or_insert_with(|| Thread::new(String::new(), false));
            t.subs.insert(conn);
            t.turns += 1;
            t.cancel = Some(cancel.clone());
            (t.turns, t.cwd.clone(), t.ephemeral)
        };
        let turn_id = format!("{tid}-turn-{n}");
        self.ok(conn, id, json!({"turn": {"id": turn_id, "status": "inProgress", "items": []}}));
        self.status(&tid, json!({"type": "active", "activeFlags": []}));
        let me = Arc::clone(self);
        let started = std::thread::Builder::new()
            .name(format!("mock-turn-{n}"))
            .spawn(move || me.play(&tid, &turn_id, &cwd, &text, ephemeral, &cancel));
        let mut turns = lock(&self.turns);
        // Finished turns are joined as new ones start, so the list stays as long as the running ones.
        let (done, running): (Vec<_>, Vec<_>) =
            std::mem::take(&mut *turns).into_iter().partition(JoinHandle::is_finished);
        *turns = running;
        drop(turns);
        for turn in done {
            let _ = turn.join();
        }
        match started {
            Ok(handle) => lock(&self.turns).push(handle),
            Err(e) => eprintln!("cmux-mock-codex: could not start a turn: {e}"),
        }
    }

    fn play(
        &self,
        tid: &str,
        turn_id: &str,
        cwd: &str,
        text: &str,
        ephemeral: bool,
        cancel: &AtomicBool,
    ) {
        let started = Instant::now();
        let mut seed_buf = [0u8; 20];
        let mut rng = Rng::from_parts(&[
            fmt_u64_stack(self.cfg.seed, &mut seed_buf),
            b":",
            tid.as_bytes(),
            b":",
            turn_id.as_bytes(),
        ]);
        self.emit(tid, &json!({"method": "turn/started", "params": {"threadId": tid, "turn": {"id": turn_id, "status": "inProgress", "items": []}}}));
        if ephemeral {
            // The bridge's title thread: one short message is the title.
            let title = rng.pick(&content::TITLES);
            let item =
                json!({"type": "agentMessage", "id": format!("{turn_id}-title"), "text": title});
            self.emit(tid, &json!({"method": "item/completed", "params": {"threadId": tid, "turnId": turn_id, "item": item}}));
            return self.complete(tid, turn_id, "completed", None, started);
        }
        let shape = Shape::pick(&mut rng, text);
        // A chat whose folder is in the scratch folder edits its own files (paths as a project's);
        // any other gets a folder of its own there, so the person's files are never written.
        let scratch = if !cwd.is_empty() && Path::new(cwd).starts_with(&self.cfg.scratch) {
            std::path::PathBuf::from(cwd)
        } else {
            self.cfg.scratch.join(tid)
        };
        let scratch = scratch.to_string_lossy();
        let mut b = Builder::new(tid, turn_id, cwd, &scratch, rng.clone());
        let (steps, fails) = b.build(&shape);
        let outcome = self.run(tid, &steps, cancel);
        let status = match outcome {
            Run::Interrupted => "interrupted",
            Run::Done if fails => "failed",
            Run::Done => "completed",
        };
        let error = (status == "failed").then(|| turn::failure(&mut rng));
        self.complete(tid, turn_id, status, error, started);
    }

    fn complete(
        &self,
        tid: &str,
        turn_id: &str,
        status: &str,
        error: Option<Value>,
        started: Instant,
    ) {
        if let Some(t) = lock(&self.threads).get_mut(tid) {
            t.cancel = None;
        }
        let mut turn = json!({"id": turn_id, "status": status, "items": [], "durationMs": started.elapsed().as_millis() as u64});
        if let (Some(e), Some(fields)) = (error, turn.as_object_mut()) {
            fields.insert("error".to_owned(), e);
        }
        self.emit(
            tid,
            &json!({"method": "turn/completed", "params": {"threadId": tid, "turn": turn}}),
        );
        if !self.shared {
            return;
        }
        self.status(tid, json!({"type": "idle"}));
        // Every connection left during the turn: the thread is unloaded now that it has ended.
        let unloaded = {
            let mut threads = lock(&self.threads);
            let left = threads.get(tid).is_some_and(|t| t.subs.is_empty() && t.cancel.is_none());
            left && threads.remove(tid).is_some()
        };
        if unloaded {
            self.closed(tid);
        }
    }

    fn run(&self, tid: &str, steps: &[Step], cancel: &AtomicBool) -> Run {
        for step in steps {
            if cancel.load(Ordering::SeqCst) {
                return Run::Interrupted;
            }
            match step {
                Step::Emit(v) => self.emit(tid, v),
                Step::Wait(ms) => {
                    if self.sleep(*ms, cancel) {
                        return Run::Interrupted;
                    }
                }
                Step::WriteFile { path, text } => write_scratch(Path::new(path), text),
                Step::Ask { method, params, on_accept, on_decline } => {
                    let n = self.next.fetch_add(1, Ordering::SeqCst);
                    // A number, as Codex numbers its requests.
                    let ask = n.to_string();
                    let (tx, rx) = channel();
                    lock(&self.asks).insert(ask.clone(), tx);
                    self.emit(tid, &json!({"id": n, "method": method, "params": params}));
                    let Some(answer) = self.wait_answer(&ask, &rx, cancel) else {
                        // Withdrawn unanswered (an interrupt or the approval timeout): say so, as
                        // Codex does, or the client keeps the approval open and the chat waits on
                        // it after its turn ended.
                        self.emit(
                            tid,
                            &json!({"method": "serverRequest/resolved", "params": {
                                "threadId": params.get("threadId").cloned().unwrap_or(Value::Null),
                                "requestId": n,
                            }}),
                        );
                        return Run::Interrupted;
                    };
                    let decision =
                        answer.get("decision").and_then(Value::as_str).unwrap_or("decline");
                    let then = if matches!(decision, "accept" | "acceptForSession") {
                        on_accept
                    } else {
                        on_decline
                    };
                    if let Run::Interrupted = self.run(tid, then, cancel) {
                        return Run::Interrupted;
                    }
                }
            }
        }
        Run::Done
    }

    /// The client's answer, or None when the turn was interrupted (or the approval timed out,
    /// `CMUX_MOCK_CODEX_APPROVAL_TIMEOUT_S`) first.
    fn wait_answer(&self, ask: &str, rx: &Receiver<Value>, cancel: &AtomicBool) -> Option<Value> {
        let deadline = self.cfg.approval_timeout.map(|t| Instant::now() + t);
        loop {
            match rx.recv_timeout(Duration::from_millis(100)) {
                Ok(v) => return Some(v),
                Err(RecvTimeoutError::Disconnected) => return None,
                Err(RecvTimeoutError::Timeout) => {}
            }
            if cancel.load(Ordering::SeqCst) || deadline.is_some_and(|d| Instant::now() >= d) {
                lock(&self.asks).remove(ask);
                return None;
            }
        }
    }

    /// Sleeps `ms` scaled by the speed knob; true when interrupted.
    fn sleep(&self, ms: u64, cancel: &AtomicBool) -> bool {
        let total = Duration::from_secs_f64(ms as f64 / 1000.0 / self.cfg.speed);
        let end = Instant::now() + total;
        while Instant::now() < end {
            if cancel.load(Ordering::SeqCst) {
                return true;
            }
            std::thread::sleep((end - Instant::now()).min(Duration::from_millis(50)));
        }
        false
    }
}

enum Run {
    Done,
    Interrupted,
}

/// Writes a scratch file's before text (the translator reads it to draw the diff). Only under the
/// scratch folder; a failure only costs the diff its before text.
fn write_scratch(path: &Path, text: &str) {
    if let Some(dir) = path.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    let _ = std::fs::write(path, text);
}
