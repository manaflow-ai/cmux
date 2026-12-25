//! Ending what one chat still does in a Codex app-server that other chats may share
//! (`codex_pool.rs`): the hub's two requests before it ends such a chat's agent for good.
//!
//! The chat's link to a shared server ends with its agent, the server does not, and a turn that
//! runs there goes on without the link. So the turn is ended by itself, then the commands it
//! left open, by the chat's own thread ids.
//!
//! A shared server tells every connection when any thread starts or changes (`codex_pool.rs`,
//! "Isolation"), and answers a read about any thread. So a thread is this chat's only when this
//! link asked Codex to start, resume or fork it, or when a thread of this chat spawned it as a
//! subagent. Nothing else a line names is, whatever the relay in front let through.
//!
//! - [`END_TURNS`]: `turn/interrupt` for every turn of the chat's threads (its subagents'
//!   too). Answered once each of them has said `turn/completed`; a turn that starts meanwhile is
//!   interrupted as well.
//! - [`END_TERMINALS`]: `thread/backgroundTerminals/clean` for every thread of the chat. An
//!   interrupted turn's command runs on in Codex's own terminal until then (seen with 0.180).
//!
//! Neither says "ended" for what it could not end: a refusal of Codex's is the request's error.
//! The hub bounds each (`hub/shared_work_end.rs`); no clock is read here.

use cmux_codex_acp::Out;
use cmux_json::JsonGet as _;
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};

/// The hub's request that every turn of this chat ends.
pub const END_TURNS: &str = "acpmux/codex/end_turns";
/// The hub's request that every command of this chat's threads ends.
pub const END_TERMINALS: &str = "acpmux/codex/end_terminals";

/// The prefix of this file's own request ids to the app-server; the translator's are numbers.
const ID_PREFIX: &str = "acpmux-end-work-";

/// The requests of this link whose answer names a thread that is then the chat's.
fn opens_a_thread(method: &str) -> bool {
    matches!(method, "thread/start" | "thread/resume" | "thread/fork")
}

/// The turn that runs in an answer's thread.
fn running_turn(raw: &Value) -> Option<&str> {
    let turns = raw.pointer("/result/thread/turns").and_then(Value::as_array)?;
    let running = |t: &&Value| t.get("status").and_then(Value::as_str) == Some("inProgress");
    turns.iter().find(running)?.get("id").and_then(Value::as_str)
}

fn refusal(error: &Value) -> String {
    error.get_nonempty_str("message").unwrap_or("Codex refused it").to_owned()
}

/// One of the hub's two requests, until its answer.
struct Asked {
    client: Value,
    /// Our request ids Codex has not answered yet, with the thread each names.
    open: BTreeMap<String, String>,
    /// The turns (thread, turn) that have not said they ended (`END_TURNS`).
    turns: BTreeSet<(String, String)>,
    /// How many turns or threads it named.
    named: usize,
    failed: Vec<String>,
    /// Why a subagent's turns could not be read: what it runs is then not known.
    unread: Vec<String>,
}

#[derive(Default)]
pub(super) struct EndWork {
    /// The ids of this link's own requests that open a thread, until their answer.
    opening: BTreeSet<String>,
    /// The chat's threads, its subagents' included, until they closed.
    threads: BTreeSet<String>,
    /// Those of them whose turns this link has not heard of: subagents spawned before it joined.
    unheard: BTreeSet<String>,
    /// Our reads of `unheard` threads, by our request id.
    reads: BTreeMap<String, String>,
    /// The turn each thread runs.
    running: BTreeMap<String, String>,
    turns: Option<Asked>,
    terminals: Option<Asked>,
    next: u64,
}

impl EndWork {
    fn id(&mut self) -> String {
        self.next += 1;
        format!("{ID_PREFIX}{}", self.next)
    }

    fn interrupt(&mut self, thread: &str, turn: &str) -> (String, Out) {
        let id = self.id();
        let line = json!({"jsonrpc": "2.0", "id": id, "method": "turn/interrupt",
                          "params": {"threadId": thread, "turnId": turn}});
        (id, Out::Server(line))
    }

    /// A line this link sends Codex: whether its answer will name a thread of the chat's.
    pub(super) fn sending(&mut self, line: &Value) {
        if line.get("method").and_then(Value::as_str).is_some_and(opens_a_thread)
            && let Some(id) = line.get("id")
        {
            self.opening.insert(id.to_string());
        }
    }

    /// One of the hub's two requests; None for any other message.
    pub(super) fn request(&mut self, msg: &Value) -> Option<Vec<Out>> {
        let method = msg.get("method").and_then(Value::as_str)?;
        if method != END_TURNS && method != END_TERMINALS {
            return None;
        }
        let client = msg.get("id")?.clone();
        let mut asked = Asked {
            client,
            open: BTreeMap::new(),
            turns: BTreeSet::new(),
            named: 0,
            failed: Vec::new(),
            unread: Vec::new(),
        };
        let mut out = Vec::new();
        if method == END_TURNS {
            for (thread, turn) in self.running.clone() {
                let (id, line) = self.interrupt(&thread, &turn);
                asked.open.insert(id, thread.clone());
                asked.turns.insert((thread, turn));
                asked.named += 1;
                out.push(line);
            }
            // What such a subagent does is not known: Codex is asked, and a turn it names is
            // interrupted as one that starts meanwhile is.
            for thread in self.unheard.clone() {
                let id = self.id();
                out.push(Out::Server(json!({"jsonrpc": "2.0", "id": id, "method": "thread/read",
                    "params": {"threadId": thread, "includeTurns": true}})));
                asked.open.insert(id.clone(), thread.clone());
                self.reads.insert(id, thread);
            }
            self.turns = Some(asked);
        } else {
            for thread in self.threads.clone() {
                let id = self.id();
                out.push(Out::Server(json!({"jsonrpc": "2.0", "id": id,
                    "method": "thread/backgroundTerminals/clean", "params": {"threadId": &thread}})));
                asked.open.insert(id, thread);
                asked.named += 1;
            }
            self.terminals = Some(asked);
        }
        out.extend(self.settled());
        Some(out)
    }

    /// The answer to one of our requests; None for any other line.
    pub(super) fn response(&mut self, raw: &Value) -> Option<Vec<Out>> {
        if raw.get("method").is_some() {
            return None;
        }
        let id = raw.get("id").and_then(Value::as_str).filter(|id| id.starts_with(ID_PREFIX))?;
        if let Some(thread) = self.reads.remove(id) {
            return Some(self.read(id, &thread, raw));
        }
        for asked in [&mut self.turns, &mut self.terminals].into_iter().flatten() {
            if asked.open.remove(id).is_some()
                && let Some(error) = raw.get("error")
            {
                asked.failed.push(refusal(error));
            }
        }
        Some(self.settled())
    }

    /// The answer to our read of an `unheard` thread. One Codex has not loaded runs nothing.
    fn read(&mut self, id: &str, thread: &str, raw: &Value) -> Vec<Out> {
        let mut out = Vec::new();
        let loaded =
            raw.pointer("/result/thread/status/type").and_then(Value::as_str) != Some("notLoaded");
        if loaded && let Some(turn) = running_turn(raw).map(str::to_owned) {
            self.unheard.remove(thread);
            self.running.insert(thread.to_owned(), turn);
            out.extend(self.interrupt_late(thread));
        }
        if let Some(asked) = &mut self.turns {
            asked.open.remove(id);
            asked.unread.extend(raw.get("error").map(refusal));
        }
        out.extend(self.settled());
        out
    }

    /// Interrupts the turn that runs on `thread` when the turns are being ended.
    fn interrupt_late(&mut self, thread: &str) -> Option<Out> {
        self.turns.as_ref()?;
        let turn = self.running.get(thread)?.clone();
        let (id, line) = self.interrupt(thread, &turn);
        let asked = self.turns.as_mut()?;
        asked.open.insert(id, thread.to_owned());
        asked.turns.insert((thread.to_owned(), turn));
        asked.named += 1;
        Some(line)
    }

    /// The subagents a thread of the chat's spawned, from one of its items.
    fn spawned(&mut self, thread: &str, item: &Value) {
        let text = |key: &str| item.get(key).and_then(Value::as_str);
        if text("type") != Some("collabAgentToolCall")
            || text("tool") != Some("spawnAgent")
            || text("senderThreadId") != Some(thread)
        {
            return;
        }
        let ids = item.get("receiverThreadIds").and_then(Value::as_array);
        for id in ids.into_iter().flatten().filter_map(Value::as_str) {
            if self.threads.insert(id.to_owned()) {
                self.unheard.insert(id.to_owned());
            }
        }
    }

    /// Follows the chat's threads and turns on every line of the server.
    pub(super) fn observe(&mut self, raw: &Value) -> Vec<Out> {
        let Some(method) = raw.get("method").and_then(Value::as_str) else {
            let ours = raw.get("id").is_some_and(|id| self.opening.remove(&id.to_string()));
            if ours && let Some(thread) = raw.pointer("/result/thread/id").and_then(Value::as_str) {
                return self.opened(thread, raw);
            }
            return Vec::new();
        };
        let p = raw.get("params").unwrap_or(&Value::Null);
        if method == "thread/started" {
            if let Some(thread) = p.pointer("/thread/id").and_then(Value::as_str)
                && crate::codex_pool::parent_of(raw).is_some_and(|p| self.threads.contains(p))
            {
                self.threads.insert(thread.to_owned());
                self.unheard.remove(thread);
            }
            return Vec::new();
        }
        let Some(thread) = p.get_nonempty_str("threadId").map(str::to_owned) else {
            return Vec::new();
        };
        if !self.threads.contains(&thread) {
            return Vec::new();
        }
        let turn = p.pointer("/turn/id").and_then(Value::as_str).unwrap_or_default().to_owned();
        match method {
            "thread/closed" => {
                self.threads.remove(&thread);
                self.unheard.remove(&thread);
                self.running.remove(&thread);
                return self.closed(&thread);
            }
            "turn/started" => {
                self.unheard.remove(&thread);
                self.running.insert(thread.clone(), turn);
                return self.interrupt_late(&thread).into_iter().collect();
            }
            "turn/completed" => {
                self.unheard.remove(&thread);
                if self.running.get(&thread) == Some(&turn) {
                    self.running.remove(&thread);
                }
                if let Some(asked) = &mut self.turns {
                    asked.turns.remove(&(thread, turn));
                }
                return self.settled();
            }
            "item/started" | "item/completed" => {
                if let Some(item) = p.get("item") {
                    self.spawned(&thread, item);
                }
            }
            _ => {}
        }
        Vec::new()
    }

    /// Nothing runs on a closed thread: neither its turn nor Codex's answer about it is waited for.
    fn closed(&mut self, thread: &str) -> Vec<Out> {
        self.reads.retain(|_, read| read != thread);
        for asked in [&mut self.turns, &mut self.terminals].into_iter().flatten() {
            asked.open.retain(|_, named| named != thread);
            asked.turns.retain(|(of, _)| of != thread);
        }
        self.settled()
    }

    /// The answer to this link's own start, resume or fork of `thread`, with what it runs already.
    fn opened(&mut self, thread: &str, raw: &Value) -> Vec<Out> {
        self.threads.insert(thread.to_owned());
        self.unheard.remove(thread);
        let turns = raw.pointer("/result/thread/turns").and_then(Value::as_array);
        for item in turns.into_iter().flatten().filter_map(|t| t.get("items")?.as_array()).flatten()
        {
            self.spawned(thread, item);
        }
        let Some(turn) = running_turn(raw).map(str::to_owned) else { return Vec::new() };
        self.running.insert(thread.to_owned(), turn);
        self.interrupt_late(thread).into_iter().collect()
    }

    /// The answers to the hub's requests that have nothing left to wait for.
    fn settled(&mut self) -> Vec<Out> {
        let mut out = Vec::new();
        // A turn that ended needs no interrupt: Codex's refusal of a late one is no failure.
        if let Some(asked) = self.turns.as_mut().filter(|a| a.turns.is_empty()) {
            asked.failed.clear();
        }
        for slot in [&mut self.turns, &mut self.terminals] {
            // A refused interrupt leaves its turn running: the refusal is the answer.
            let done = slot
                .as_ref()
                .is_some_and(|a| a.open.is_empty() && (a.turns.is_empty() || !a.failed.is_empty()));
            let Some(mut asked) = slot.take_if(|_| done) else { continue };
            asked.failed.append(&mut asked.unread);
            let mut answer = json!({"jsonrpc": "2.0", "id": asked.client});
            let (key, body) = if asked.failed.is_empty() {
                ("result", json!({"ended": asked.named}))
            } else {
                ("error", json!({"code": -32603, "message": asked.failed.join("; ")}))
            };
            if let Some(answer) = answer.as_object_mut() {
                answer.insert(key.to_owned(), body);
            }
            out.push(Out::Client(answer));
        }
        out
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "end_work_tests.rs"]
mod tests;
