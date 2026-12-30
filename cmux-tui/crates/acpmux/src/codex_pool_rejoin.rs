//! What a relay keeps of its chat so that a new server takes the chat over when the shared one
//! ends (Leo, 2026-12-05: "if the shared server crashes does it really crash tho? and cant we
//! simply have good lifecycles?").
//!
//! A thread's state is its rollout file, so a restarted server resumes every thread of the chat
//! (`thread/resume` with the params the chat opened it with, its env included), and the chat's
//! next turn sends the thread's turn settings (approval, sandbox, model) again, which the old
//! server kept and the new one does not have. An idle chat notices nothing.
//!
//! A turn the server's end cut short is retried once on the new server when it had not yet run
//! a tool or written an answer (only the prompt and reasoning had started): the chat keeps its
//! turn id, as the retried turn's id is changed back to it on every line. Otherwise, or when the
//! retry fails too, the chat gets the turn's end as failed with [`INTERRUPTED`], never a hang.
//! Any other unanswered request of the chat gets an error, except `thread/resume`, which is sent
//! again.
//!
//! A resume refused (`active writer`) while the relay knows the thread's turn still runs (a chat
//! woken during its own busy turn) waits for that turn's `turn/completed` and is sent once then,
//! never on [`BUSY_EVERY`]'s clock: a timed retry fired into the running turn, was refused again
//! and, past [`BUSY_WAIT`], reached the chat as an error while the turn was fine. The clock is
//! left only for a writer the relay cannot see end (another server before it unloads the thread).

use super::{OWN_ID, with_thread_env};
use cmux_tui_util::sort::SliceSortErased as _;
use serde_json::{Map, Value, json};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::time::{Duration, Instant};

/// How long a resume refused because another server still holds the thread (`already has an
/// active writer`: the chat's last server, before it unloads the thread) is sent again: past
/// Codex's default unload delay (60 s).
pub const BUSY_WAIT: Duration = Duration::from_secs(90);
/// How often it is sent again.
pub const BUSY_EVERY: Duration = Duration::from_millis(250);

/// What the chat is told of a turn the server's end cut short.
pub const INTERRUPTED: &str = "The shared Codex app-server ended during this turn and was \
     restarted; the turn had already run a tool or answered, so it was not run again. Send the \
     prompt again to continue.";

/// What the chat is told of another request the server's end left unanswered.
// retry-prompt-ok: trying again re-sends the turn to the model (a paid request), so the person chooses
pub const UNANSWERED: &str = "The shared Codex app-server ended before answering; try again.";

/// The params of a thread's opening request that its resume on a new server sends again.
const RESUME_KEYS: &[&str] = &[
    "cwd",
    "model",
    "modelProvider",
    "approvalPolicy",
    "sandbox",
    "config",
    "baseInstructions",
    "developerInstructions",
    "personality",
    "serviceTier",
];

/// The params of a `turn/start` the server keeps for the thread's later turns.
const TURN_KEYS: &[&str] = &[
    "approvalPolicy",
    "sandboxPolicy",
    "model",
    "effort",
    "summary",
    "serviceTier",
    "cwd",
    "personality",
    "collaborationMode",
];

/// The items a turn may have started and still be run again: nothing the chat acted on.
fn harmless(item_type: &str) -> bool {
    matches!(item_type, "userMessage" | "reasoning" | "hookPrompt")
}

#[derive(Debug)]
struct Turn {
    /// The chat's `turn/start`, as it went to the server.
    request: Value,
    /// The turn's id as the chat knows it, once the server answered.
    turn: Option<String>,
    /// Whether anything but the prompt and reasoning started.
    progressed: bool,
    retried: bool,
}

/// A chat's state that outlives one server.
#[derive(Debug, Default)]
pub struct Rejoin {
    /// The chat's unanswered requests, by id.
    requests: HashMap<String, Value>,
    /// Each thread's opening params (`thread/start`, `thread/resume`, `thread/fork`).
    opened: HashMap<String, Value>,
    /// Opening params by request id, until the answer names the thread.
    opening: HashMap<String, Value>,
    /// Each thread's latest turn settings.
    settings: HashMap<String, Map<String, Value>>,
    /// Threads whose next `turn/start` sends their settings again (they are on a new server).
    resend: HashSet<String>,
    /// The running turn of each thread.
    turns: HashMap<String, Turn>,
    /// A retried turn's id on the new server, to the chat's.
    alias: HashMap<String, String>,
    /// The relay's retry requests, to their thread.
    retries: HashMap<String, String>,
    next: u64,
    /// Resumes to send again, when.
    busy: Vec<(Instant, Value)>,
    /// When each refused resume was first refused.
    busy_since: HashMap<String, Instant>,
    /// Refused resumes held until their thread's running turn ends, by thread.
    after_turn: HashMap<String, Vec<Value>>,
    /// Threads with a turn the server said started (`turn/started`) and has not ended.
    started: HashSet<String>,
    /// How many turns were retried and how many failed, over the relay's life.
    pub retried: u64,
    pub failed: u64,
}

fn put_missing(msg: &mut Value, settings: Option<&Map<String, Value>>) {
    let (Some(settings), Some(params)) =
        (settings, msg.get_mut("params").and_then(Value::as_object_mut))
    else {
        return;
    };
    for (k, v) in settings {
        params.entry(k.clone()).or_insert_with(|| v.clone());
    }
}

impl Rejoin {
    /// A request of the chat, as it goes to the server (with the thread env already set).
    pub fn from_client(&mut self, msg: &mut Value) {
        let Some(id) = msg.get("id").cloned() else { return };
        // An answer to the server's request (an approval) carries no method.
        let Some(method) = msg.get("method").and_then(Value::as_str).map(str::to_owned) else {
            return;
        };
        let key = id.to_string();
        match method.as_str() {
            "thread/start" | "thread/resume" | "thread/fork" => {
                let params = msg.get("params").cloned().unwrap_or(Value::Null);
                self.opening.insert(key.clone(), params);
            }
            "turn/start" => {
                if let Some(tid) = msg.pointer("/params/threadId").and_then(Value::as_str) {
                    let tid = tid.to_owned();
                    let settings = self.settings.entry(tid.clone()).or_default();
                    for k in TURN_KEYS {
                        if let Some(v) = msg.pointer(&format!("/params/{k}")) {
                            settings.insert((*k).to_owned(), v.clone());
                        }
                    }
                    if self.resend.remove(&tid) {
                        put_missing(msg, self.settings.get(&tid));
                    }
                    self.turns.insert(
                        tid,
                        Turn {
                            request: msg.clone(),
                            turn: None,
                            progressed: false,
                            retried: false,
                        },
                    );
                }
            }
            _ => {}
        }
        self.requests.insert(key, msg.clone());
    }

    /// A line from the server, before the [`super::Filter`]. False when it was the relay's own
    /// and goes no further; `chat` gets lines the chat is told besides.
    pub fn from_server(&mut self, msg: &mut Value, chat: &mut Vec<Value>) -> bool {
        if msg.get("method").is_none() {
            let Some(id) = msg.get("id") else { return true };
            if let Some(tid) = id.as_str().and_then(|own| self.retries.remove(own)) {
                match msg.pointer("/result/turn/id").and_then(Value::as_str) {
                    Some(new) => {
                        if let Some(old) = self.turns.get(&tid).and_then(|t| t.turn.clone()) {
                            self.alias.insert(new.to_owned(), old);
                        }
                    }
                    None => chat.extend(self.fail(&tid)),
                }
                return false;
            }
            let key = id.to_string();
            let Some(request) = self.requests.remove(&key) else { return true };
            let writer_busy = msg
                .pointer("/error/message")
                .and_then(Value::as_str)
                .is_some_and(|m| m.contains("active writer"));
            if writer_busy && request.get("method").and_then(Value::as_str) == Some("thread/resume")
            {
                // The writer is the thread's own running turn: wait for its end, not a clock.
                if let Some(tid) = thread_of(&request).filter(|t| self.turn_runs(t)) {
                    self.busy_since.remove(&key);
                    self.hold(tid, request.clone());
                    self.requests.insert(key, request);
                    return false;
                }
                let now = Instant::now();
                let first = *self.busy_since.entry(key.clone()).or_insert(now);
                if now.duration_since(first) < BUSY_WAIT {
                    self.busy.push((now + BUSY_EVERY, request.clone()));
                    self.requests.insert(key, request);
                    return false;
                }
            }
            self.busy_since.remove(&key);
            if request.get("method").and_then(Value::as_str) == Some("turn/start")
                && let Some(tid) = request.pointer("/params/threadId").and_then(Value::as_str)
                && self.turns.get(tid).is_some_and(|t| t.request.get("id") == Some(id))
            {
                match msg.pointer("/result/turn/id").and_then(Value::as_str) {
                    Some(turn) => {
                        if let Some(t) = self.turns.get_mut(tid) {
                            t.turn = Some(turn.to_owned());
                        }
                    }
                    None => {
                        self.turns.remove(tid);
                    }
                }
            }
            if let Some(params) = self.opening.remove(&key)
                && let Some(tid) = msg.pointer("/result/thread/id").and_then(Value::as_str)
            {
                self.opened.insert(tid.to_owned(), params);
            }
            return true;
        }
        let method = msg.get("method").and_then(Value::as_str).unwrap_or_default().to_owned();
        let Some(params) = msg.get_mut("params").and_then(Value::as_object_mut) else {
            return true;
        };
        if !self.alias.is_empty() {
            if let Some(Value::String(t)) = params.get_mut("turnId")
                && let Some(old) = self.alias.get(t.as_str())
            {
                *t = old.clone();
            }
            if let Some(Value::String(t)) = params.get_mut("turn").and_then(|t| t.get_mut("id"))
                && let Some(old) = self.alias.get(t.as_str())
            {
                *t = old.clone();
            }
        }
        let Some(tid) = params.get("threadId").and_then(Value::as_str).map(str::to_owned) else {
            return true;
        };
        match method.as_str() {
            "item/started" => {
                let kind = params.get("item").and_then(|i| i.get("type")).and_then(Value::as_str);
                if let Some(turn) = self.turns.get_mut(&tid)
                    && !kind.is_some_and(harmless)
                {
                    turn.progressed = true;
                }
            }
            "turn/started" => {
                self.started.insert(tid);
            }
            "turn/completed" => {
                if let Some(done) = self.turns.remove(&tid)
                    && let Some(id) = done.turn
                {
                    self.alias.retain(|_, old| *old != id);
                }
                self.started.remove(&tid);
                self.release(&tid);
            }
            _ => {}
        }
        true
    }

    /// When the next refused resume is due again.
    pub fn next_due(&self) -> Option<Instant> {
        self.busy.iter().map(|(at, _)| *at).min()
    }

    /// The refused resumes due by `now`, to send again. One whose thread's turn started since it
    /// was refused is held for that turn's end instead of being sent into it.
    pub fn due(&mut self, now: Instant) -> Vec<Value> {
        let (due, later): (Vec<_>, Vec<_>) =
            std::mem::take(&mut self.busy).into_iter().partition(|(at, _)| *at <= now);
        self.busy = later;
        let mut send = Vec::new();
        for (_, msg) in due {
            match thread_of(&msg).filter(|t| self.turn_runs(t)) {
                Some(tid) => {
                    if let Some(id) = msg.get("id") {
                        self.busy_since.remove(&id.to_string());
                    }
                    self.hold(tid, msg);
                }
                None => send.push(msg),
            }
        }
        send
    }

    /// Whether the relay knows a turn of thread `tid` still runs on the server.
    fn turn_runs(&self, tid: &str) -> bool {
        self.turns.contains_key(tid) || self.started.contains(tid)
    }

    /// Holds a refused resume of `tid` until its turn ends; a resend of one already held is
    /// the same request, kept once.
    fn hold(&mut self, tid: String, msg: Value) {
        let held = self.after_turn.entry(tid).or_default();
        if !held.iter().any(|h| h.get("id") == msg.get("id")) {
            held.push(msg);
        }
    }

    /// Thread `tid`'s turn ended: its held resumes are due now, once.
    fn release(&mut self, tid: &str) {
        if let Some(held) = self.after_turn.remove(tid) {
            let now = Instant::now();
            self.busy.extend(held.into_iter().map(|msg| (now, msg)));
        }
    }

    /// The chat's thread `tid` ends its running turn as failed.
    fn fail(&mut self, tid: &str) -> Vec<Value> {
        let Some(turn) = self.turns.remove(tid) else { return Vec::new() };
        self.started.remove(tid);
        self.release(tid);
        self.failed += 1;
        let error = json!({"message": INTERRUPTED});
        match turn.turn {
            Some(id) => vec![json!({"jsonrpc": "2.0", "method": "turn/completed", "params": {
                "threadId": tid,
                "turn": {"id": id, "items": [], "status": "failed", "error": error}}})],
            None => {
                let id = turn.request.get("id").cloned().unwrap_or(Value::Null);
                self.requests.remove(&id.to_string());
                vec![json!({"jsonrpc": "2.0", "id": id,
                            "error": {"code": -32603, "message": INTERRUPTED}})]
            }
        }
    }

    /// The resumes of the chat's `threads` on a new server, with the relay's own ids.
    pub fn resumes(
        &self,
        threads: &HashSet<String>,
        thread_env: &BTreeMap<String, String>,
    ) -> Vec<Value> {
        let mut ids: Vec<&String> = threads.iter().collect();
        ids.sort();
        ids.into_iter()
            .enumerate()
            .map(|(i, tid)| {
                let mut params = Map::new();
                if let Some(Value::Object(opened)) = self.opened.get(tid) {
                    for k in RESUME_KEYS {
                        if let Some(v) = opened.get(*k) {
                            params.insert((*k).to_owned(), v.clone());
                        }
                    }
                }
                if let Some(v) = self.settings.get(tid).and_then(|s| s.get("approvalPolicy")) {
                    params.insert("approvalPolicy".into(), v.clone());
                }
                params.insert("threadId".into(), Value::String(tid.clone()));
                // The relay consumes this response; the chat already has its history.
                // Hydrate the native runtime without serializing the full UI transcript.
                params.insert("excludeTurns".into(), Value::Bool(true));
                let mut msg = json!({"jsonrpc": "2.0", "id": format!("{OWN_ID}rejoin.{i}"),
                                     "method": "thread/resume", "params": params});
                with_thread_env(&mut msg, thread_env);
                msg
            })
            .collect()
    }

    /// The server ended. With `joined` (a new one has the chat's threads), the lines to send
    /// it; and the lines the chat is told now. The ids of the chat's requests answered with an
    /// error are in the second list's `id`s.
    pub fn server_ended(&mut self, joined: bool) -> (Vec<Value>, Vec<Value>) {
        let mut server = Vec::new();
        let mut chat = Vec::new();
        self.alias.clear();
        self.retries.clear();
        self.busy.clear();
        self.busy_since.clear();
        // Held resumes are still the chat's unanswered requests: sent again below.
        self.after_turn.clear();
        self.started.clear();
        self.resend = self.settings.keys().cloned().collect();
        let mut again: HashSet<String> = HashSet::new();
        let mut running: Vec<String> = self.turns.keys().cloned().collect();
        running.sort();
        for tid in running {
            let Some(turn) = self.turns.get_mut(&tid) else { continue };
            if !joined || turn.progressed || turn.retried {
                chat.extend(self.fail(&tid));
                continue;
            }
            turn.retried = true;
            self.retried += 1;
            let mut request = turn.request.clone();
            put_missing(&mut request, self.settings.get(&tid));
            self.resend.remove(&tid);
            match &turn.turn {
                None => {
                    // Unanswered: sent again with the chat's own id.
                    again.insert(request.get("id").map(Value::to_string).unwrap_or_default());
                }
                Some(_) => {
                    self.next += 1;
                    let own = format!("{OWN_ID}retry.{}", self.next);
                    if let Some(fields) = request.as_object_mut() {
                        fields.insert("id".into(), Value::String(own.clone()));
                    }
                    self.retries.insert(own, tid.clone());
                }
            }
            server.push(request);
        }
        let mut left: Vec<(String, Value)> = self.requests.drain().collect();
        left.sort_by_erased(|a, b| a.0.cmp(&b.0));
        for (key, request) in left {
            let method = request.get("method").and_then(Value::as_str).unwrap_or_default();
            if again.contains(&key) {
                self.requests.insert(key, request);
            } else if joined && method == "thread/resume" {
                server.push(request.clone());
                self.requests.insert(key, request);
            } else {
                self.opening.remove(&key);
                chat.push(json!({"jsonrpc": "2.0", "id": request.get("id").cloned().unwrap_or(Value::Null),
                                 "error": {"code": -32603, "message": UNANSWERED}}));
            }
        }
        (server, chat)
    }
}

/// The thread a request names.
fn thread_of(msg: &Value) -> Option<String> {
    msg.pointer("/params/threadId").and_then(Value::as_str).map(str::to_owned)
}
