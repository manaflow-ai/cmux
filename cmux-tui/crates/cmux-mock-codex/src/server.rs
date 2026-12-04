//! The app-server loop: JSON-RPC lines on stdin, answers and notifications on stdout, as
//! `codex app-server` speaks them (no `jsonrpc` field). Requests the bridge sends are answered at
//! once; `turn/start` plays a [`turn`] on its own thread; an approval's answer goes back to the
//! turn that asked it; `turn/interrupt` stops a turn between steps.

use std::collections::HashMap;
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
pub const MODEL: &str = "gpt-5.5-codex-mock";

struct Thread {
    cwd: String,
    ephemeral: bool,
    turns: u64,
    cancel: Option<Arc<AtomicBool>>,
}

/// Everything shared between the reader and the turn threads.
pub struct Server<W: Write + Send + 'static> {
    out: Arc<Mutex<W>>,
    cfg: Config,
    threads: Mutex<HashMap<String, Thread>>,
    asks: Arc<Mutex<HashMap<String, Sender<Value>>>>,
    next: AtomicU64,
    /// The turn threads: the server owns them and joins them when its input ends.
    turns: Mutex<Vec<JoinHandle<()>>>,
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

impl<W: Write + Send + 'static> Server<W> {
    pub fn new(out: W, cfg: Config) -> Arc<Self> {
        Arc::new(Self {
            out: Arc::new(Mutex::new(out)),
            cfg,
            threads: Mutex::new(HashMap::new()),
            asks: Arc::new(Mutex::new(HashMap::new())),
            next: AtomicU64::new(1),
            turns: Mutex::new(Vec::new()),
        })
    }

    fn write(&self, msg: &Value) {
        let mut out = lock(&self.out);
        // A closed stdout means the bridge went away; the reader sees EOF and ends the process.
        let _ = writeln!(out, "{msg}");
        let _ = out.flush();
    }

    fn ok(&self, id: &Value, result: Value) {
        self.write(&json!({"id": id, "result": result}));
    }

    fn fail(&self, id: &Value, code: i64, message: &str) {
        self.write(&json!({"id": id, "error": {"code": code, "message": message}}));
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

    pub fn handle(self: &Arc<Self>, msg: &Value) {
        let method = msg.get("method").and_then(Value::as_str);
        let Some(id) = msg.get("id") else { return };
        let Some(method) = method else {
            // An answer to one of our approval requests.
            let key = id.as_str().unwrap_or_default().to_owned();
            if let Some(tx) = lock(&self.asks).remove(&key) {
                let _ = tx.send(msg.get("result").cloned().unwrap_or(Value::Null));
            }
            return;
        };
        let p = msg.get("params").cloned().unwrap_or(Value::Null);
        match method {
            "initialize" => self.ok(id, json!({"userAgent": format!("cmux-mock-codex/{} (mock; no model)", env!("CARGO_PKG_VERSION"))})),
            "model/list" => self.ok(id, json!({"data": [{
                "id": MODEL, "model": MODEL, "displayName": "GPT-5.5 Codex (mock)", "isDefault": true,
                "supportedReasoningEfforts": [{"reasoningEffort": "low"}, {"reasoningEffort": "medium"}, {"reasoningEffort": "high"}],
                "defaultReasoningEffort": "medium", "inputModalities": ["text"],
            }], "nextCursor": null})),
            "thread/start" | "thread/fork" => self.thread_start(id, &p),
            "thread/resume" => {
                let tid = p.get("threadId").and_then(Value::as_str).unwrap_or("mock-thread").to_owned();
                let cwd = p.get("cwd").and_then(Value::as_str).unwrap_or_default().to_owned();
                lock(&self.threads).entry(tid.clone()).or_insert(Thread { cwd: cwd.clone(), ephemeral: false, turns: 0, cancel: None });
                self.ok(id, json!({"thread": {"id": tid, "cwd": cwd, "turns": []}, "model": MODEL, "reasoningEffort": "medium"}));
            }
            "turn/start" => self.turn_start(id, &p),
            "turn/interrupt" => {
                let tid = p.get("threadId").and_then(Value::as_str).unwrap_or_default();
                if let Some(c) = lock(&self.threads).get(tid).and_then(|t| t.cancel.clone()) {
                    c.store(true, Ordering::SeqCst);
                }
                self.ok(id, json!({}));
            }
            "turn/steer" => {
                let turn = p.get("expectedTurnId").cloned().unwrap_or(Value::Null);
                self.ok(id, json!({"turnId": turn}));
            }
            "thread/list" => self.ok(id, json!({"data": [], "nextCursor": null})),
            "thread/goal/get" => self.ok(id, json!({"goal": null})),
            "skills/list" => self.ok(id, json!({"data": []})),
            "config/read" => self.ok(id, json!({"config": {}, "origins": {}})),
            "account/rateLimits/read" => self.ok(id, json!({"rateLimits": {
                "limitId": "mock", "primary": {"usedPercent": 0, "windowDurationMins": 300, "resetsAt": null},
                "secondary": null, "credits": null, "planType": null,
            }, "rateLimitsByLimitId": null})),
            "thread/name/set" | "thread/settings/update" | "thread/unsubscribe" | "account/login/start"
            | "thread/backgroundTerminals/terminate" => self.ok(id, json!({})),
            _ => self.fail(id, -32601, &format!("{method} is not implemented by cmux-mock-codex")),
        }
    }

    fn thread_start(&self, id: &Value, p: &Value) {
        let n = self.next.fetch_add(1, Ordering::SeqCst);
        let tid = format!("mock-{}-{n}", std::process::id());
        let cwd = p.get("cwd").and_then(Value::as_str).unwrap_or_default().to_owned();
        let ephemeral = p.get("ephemeral").and_then(Value::as_bool).unwrap_or(false);
        lock(&self.threads)
            .insert(tid.clone(), Thread { cwd: cwd.clone(), ephemeral, turns: 0, cancel: None });
        self.ok(
            id,
            json!({
                "thread": {"id": tid, "cwd": cwd, "turns": [], "path": null, "cliVersion": "mock"},
                "model": MODEL, "reasoningEffort": "medium",
            }),
        );
    }

    fn turn_start(self: &Arc<Self>, id: &Value, p: &Value) {
        let tid = p.get("threadId").and_then(Value::as_str).unwrap_or_default().to_owned();
        let text: String = p
            .get("input")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(|i| i.get("text").and_then(Value::as_str))
            .collect::<Vec<_>>()
            .join(" ");
        let cancel = Arc::new(AtomicBool::new(false));
        let (n, cwd, ephemeral) = {
            let mut threads = lock(&self.threads);
            let t = threads.entry(tid.clone()).or_insert(Thread {
                cwd: String::new(),
                ephemeral: false,
                turns: 0,
                cancel: None,
            });
            t.turns += 1;
            t.cancel = Some(cancel.clone());
            (t.turns, t.cwd.clone(), t.ephemeral)
        };
        let turn_id = format!("{tid}-turn-{n}");
        self.ok(id, json!({"turn": {"id": turn_id, "status": "inProgress", "items": []}}));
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
        let mut rng = Rng::from_text(&format!("{}:{tid}:{turn_id}", self.cfg.seed));
        self.write(&json!({"method": "turn/started", "params": {"threadId": tid, "turn": {"id": turn_id, "status": "inProgress", "items": []}}}));
        if ephemeral {
            // The bridge's title thread: one short message is the title.
            let title = *rng.pick(&content::TITLES);
            let item =
                json!({"type": "agentMessage", "id": format!("{turn_id}-title"), "text": title});
            self.write(&json!({"method": "item/completed", "params": {"threadId": tid, "turnId": turn_id, "item": item}}));
            return self.complete(tid, turn_id, "completed", None, started);
        }
        let shape = Shape::pick(&mut rng, text);
        let scratch = self.cfg.scratch.join(tid);
        let scratch = scratch.to_string_lossy();
        let mut b = Builder::new(tid, turn_id, cwd, &scratch, rng.clone());
        let (steps, fails) = b.build(&shape);
        let outcome = self.run(&steps, cancel);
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
        if let Some(e) = error {
            turn["error"] = e;
        }
        self.write(&json!({"method": "turn/completed", "params": {"threadId": tid, "turn": turn}}));
    }

    fn run(&self, steps: &[Step], cancel: &AtomicBool) -> Run {
        for step in steps {
            if cancel.load(Ordering::SeqCst) {
                return Run::Interrupted;
            }
            match step {
                Step::Emit(v) => self.write(v),
                Step::Wait(ms) => {
                    if self.sleep(*ms, cancel) {
                        return Run::Interrupted;
                    }
                }
                Step::WriteFile { path, text } => write_scratch(Path::new(path), text),
                Step::Ask { method, params, on_accept, on_decline } => {
                    let n = self.next.fetch_add(1, Ordering::SeqCst);
                    let ask = format!("mock-ask-{n}");
                    let (tx, rx) = channel();
                    lock(&self.asks).insert(ask.clone(), tx);
                    self.write(&json!({"id": ask, "method": method, "params": params}));
                    let Some(answer) = self.wait_answer(&ask, &rx, cancel) else {
                        return Run::Interrupted;
                    };
                    let decision =
                        answer.get("decision").and_then(Value::as_str).unwrap_or("decline");
                    let then = if matches!(decision, "accept" | "acceptForSession") {
                        on_accept
                    } else {
                        on_decline
                    };
                    if let Run::Interrupted = self.run(then, cancel) {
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
