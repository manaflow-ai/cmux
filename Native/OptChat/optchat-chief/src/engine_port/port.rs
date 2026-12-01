//! `EnginePort`: the Chief's `AgentPort` over the cmux engine.
//!
//! A Chief "session" is an engine thread (its id is the thread id). The port
//! keeps one connection (wire.rs), reconnecting with backoff, and:
//! - one shell subscription (`orchestration.subscribeShell`): every thread's
//!   row, read as acpmux `SessionSummary`s (`Up`, `SessionChanged`);
//! - one thread subscription per session it works with
//!   (`orchestration.subscribeThread`), translated into an acpmux-shaped
//!   event log (translate.rs) that `events` reads and turns wait on;
//! - commands through `orchestration.dispatchCommand`.
//!
//! Names and tags: the engine has thread titles and a list of string tags. A
//! session's name is its title and a `cmux.name=<name>` tag; each acpmux tag
//! `k: v` is a `k=v` tag (the engine caps a tag at 64 characters: a longer
//! one stays only in this process, and host.log says so).

use std::collections::{BTreeMap, HashMap};
use std::sync::mpsc::{Sender, channel};
use std::sync::{Arc, Condvar, Mutex, Weak};
use std::time::{Duration, Instant};

use cmux_chief::acp::{AcpmuxEvent, LastMessage, SessionStatus, SessionSummary};
use serde_json::{Value, json};

use super::discovery::Source;
use super::translate::{Effect, ThreadLog, TurnRoute, is_live_run};
use super::wire::{Connection, StreamItem};
use crate::acpmux::{AgentEvent, AgentPort, SessionSpec, SteerWait, TurnSignal};

pub type Sink = Arc<dyn Fn(AgentEvent) + Send + Sync>;
pub type Log = Arc<dyn Fn(&str) + Send + Sync>;

/// The tag that holds a session's name.
pub const NAME_TAG: &str = "cmux.name";
/// The tag that holds the harness the Chief asked for (an alias like `claude`).
pub const HARNESS_TAG: &str = "cmux.harness";
/// The engine's longest tag.
const TAG_MAX: usize = 64;
/// How long `events` waits for a new subscription's first snapshot.
const SYNC_WAIT: Duration = Duration::from_secs(15);

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

#[derive(Default)]
struct State {
    /// Thread id -> its shell row (live threads only).
    rows: HashMap<String, Value>,
    /// Project id -> workspace root.
    projects: HashMap<String, String>,
    /// `server.getConfig`'s providers.
    providers: Vec<Value>,
    threads: HashMap<String, ThreadLog>,
    /// Tags the engine could not hold, by thread.
    extra_tags: HashMap<String, BTreeMap<String, String>>,
    /// prompt id -> engine message id.
    prompts: HashMap<String, (String, String)>,
    /// The first shell snapshot of this connection came.
    shell_synced: bool,
}

struct Shared {
    state: Mutex<State>,
    changed: Condvar,
    sink: Mutex<Option<Sink>>,
    log: Mutex<Option<Log>>,
}

impl Shared {
    fn log(&self, line: &str) {
        match lock(&self.log).clone() {
            Some(log) => log(line),
            None => crate::log::log(line),
        }
    }

    fn emit(&self, effects: Vec<Effect>) {
        if effects.is_empty() {
            return;
        }
        let Some(sink) = lock(&self.sink).clone() else {
            return;
        };
        for Effect::Agent(event) in effects {
            sink(event);
        }
    }
}

/// The port.
pub struct EnginePort {
    source: Source,
    conn: Mutex<Option<Arc<Connection>>>,
    shared: Arc<Shared>,
}

impl EnginePort {
    pub fn new(source: Source) -> Arc<EnginePort> {
        Arc::new(EnginePort {
            source,
            conn: Mutex::new(None),
            shared: Arc::new(Shared {
                state: Mutex::new(State::default()),
                changed: Condvar::new(),
                sink: Mutex::new(None),
                log: Mutex::new(None),
            }),
        })
    }

    pub fn describe(&self) -> String {
        format!("the cmux engine at {}", self.source.describe())
    }

    fn conn(&self) -> Result<Arc<Connection>, String> {
        lock(&self.conn)
            .clone()
            .filter(|c| !c.is_closed())
            .ok_or_else(|| "the engine is not connected".to_owned())
    }

    /// Waits up to `wait` for the first shell snapshot of a connection.
    pub fn wait_connected(&self, wait: Duration) -> bool {
        let deadline = Instant::now() + wait;
        let mut state = lock(&self.shared.state);
        loop {
            if state.shell_synced && self.conn().is_ok() {
                return true;
            }
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return false;
            }
            state = self
                .shared
                .changed
                .wait_timeout(state, left.min(Duration::from_millis(250)))
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .0;
        }
    }

    /// Runs the connection loop on its own thread, as `Acpmux::spawn_link`:
    /// connect, report the sessions (`Up`), wait for the end (`Down`), back off, again.
    pub fn spawn_link(self: &Arc<Self>, sink: Sink, log: Log) {
        *lock(&self.shared.sink) = Some(sink.clone());
        *lock(&self.shared.log) = Some(log.clone());
        let this = self.clone();
        let spawned = std::thread::Builder::new()
            .name("engine-link".into())
            .spawn(move || {
                let mut delay = Duration::from_millis(500);
                let mut last_error = String::new();
                loop {
                    let started = Instant::now();
                    match this.connect_once() {
                        Ok(closed) => {
                            last_error.clear();
                            let why = closed.recv().unwrap_or_default();
                            log(&format!("engine connection closed: {why}"));
                        }
                        Err(e) if e == last_error => {}
                        Err(e) => {
                            log(&format!("engine: {e}"));
                            last_error = e;
                        }
                    }
                    *lock(&this.conn) = None;
                    {
                        let mut state = lock(&this.shared.state);
                        state.shell_synced = false;
                        for thread in state.threads.values_mut() {
                            thread.subscription = None;
                            thread.synced = false;
                            if let Some(turn) = thread.route.take() {
                                let _ = turn.tx.send(TurnSignal::Lost);
                            }
                        }
                    }
                    this.shared.changed.notify_all();
                    sink(AgentEvent::Down);
                    if started.elapsed() > Duration::from_secs(30) {
                        delay = Duration::from_millis(500);
                    }
                    std::thread::sleep(delay);
                    delay = (delay * 2).min(Duration::from_secs(10));
                }
            });
        if let Err(e) = spawned {
            self.shared
                .log(&format!("engine: cannot start the link thread: {e}"));
        }
    }

    fn connect_once(&self) -> Result<std::sync::mpsc::Receiver<String>, String> {
        let endpoint = self.source.read()?;
        let (closed_tx, closed_rx) = channel();
        let conn = Connection::open(&endpoint, closed_tx)?;
        let config = conn
            .call("server.getConfig", json!({}))
            .inspect_err(|_| conn.close())?;
        {
            let mut state = lock(&self.shared.state);
            state.providers = providers_of(&config);
        }
        *lock(&self.conn) = Some(conn.clone());
        // The shell: every thread's row.
        let shared = self.shared.clone();
        let weak = Arc::downgrade(&conn);
        conn.subscribe("orchestration.subscribeShell", json!({}), move |item| {
            on_shell(&shared, &weak, item)
        })
        .inspect_err(|_| conn.close())?;
        // Threads this port already watched: from where they left off.
        let watched: Vec<(String, u64)> = lock(&self.shared.state)
            .threads
            .values()
            .map(|t| (t.thread.clone(), t.engine_seq))
            .collect();
        for (thread, after) in watched {
            if let Err(e) = subscribe_thread(&self.shared, &conn, &thread, after) {
                self.shared
                    .log(&format!("engine: watching thread {thread} again: {e}"));
            }
        }
        self.shared.log(&format!(
            "engine connected at {}",
            endpoint.ws_base
        ));
        Ok(closed_rx)
    }

    /// Subscribes `thread` when this port does not watch it yet, and waits up to
    /// `SYNC_WAIT` for its first snapshot.
    fn watch(&self, thread: &str) -> Result<(), String> {
        let conn = self.conn()?;
        let needs = lock(&self.shared.state)
            .threads
            .get(thread)
            .is_none_or(|t| t.subscription.is_none());
        if needs {
            let after = lock(&self.shared.state)
                .threads
                .get(thread)
                .map_or(0, |t| t.engine_seq);
            subscribe_thread(&self.shared, &conn, thread, after)?;
        }
        let deadline = Instant::now() + SYNC_WAIT;
        let mut state = lock(&self.shared.state);
        loop {
            if state.threads.get(thread).is_some_and(|t| t.synced) {
                return Ok(());
            }
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Err(format!("the engine sent no snapshot of thread {thread}"));
            }
            state = self
                .shared
                .changed
                .wait_timeout(state, left.min(Duration::from_millis(250)))
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .0;
        }
    }

    fn dispatch(&self, command: Value) -> Result<Value, String> {
        self.conn()?
            .call("orchestration.dispatchCommand", command)
    }

    /// The provider instance and model selection for a harness, model, effort and tier.
    fn model_selection(&self, spec: &SessionSpec) -> Result<Value, String> {
        let providers = lock(&self.shared.state).providers.clone();
        let provider = resolve_provider(&providers, &spec.harness)
            .ok_or_else(|| format!("the engine has no agent for {}", spec.harness))?;
        let instance = provider["instanceId"].as_str().unwrap_or("").to_owned();
        let driver = provider["driver"].as_str().unwrap_or("");
        let models = provider["models"].as_array().cloned().unwrap_or_default();
        let model = match &spec.model {
            // `harness/model` names from acpmux's picker: the model part.
            Some(m) => m.rsplit('/').next().unwrap_or(m).to_owned(),
            None => models
                .iter()
                .find(|m| m["isDefault"] == true)
                .or_else(|| models.first())
                .and_then(|m| m["slug"].as_str())
                .map(str::to_owned)
                .ok_or_else(|| format!("the engine's {instance} offers no model"))?,
        };
        let mut options = Vec::new();
        if let Some(effort) = &spec.effort {
            let id = if driver == "codex" { "reasoningEffort" } else { "effort" };
            options.push(json!({"id": id, "value": effort}));
        }
        if spec.fast {
            options.push(json!({"id": "fastMode", "value": true}));
        }
        let mut selection = json!({"instanceId": instance, "model": model});
        if !options.is_empty() {
            selection["options"] = json!(options);
        }
        Ok(selection)
    }

    /// The project whose root is `cwd`, created when there is none.
    fn project_for(&self, cwd: &std::path::Path) -> Result<String, String> {
        let root = cwd.display().to_string();
        if let Some(id) = lock(&self.shared.state)
            .projects
            .iter()
            .find(|(_, r)| **r == root)
            .map(|(id, _)| id.clone())
        {
            return Ok(id);
        }
        let id = crate::analytics::uuid_v4();
        let title = cwd
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .filter(|n| !n.trim().is_empty())
            .unwrap_or_else(|| "Chief".into());
        let project = self.conn()?.call(
            "projects.mutate",
            json!({
                "type": "project.create",
                "commandId": crate::analytics::uuid_v4(),
                "projectId": id,
                "title": title,
                "workspaceRoot": root,
                "createWorkspaceRootIfMissing": true,
            }),
        )?;
        let id = project["id"].as_str().map_or(id, str::to_owned);
        lock(&self.shared.state)
            .projects
            .insert(id.clone(), root);
        Ok(id)
    }

    fn summary(&self, id: &str) -> Option<SessionSummary> {
        let state = lock(&self.shared.state);
        let row = state.rows.get(id)?;
        Some(summary_of(row, state.extra_tags.get(id), &state.projects))
    }

    /// A port for one short command (`chief agents ...`): linked, its first
    /// shell snapshot read, or an error after `wait`.
    pub fn connect_for_cli(source: Source, wait: Duration) -> Result<Arc<EnginePort>, String> {
        let port = EnginePort::new(source);
        let quiet: Log = Arc::new(|_: &str| {});
        port.spawn_link(Arc::new(|_| {}), quiet);
        if port.wait_connected(wait) {
            Ok(port)
        } else {
            Err(format!("{} did not answer in {} s", port.describe(), wait.as_secs()))
        }
    }

    /// Every live session's summary.
    pub fn sessions(&self) -> Result<Vec<SessionSummary>, String> {
        self.conn()?;
        let state = lock(&self.shared.state);
        Ok(state
            .rows
            .iter()
            .map(|(id, row)| summary_of(row, state.extra_tags.get(id), &state.projects))
            .collect())
    }

    /// The permission requests `session` waits on: (permission id, ACP request).
    pub fn pending(&self, session: &str) -> Result<Vec<(String, Value)>, String> {
        self.watch(session)?;
        Ok(lock(&self.shared.state)
            .threads
            .get(session)
            .map(|t| t.pending.iter().map(|(k, v)| (k.clone(), v.clone())).collect())
            .unwrap_or_default())
    }

    /// Sends `text` to `session` (steered into its running turn, else a new
    /// turn) and returns once the engine took it.
    pub fn tell(&self, session: &str, text: &str, prompt_id: &str) -> Result<(), String> {
        let blocks = vec![json!({"type": "text", "text": text})];
        let steer = lock(&self.shared.state)
            .threads
            .get(session)
            .and_then(ThreadLog::active_run);
        let mode = match steer {
            Some(run) => json!({"type": "steer_active", "targetRunId": run}),
            None => json!({"type": "queue_after_active"}),
        };
        match self.send_message(session, blocks, prompt_id, mode, None)?.recv() {
            Ok(result) => result.map(|_| ()),
            Err(_) => Err("the engine connection closed".into()),
        }
    }

    /// Stops a session's work and keeps its thread (acpmux's kill without purge).
    pub fn stop(&self, session: &str) -> Result<(), String> {
        self.dispatch(json!({
            "type": "thread.stop",
            "commandId": crate::analytics::uuid_v4(),
            "threadId": session,
        }))
        .map(|_| ())
    }

    /// Archives a session's thread (it stays readable in the engine's archive).
    pub fn archive(&self, session: &str) -> Result<(), String> {
        self.dispatch(json!({
            "type": "thread.archive",
            "commandId": crate::analytics::uuid_v4(),
            "threadId": session,
        }))
        .map(|_| ())
    }

    fn send_message(
        &self,
        session: &str,
        blocks: Vec<Value>,
        prompt_id: &str,
        mode: Value,
        route: Option<Sender<TurnSignal>>,
    ) -> Result<std::sync::mpsc::Receiver<Result<Value, String>>, String> {
        self.watch(session)?;
        let conn = self.conn()?;
        let (text, dropped) = blocks_text(&blocks);
        if dropped > 0 {
            self.shared.log(&format!(
                "engine: {dropped} image block(s) of prompt {prompt_id} were left out (the engine port sends text only)"
            ));
        }
        let message_id = format!("chief-{}", crate::analytics::uuid_v4());
        {
            let mut state = lock(&self.shared.state);
            state
                .prompts
                .insert(prompt_id.to_owned(), (session.to_owned(), message_id.clone()));
            let thread = state
                .threads
                .entry(session.to_owned())
                .or_insert_with(|| ThreadLog::new(session));
            thread.ours.insert(message_id.clone());
            if let Some(tx) = route {
                if let Some(old) = thread.route.take() {
                    let _ = old.tx.send(TurnSignal::Lost);
                }
                thread.route = Some(TurnRoute {
                    tx,
                    message_id: message_id.clone(),
                    run_id: None,
                    spoke: false,
                });
            }
        }
        Ok(conn.start(
            "orchestration.dispatchCommand",
            json!({
                "type": "message.dispatch",
                "commandId": crate::analytics::uuid_v4(),
                "threadId": session,
                "messageId": message_id,
                "text": text,
                "attachments": [],
                "createdBy": "agent",
                "creationSource": "mcp",
                "dispatchMode": mode,
            }),
        ))
    }

    fn steer_with(
        &self,
        session: &str,
        blocks: Vec<Value>,
        prompt_id: &str,
    ) -> Result<SteerWait, String> {
        self.watch(session)?;
        let target = lock(&self.shared.state)
            .threads
            .get(session)
            .and_then(ThreadLog::active_run)
            .ok_or_else(|| "steer: the session has no running turn".to_owned())?;
        let answer = self.send_message(
            session,
            blocks,
            prompt_id,
            json!({"type": "steer_active", "targetRunId": target}),
            None,
        )?;
        Ok(Box::new(move || match answer.recv() {
            Ok(Ok(_)) => Ok(()),
            Ok(Err(e)) => Err(format!("steer: {e}")),
            Err(_) => Err("steer: the engine connection closed".into()),
        }))
    }
}

/// Subscribes one thread's stream; its items go to its `ThreadLog`.
fn subscribe_thread(
    shared: &Arc<Shared>,
    conn: &Arc<Connection>,
    thread: &str,
    after: u64,
) -> Result<(), String> {
    // `synchronized` after the snapshot or the replay: a resume that sends no
    // snapshot still tells `watch` it is current.
    let mut payload = json!({"threadId": thread, "requestCompletionMarker": true});
    if after > 0 {
        payload["afterSequence"] = json!(after);
    }
    {
        let mut state = lock(&shared.state);
        let log = state
            .threads
            .entry(thread.to_owned())
            .or_insert_with(|| ThreadLog::new(thread));
        // Marked before the request goes out, so a second caller does not subscribe again.
        log.subscription = Some(String::new());
    }
    let sink_shared = shared.clone();
    let id_thread = thread.to_owned();
    let result = conn.subscribe("orchestration.subscribeThread", payload, move |item| {
        let mut effects = Vec::new();
        {
            let mut state = lock(&sink_shared.state);
            let Some(log) = state.threads.get_mut(&id_thread) else {
                return;
            };
            match item {
                StreamItem::Value(value) => log.apply_stream(&value, &mut effects),
                StreamItem::End(result) => {
                    log.subscription = None;
                    log.synced = false;
                    if let Err(e) = result {
                        drop(state);
                        sink_shared.log(&format!("engine: thread {id_thread} stream ended: {e}"));
                    }
                }
            }
        }
        sink_shared.changed.notify_all();
        sink_shared.emit(effects);
    });
    match result {
        Ok(id) => {
            if let Some(log) = lock(&shared.state).threads.get_mut(thread) {
                log.subscription = Some(id);
            }
            Ok(())
        }
        Err(e) => {
            if let Some(log) = lock(&shared.state).threads.get_mut(thread) {
                log.subscription = None;
            }
            Err(e)
        }
    }
}

/// A shell stream item: rows, projects, and the brain's session events.
fn on_shell(shared: &Arc<Shared>, conn: &Weak<Connection>, item: StreamItem) {
    let StreamItem::Value(item) = item else {
        return;
    };
    let mut effects = Vec::new();
    let mut watch = Vec::new();
    {
        let mut state = lock(&shared.state);
        match item.get("kind").and_then(Value::as_str) {
            Some("snapshot") => {
                let snapshot = &item["snapshot"];
                state.rows.clear();
                for row in snapshot["threads"].as_array().into_iter().flatten() {
                    if let Some(id) = row["id"].as_str() {
                        state.rows.insert(id.to_owned(), row.clone());
                    }
                }
                state.projects.clear();
                for project in snapshot["projects"].as_array().into_iter().flatten() {
                    if let (Some(id), Some(root)) =
                        (project["id"].as_str(), project["workspaceRoot"].as_str())
                    {
                        state.projects.insert(id.to_owned(), root.to_owned());
                    }
                }
                let list: Vec<SessionSummary> = state
                    .rows
                    .iter()
                    .map(|(id, row)| summary_of(row, state.extra_tags.get(id), &state.projects))
                    .collect();
                // The Chief's own threads (its tags) are watched from the start:
                // their approvals and background turns reach the brain.
                watch.extend(
                    list.iter()
                        .filter(|s| !s.tags.is_empty() && s.status != SessionStatus::Idle)
                        .map(|s| s.session_id.clone()),
                );
                state.shell_synced = true;
                effects.push(Effect::Agent(AgentEvent::Up(list)));
            }
            Some("thread.updated") => {
                let row = &item["thread"];
                if let Some(id) = row["id"].as_str() {
                    let archived = item["location"] == "archive";
                    if archived {
                        state.rows.remove(id);
                    } else {
                        state.rows.insert(id.to_owned(), row.clone());
                    }
                    let mut summary = summary_of(row, state.extra_tags.get(id), &state.projects);
                    if archived {
                        summary.status = SessionStatus::Closed;
                    }
                    let unwatched = state.threads.get(id).is_none_or(|t| t.subscription.is_none());
                    // An approval or a background run on a Chief thread nobody watches.
                    if unwatched
                        && !summary.tags.is_empty()
                        && (!row["pendingRuntimeRequest"].is_null()
                            || summary.status == SessionStatus::Running)
                    {
                        watch.push(id.to_owned());
                    }
                    effects.push(Effect::Agent(AgentEvent::SessionChanged(summary)));
                }
            }
            Some("thread.removed") => {
                if let Some(id) = item["threadId"].as_str()
                    && let Some(row) = state.rows.remove(id)
                {
                    let mut summary = summary_of(&row, state.extra_tags.get(id), &state.projects);
                    summary.status = SessionStatus::Closed;
                    effects.push(Effect::Agent(AgentEvent::SessionChanged(summary)));
                }
            }
            Some("project.updated") => {
                let project = &item["project"];
                if let (Some(id), Some(root)) =
                    (project["id"].as_str(), project["workspaceRoot"].as_str())
                {
                    state.projects.insert(id.to_owned(), root.to_owned());
                }
            }
            Some("project.removed") => {
                if let Some(id) = item["projectId"].as_str() {
                    state.projects.remove(id);
                }
            }
            _ => {}
        }
    }
    shared.changed.notify_all();
    if let Some(conn) = conn.upgrade() {
        for thread in watch {
            let after = lock(&shared.state)
                .threads
                .get(&thread)
                .map_or(0, |t| t.engine_seq);
            // Sends a frame only: safe on the I/O thread.
            if let Err(e) = subscribe_thread(shared, &conn, &thread, after) {
                shared.log(&format!("engine: watching thread {thread}: {e}"));
            }
        }
    }
    shared.emit(effects);
}

/// `server.getConfig`'s providers.
fn providers_of(config: &Value) -> Vec<Value> {
    config["providers"].as_array().cloned().unwrap_or_default()
}

/// The provider for a harness name: an instance of that id, else by family
/// (`claude*` the Claude agent, `codex*` codex).
fn resolve_provider<'a>(providers: &'a [Value], harness: &str) -> Option<&'a Value> {
    let usable = |p: &&Value| p["enabled"] != false;
    if let Some(p) = providers
        .iter()
        .filter(usable)
        .find(|p| p["instanceId"] == harness)
    {
        return Some(p);
    }
    let driver = if harness.contains("claude") {
        "claudeAgent"
    } else if harness.contains("codex") {
        "codex"
    } else {
        return None;
    };
    providers
        .iter()
        .filter(usable)
        .find(|p| p["driver"] == driver)
}

/// The family and acpmux-style kind of an engine driver.
fn family_of(driver: &str) -> (&'static str, String) {
    match driver {
        "claudeAgent" => ("claude", cmux_chief::policy::harness::CLAUDE_STDIO.to_owned()),
        "codex" => ("codex", "codex-acp".to_owned()),
        other => ("other", other.to_owned()),
    }
}

/// The engine's providers as an `_acpmux/harnesses` answer: one profile per
/// instance, plus `claude` and `codex` aliases for the first of each family,
/// so `harness_gate` admits the Chief's default harness names.
pub fn harness_catalog_of(providers: &[Value]) -> Value {
    let mut harnesses = serde_json::Map::new();
    let mut aliases: Vec<(&str, Value)> = Vec::new();
    for p in providers {
        let Some(id) = p["instanceId"].as_str() else {
            continue;
        };
        let driver = p["driver"].as_str().unwrap_or("");
        let (family, kind) = family_of(driver);
        let command = if family == "other" { driver } else { family };
        let mut profile = json!({
            "kind": kind,
            "family": family,
            "argv": [command],
            "description": p["displayName"].as_str().unwrap_or(id),
            "engineInstance": id,
        });
        let ready = p["enabled"] != false && p["installed"] != false;
        if !ready || p["availability"] == "unavailable" {
            profile["unavailable"] = json!(
                p["unavailableReason"]
                    .as_str()
                    .or(p["message"].as_str())
                    .unwrap_or("not installed or turned off")
            );
        }
        if family != "other" && ready {
            aliases.push((family, profile.clone()));
        }
        harnesses.insert(id.to_owned(), profile);
    }
    for (alias, profile) in aliases {
        harnesses.entry(alias.to_owned()).or_insert(profile);
    }
    json!({"harnesses": harnesses, "engine": true})
}

/// A shell row as an acpmux session summary.
fn summary_of(
    row: &Value,
    extra: Option<&BTreeMap<String, String>>,
    projects: &HashMap<String, String>,
) -> SessionSummary {
    let mut tags = BTreeMap::new();
    for tag in row["tags"].as_array().into_iter().flatten() {
        if let Some((k, v)) = tag.as_str().and_then(|t| t.split_once('=')) {
            tags.insert(k.to_owned(), v.to_owned());
        }
    }
    if let Some(extra) = extra {
        tags.extend(extra.clone());
    }
    let name = tags
        .remove(NAME_TAG)
        .unwrap_or_else(|| row["title"].as_str().unwrap_or("").to_owned());
    let harness = tags
        .remove(HARNESS_TAG)
        .unwrap_or_else(|| row["providerInstanceId"].as_str().unwrap_or("").to_owned());
    let status = match row["status"].as_str().unwrap_or("idle") {
        "waiting" => SessionStatus::Waiting,
        s if is_live_run(s) || s == "queued" => SessionStatus::Running,
        _ if !row["archivedAt"].is_null() || !row["deletedAt"].is_null() => SessionStatus::Closed,
        _ => SessionStatus::Idle,
    };
    let status = if !row["pendingRuntimeRequest"].is_null() {
        SessionStatus::Waiting
    } else {
        status
    };
    let last_message = row["latestVisibleMessage"].as_object().map(|m| LastMessage {
        role: match m.get("role").and_then(Value::as_str) {
            Some("assistant") => "agent".into(),
            Some(other) => other.to_owned(),
            None => "agent".into(),
        },
        text: m
            .get("text")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_owned(),
    });
    SessionSummary {
        session_id: row["id"].as_str().unwrap_or("").to_owned(),
        name,
        harness,
        cwd: row["worktreePath"]
            .as_str()
            .or_else(|| {
                row["projectId"]
                    .as_str()
                    .and_then(|p| projects.get(p))
                    .map(String::as_str)
            })
            .unwrap_or("")
            .to_owned(),
        status,
        pending_permissions: u64::from(!row["pendingRuntimeRequest"].is_null()),
        state_seq: 0,
        last_seq: None,
        turn_count: None,
        preview: last_message.as_ref().map(|m| m.text.clone()),
        last_prompt: None,
        last_message,
        tags,
    }
}

/// ACP content blocks as one prompt text; how many image blocks were left out.
fn blocks_text(blocks: &[Value]) -> (String, usize) {
    let mut parts = Vec::new();
    let mut dropped = 0;
    for block in blocks {
        match block["type"].as_str() {
            Some("text") => {
                if let Some(text) = block["text"].as_str() {
                    parts.push(text.to_owned());
                }
            }
            Some("resource") => {
                if let Some(text) = block.pointer("/resource/text").and_then(Value::as_str) {
                    parts.push(text.to_owned());
                }
            }
            Some("resource_link") => {
                if let Some(uri) = block["uri"].as_str() {
                    parts.push(format!("[{}]({uri})", block["name"].as_str().unwrap_or(uri)));
                }
            }
            Some("image") | Some("audio") => dropped += 1,
            _ => {}
        }
    }
    (parts.join("\n\n"), dropped)
}

/// The engine runtime mode of a Chief policy.
fn runtime_mode(policy: &str) -> &'static str {
    match policy {
        "approve-all" => "full-access",
        _ => "approval-required",
    }
}

impl AgentPort for EnginePort {
    fn new_session(&self, spec: &SessionSpec) -> Result<String, String> {
        if spec.peer.is_some() {
            return Err("the engine port runs sessions on this machine only".into());
        }
        if spec.stop_condition.is_some() {
            self.shared.log(&format!(
                "engine: session {} runs without its stop condition (the engine has none)",
                spec.name
            ));
        }
        let selection = self.model_selection(spec)?;
        let project = self.project_for(&spec.cwd)?;
        let thread = crate::analytics::uuid_v4();
        let title = if spec.name.trim().is_empty() {
            "Chief session".to_owned()
        } else {
            spec.name.clone()
        };
        self.dispatch(json!({
            "type": "thread.create",
            "commandId": crate::analytics::uuid_v4(),
            "threadId": thread,
            "projectId": project,
            "title": title,
            "titleRenamed": true,
            "modelSelection": selection,
            "runtimeMode": runtime_mode(&spec.policy),
            "interactionMode": "default",
            "branch": null,
            "worktreePath": null,
            "createdBy": "agent",
            "creationSource": "mcp",
        }))
        .map_err(|e| format!("creating session {}: {e}", spec.name))?;
        // Name, harness and the Chief's tags; an untagged Chief session would
        // count as one of the person's agents, so a failed tag ends it.
        let mut tags = spec.tags.clone();
        tags.insert(NAME_TAG.to_owned(), spec.name.clone());
        tags.insert(HARNESS_TAG.to_owned(), spec.harness.clone());
        let mut extra = BTreeMap::new();
        for (k, v) in &tags {
            let tag = format!("{k}={v}");
            if tag.chars().count() > TAG_MAX || tag.chars().any(char::is_control) {
                extra.insert(k.clone(), v.clone());
                continue;
            }
            if let Err(e) = self.dispatch(json!({
                "type": "thread.tag.set",
                "commandId": crate::analytics::uuid_v4(),
                "threadId": thread,
                "tag": tag,
                "tagged": true,
            })) {
                let _ = self.end_session(&thread);
                return Err(format!("tagging session {}: {e}", spec.name));
            }
        }
        if !extra.is_empty() {
            self.shared.log(&format!(
                "engine: session {} keeps tags {:?} in this process only (longer than the engine's {TAG_MAX} characters)",
                spec.name,
                extra.keys().collect::<Vec<_>>()
            ));
            lock(&self.shared.state)
                .extra_tags
                .insert(thread.clone(), extra);
        }
        if !spec.env.is_empty() {
            self.shared.log(&format!(
                "engine: session {} runs without its env {:?} (the engine takes no per-thread env)",
                spec.name,
                spec.env.keys().collect::<Vec<_>>()
            ));
        }
        self.watch(&thread)?;
        Ok(thread)
    }

    fn start_prompt(
        &self,
        session: &str,
        blocks: Vec<Value>,
        prompt_id: &str,
        signals: Sender<TurnSignal>,
    ) -> Result<(), String> {
        let answer = self.send_message(
            session,
            blocks,
            prompt_id,
            json!({"type": "queue_after_active"}),
            Some(signals.clone()),
        )?;
        let shared = self.shared.clone();
        let session = session.to_owned();
        // A refused dispatch never makes a run: the turn ends with its error.
        std::thread::Builder::new()
            .name("engine-prompt".into())
            .spawn(move || {
                let refused = match answer.recv() {
                    Ok(Ok(_)) => None,
                    Ok(Err(e)) => Some(TurnSignal::Done(Err(e))),
                    Err(_) => Some(TurnSignal::Lost),
                };
                if let Some(signal) = refused {
                    if let Some(log) = lock(&shared.state).threads.get_mut(&session) {
                        log.route = None;
                    }
                    let _ = signals.send(signal);
                }
            })
            .map_err(|e| e.to_string())?;
        Ok(())
    }

    fn events(&self, session: &str, after: u64) -> Result<Vec<AcpmuxEvent>, String> {
        self.watch(session)?;
        Ok(lock(&self.shared.state)
            .threads
            .get(session)
            .map(|t| t.events.iter().filter(|e| e.seq > after).cloned().collect())
            .unwrap_or_default())
    }

    fn end_session(&self, session: &str) -> Result<(), String> {
        let subscription = {
            let mut state = lock(&self.shared.state);
            state.extra_tags.remove(session);
            state.threads.remove(session).and_then(|t| t.subscription)
        };
        if let (Some(id), Ok(conn)) = (subscription, self.conn())
            && !id.is_empty()
        {
            conn.interrupt(&id);
        }
        self.dispatch(json!({
            "type": "thread.delete",
            "commandId": crate::analytics::uuid_v4(),
            "threadId": session,
        }))
        .map(|_| ())
        .map_err(|e| format!("delete: {e}"))
    }

    fn find(&self, name: &str) -> Result<Option<String>, String> {
        self.conn()?;
        let state = lock(&self.shared.state);
        let found: Vec<String> = state
            .rows
            .iter()
            .filter(|(id, row)| summary_of(row, state.extra_tags.get(*id), &state.projects).name == name)
            .map(|(id, _)| id.clone())
            .collect();
        match found.len() {
            0 => Ok(None),
            1 => Ok(found.into_iter().next()),
            _ => Err(format!("find: {name:?} names several sessions; use the id")),
        }
    }

    fn session_names(&self) -> Result<Vec<String>, String> {
        self.conn()?;
        let state = lock(&self.shared.state);
        Ok(state
            .rows
            .iter()
            .map(|(id, row)| summary_of(row, state.extra_tags.get(id), &state.projects).name)
            .collect())
    }

    fn session(&self, id: &str) -> Result<Option<SessionSummary>, String> {
        self.conn()?;
        Ok(self.summary(id))
    }

    fn cancel(&self, session: &str) -> Result<(), String> {
        let active = lock(&self.shared.state)
            .threads
            .get(session)
            .and_then(ThreadLog::active_run);
        let command = match active {
            Some(run) => json!({
                "type": "run.interrupt",
                "commandId": crate::analytics::uuid_v4(),
                "threadId": session,
                "runId": run,
            }),
            None => json!({
                "type": "thread.stop",
                "commandId": crate::analytics::uuid_v4(),
                "threadId": session,
            }),
        };
        self.dispatch(command).map(|_| ()).map_err(|e| format!("cancel: {e}"))
    }

    fn remove_queued(&self, session: &str, prompt_id: &str) -> Result<bool, String> {
        let run = {
            let state = lock(&self.shared.state);
            state
                .prompts
                .get(prompt_id)
                .filter(|(s, _)| s == session)
                .and_then(|(_, message)| {
                    state
                        .threads
                        .get(session)
                        .and_then(|t| t.queued_run_of(message))
                })
        };
        let Some(run) = run else { return Ok(false) };
        self.dispatch(json!({
            "type": "queued-run.cancel",
            "commandId": crate::analytics::uuid_v4(),
            "threadId": session,
            "runId": run,
        }))
        .map(|_| true)
        .map_err(|e| format!("queue_remove: {e}"))
    }

    fn set_mode(&self, session: &str, mode: &str) -> Result<(), String> {
        let command = match mode {
            "plan" => json!({"type": "thread.interaction-mode.set", "interactionMode": "plan"}),
            other => {
                let runtime = match other {
                    "bypassPermissions" | crate::acpmux::CODEX_FULL_ACCESS_MODE => "full-access",
                    "acceptEdits" => "auto-accept-edits",
                    "auto" => "auto",
                    "default" => "approval-required",
                    _ => return Err(format!("set_mode: the engine has no mode {other}")),
                };
                json!({"type": "thread.runtime-mode.set", "runtimeMode": runtime})
            }
        };
        let mut command = command;
        command["commandId"] = json!(crate::analytics::uuid_v4());
        command["threadId"] = json!(session);
        self.dispatch(command)
            .map(|_| ())
            .map_err(|e| format!("set_mode {mode}: {e}"))
    }

    fn probe_models(&self, harness: &str) -> Result<(), String> {
        let providers = lock(&self.shared.state).providers.clone();
        let instance = resolve_provider(&providers, harness)
            .and_then(|p| p["instanceId"].as_str())
            .map(str::to_owned);
        let mut payload = json!({});
        if let Some(instance) = instance {
            payload["instanceId"] = json!(instance);
        }
        // Does not wait for the probe.
        let _ = self.conn()?.start("server.refreshProviders", payload);
        Ok(())
    }

    fn offered_models(&self, harness: &str) -> Result<Vec<Value>, String> {
        let providers = lock(&self.shared.state).providers.clone();
        let Some(provider) = resolve_provider(&providers, harness) else {
            return Ok(Vec::new());
        };
        Ok(provider["models"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|m| {
                let id = m["slug"].as_str()?;
                let mut offered = json!({"id": id, "name": m["name"].as_str().unwrap_or(id)});
                for key in ["shortName", "aliases"] {
                    if !m[key].is_null() {
                        offered[key] = m[key].clone();
                    }
                }
                Some(offered)
            })
            .collect())
    }

    fn harness_catalog(&self) -> Result<Value, String> {
        // Fresh: a provider the person turned on since the connect counts.
        let config = self.conn()?.call("server.getConfig", json!({}))?;
        let providers = providers_of(&config);
        lock(&self.shared.state).providers = providers.clone();
        Ok(harness_catalog_of(&providers))
    }

    fn respond_permission(
        &self,
        session: &str,
        permission: &str,
        option: Option<&str>,
    ) -> Result<(), String> {
        self.dispatch(json!({
            "type": "runtime-request.respond",
            "commandId": crate::analytics::uuid_v4(),
            "threadId": session,
            "requestId": permission,
            "decision": option.unwrap_or("cancel"),
        }))
        .map(|_| ())
        .map_err(|e| format!("permission_respond: {e}"))
    }

    fn start_steer(
        &self,
        session: &str,
        blocks: Vec<Value>,
        prompt_id: &str,
    ) -> Result<SteerWait, String> {
        self.steer_with(session, blocks, prompt_id)
    }

    /// The engine's steer reaches a Claude Code turn at once already; there
    /// is no separate "stop the step now".
    fn start_steer_now(
        &self,
        session: &str,
        blocks: Vec<Value>,
        prompt_id: &str,
    ) -> Result<SteerWait, String> {
        self.steer_with(session, blocks, prompt_id)
    }

    /// The engine has no folder trust: nothing to record.
    fn trust_folder(&self, _cwd: &std::path::Path) -> Result<(), String> {
        Ok(())
    }
}
