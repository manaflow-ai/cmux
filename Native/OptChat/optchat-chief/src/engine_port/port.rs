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
//! `k: v` is a `k=v` tag, sent with `thread.create` (the engine takes 32
//! tags of up to 512 characters; one it cannot hold is left out, and
//! host.log says so). Every Chief session carries `cmux.chief=<home id>`,
//! which keeps it out of the person's thread lists from its first event.
//!
//! Presets: acpmux kept the Chief's presets (system prompt, env, args) in
//! its config; the engine takes them per thread at `thread.create` as
//! `sessionOptions` (`systemPrompt`, `environment`, `settingSources`,
//! `stopCondition`, `tools`, `allowedTools`, `disallowedTools`); the engine
//! applies the prompt, env and stop condition to Codex threads too. The
//! port keeps the presets in memory and sends the resolved options with
//! each new session.

use std::collections::{BTreeMap, HashMap};
use std::fmt::Write as _;
use std::sync::mpsc::{Sender, channel};
use std::sync::{Arc, Condvar, Mutex, Weak};
use std::time::{Duration, Instant};

use cmux_chief::acp::{AcpmuxEvent, LastMessage, SessionStatus, SessionSummary};
use serde_json::{Value, json};

use super::discovery::Source;
use super::translate::{Effect, ThreadLog, TurnRoute, is_live_run};
use super::wire::{Connection, StreamItem};
use crate::acpmux::{AgentEvent, AgentPort, Preset, SessionSpec, SteerWait, TurnSignal};

pub type Sink = Arc<dyn Fn(AgentEvent) + Send + Sync>;
pub type Log = Arc<dyn Fn(&str) + Send + Sync>;

/// The tag that holds a session's name.
pub const NAME_TAG: &str = "cmux.name";
/// The tag that holds the harness the Chief asked for (an alias like `claude`).
pub const HARNESS_TAG: &str = "cmux.harness";
/// The engine's longest tag (`THREAD_TAG_MAX_LENGTH`).
const TAG_MAX: usize = 512;
/// The most tags `thread.create` takes.
const TAGS_MAX: usize = 32;
/// Env names the engine refuses although their prefix is allowed (credentials).
const ENV_REFUSED: [&str; 4] = [
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_AUTH_TOKEN",
    "CLAUDE_CODE_OAUTH_TOKEN",
    "CODEX_API_KEY",
];
/// Env name prefixes the engine takes (`CMUX_ENGINE_*` excepted).
const ENV_PREFIXES: [&str; 5] = ["CMUX_", "OPTCHAT_", "CLAUDE_CODE_", "CODEX_", "ANTHROPIC_"];
/// `sessionOptions` limits (engine `threadSessionOptions.ts`).
const ENV_MAX_KEYS: usize = 32;
const ENV_VALUE_MAX: usize = 4096;
const STOP_CONDITION_MAX: usize = 4000;
const SYSTEM_PROMPT_MAX: usize = 400_000;
/// Claude Code's own default when no `--setting-sources` is given (what an
/// acpmux session without isolation args loaded): user, project and local.
const DEFAULT_SETTING_SOURCES: [&str; 3] = ["user", "project", "local"];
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
    presets: Mutex<Presets>,
}

/// The Chief's presets, as acpmux kept them: the turn sessions' preset and
/// those sessions name in `SessionSpec::preset`.
#[derive(Default)]
struct Presets {
    turn: Option<String>,
    by_name: HashMap<String, Preset>,
}

impl EnginePort {
    pub fn new(source: Source) -> Arc<EnginePort> {
        EnginePort::with_presets(source, None, Vec::new())
    }

    /// A port whose sessions start with `turn` (when they name no preset) or
    /// the preset they name, as `Acpmux::new`. What a preset holds that the
    /// engine does not take is logged once here.
    pub fn with_presets(
        source: Source,
        turn: Option<Preset>,
        required: Vec<Preset>,
    ) -> Arc<EnginePort> {
        let mut presets = Presets {
            turn: turn.as_ref().map(|p| p.name.clone()),
            by_name: HashMap::new(),
        };
        for preset in turn.into_iter().chain(required) {
            if let Some(lost) = preset_losses(&preset) {
                crate::log::log(format!("engine: preset {} {lost}", preset.name));
            }
            presets.by_name.insert(preset.name.clone(), preset);
        }
        Arc::new(EnginePort {
            source,
            conn: Mutex::new(None),
            shared: Arc::new(Shared {
                state: Mutex::new(State::default()),
                changed: Condvar::new(),
                sink: Mutex::new(None),
                log: Mutex::new(None),
            }),
            presets: Mutex::new(presets),
        })
    }

    /// The preset a session starts with: the one it names (required: never a
    /// session without it), else the turn preset.
    fn preset_for(&self, spec: &SessionSpec) -> Result<Option<Preset>, String> {
        let presets = lock(&self.presets);
        match &spec.preset {
            Some(name) => presets.by_name.get(name).cloned().map(Some).ok_or_else(|| {
                format!(
                    "the preset {name} is not installed, and this session never starts without it"
                )
            }),
            None => Ok(presets
                .turn
                .as_ref()
                .and_then(|name| presets.by_name.get(name))
                .cloned()),
        }
    }

    /// Creates the thread of a session that starts with `preset` (None: the
    /// harness's own configuration), then tags it.
    fn create(&self, spec: &SessionSpec, preset: Option<&Preset>) -> Result<String, String> {
        if spec.peer.is_some() {
            return Err("the engine port runs sessions on this machine only".into());
        }
        let (options, dropped) = session_options(spec, preset);
        if !dropped.is_empty() {
            self.shared.log(&format!(
                "engine: session {} starts without {}",
                spec.name,
                dropped.join("; ")
            ));
        }
        let tags = self.create_tags(spec);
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
            "sessionOptions": options,
            // In the `thread.created` event itself: the thread is a Chief
            // thread (hidden from the person's lists) from its first event.
            "tags": tags,
        }))
        .map_err(|e| format!("creating session {}: {e}", spec.name))?;
        self.watch(&thread)?;
        Ok(thread)
    }

    /// A session's tags as engine tags (`k=v`): the spec's, its name and its
    /// harness. A tag the engine cannot hold (over 512 characters, a control
    /// character, past the 32nd) is left out, and host.log says so.
    fn create_tags(&self, spec: &SessionSpec) -> Vec<String> {
        let mut tags = spec.tags.clone();
        tags.insert(NAME_TAG.to_owned(), spec.name.clone());
        tags.insert(HARNESS_TAG.to_owned(), spec.harness.clone());
        // The Chief's own tag first, so the cap never drops it.
        let mut order: Vec<(&String, &String)> = tags.iter().collect();
        order.sort_by_key(|(k, _)| !k.starts_with(crate::acpmux::CHIEF_TAG));
        let mut out = Vec::new();
        for (k, v) in order {
            let tag = format!("{k}={v}");
            let why = if tag.chars().count() > TAG_MAX || tag.chars().any(char::is_control) {
                Some(format!(
                    "longer than {TAG_MAX} characters, or a control character"
                ))
            } else if out.len() >= TAGS_MAX {
                Some(format!("past the engine's {TAGS_MAX} tags"))
            } else {
                None
            };
            match why {
                Some(why) => self.shared.log(&format!(
                    "engine: session {} goes without tag {k} ({why})",
                    spec.name
                )),
                None => out.push(tag),
            }
        }
        out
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
        self.shared
            .log(&format!("engine connected at {}", endpoint.ws_base));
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
        self.conn()?.call("orchestration.dispatchCommand", command)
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
            let id = if driver == "codex" {
                "reasoningEffort"
            } else {
                "effort"
            };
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
        lock(&self.shared.state).projects.insert(id.clone(), root);
        Ok(id)
    }

    fn summary(&self, id: &str) -> Option<SessionSummary> {
        let state = lock(&self.shared.state);
        let row = state.rows.get(id)?;
        Some(summary_of(row, &state.projects))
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
            Err(format!(
                "{} did not answer in {} s",
                port.describe(),
                wait.as_secs()
            ))
        }
    }

    /// Every live session's summary.
    pub fn sessions(&self) -> Result<Vec<SessionSummary>, String> {
        self.conn()?;
        let state = lock(&self.shared.state);
        Ok(state
            .rows
            .values()
            .map(|row| summary_of(row, &state.projects))
            .collect())
    }

    /// The permission requests `session` waits on: (permission id, ACP request).
    pub fn pending(&self, session: &str) -> Result<Vec<(String, Value)>, String> {
        self.watch(session)?;
        Ok(lock(&self.shared.state)
            .threads
            .get(session)
            .map(|t| {
                t.pending
                    .iter()
                    .map(|(k, v)| (k.clone(), v.clone()))
                    .collect()
            })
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
        match self
            .send_message(session, blocks, prompt_id, mode, None)?
            .recv()
        {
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
            state.prompts.insert(
                prompt_id.to_owned(),
                (session.to_owned(), message_id.clone()),
            );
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
                    .values()
                    .map(|row| summary_of(row, &state.projects))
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
                    let mut summary = summary_of(row, &state.projects);
                    if archived {
                        summary.status = SessionStatus::Closed;
                    }
                    let unwatched = state
                        .threads
                        .get(id)
                        .is_none_or(|t| t.subscription.is_none());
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
                    let mut summary = summary_of(&row, &state.projects);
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
        "claudeAgent" => (
            "claude",
            cmux_chief::policy::harness::CLAUDE_STDIO.to_owned(),
        ),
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
fn summary_of(row: &Value, projects: &HashMap<String, String>) -> SessionSummary {
    let mut tags = BTreeMap::new();
    for tag in row["tags"].as_array().into_iter().flatten() {
        if let Some((k, v)) = tag.as_str().and_then(|t| t.split_once('=')) {
            tags.insert(k.to_owned(), v.to_owned());
        }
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
    let last_message = row["latestVisibleMessage"]
        .as_object()
        .map(|m| LastMessage {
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
                    parts.push(format!(
                        "[{}]({uri})",
                        block["name"].as_str().unwrap_or(uri)
                    ));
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
        let preset = self.preset_for(spec)?;
        self.create(spec, preset.as_ref())
    }

    /// No preset: a session on a harness of its own (brain/chief_inbox.rs).
    fn new_plain_session(&self, spec: &SessionSpec) -> Result<String, String> {
        self.create(spec, None)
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
            .filter(|(_, row)| summary_of(row, &state.projects).name == name)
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
            .values()
            .map(|row| summary_of(row, &state.projects).name)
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
        self.dispatch(command)
            .map(|_| ())
            .map_err(|e| format!("cancel: {e}"))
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

    /// Presets live in this port; every one it was given is "installed".
    fn preset_installed(&self, preset: &str) -> Option<bool> {
        Some(lock(&self.presets).by_name.contains_key(preset))
    }

    /// A preset with a system prompt starts its sessions with it
    /// (`sessionOptions.systemPrompt`, mode `replace`): the cached layout.
    fn system_prompt(&self, preset: &str) -> bool {
        lock(&self.presets)
            .by_name
            .get(preset)
            .is_some_and(|p| p.system_prompt.is_some())
    }

    /// Sessions that start after it use the new text (empty: none).
    fn set_system_prompt(&self, preset: &str, text: &str) -> Result<(), String> {
        if text.chars().count() > SYSTEM_PROMPT_MAX {
            return Err(format!(
                "the system prompt of preset {preset} is longer than the engine's {SYSTEM_PROMPT_MAX} characters"
            ));
        }
        match lock(&self.presets).by_name.get_mut(preset) {
            Some(p) if p.system_prompt.is_some() => {
                p.system_prompt = Some(text.to_owned());
                Ok(())
            }
            Some(_) => Err(format!("the preset {preset} has no system prompt")),
            None => Err(format!("the preset {preset} is not installed")),
        }
    }

    /// The engine has no folder trust: nothing to record.
    fn trust_folder(&self, _cwd: &std::path::Path) -> Result<(), String> {
        Ok(())
    }
}

/// Whether the engine takes `key` in `sessionOptions.environment`.
fn env_key_allowed(key: &str) -> bool {
    let mut chars = key.chars();
    chars.next().is_some_and(|c| c.is_ascii_uppercase())
        && key.len() <= 128
        && key
            .chars()
            .all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || c == '_')
        && !key.starts_with("CMUX_ENGINE_")
        && !ENV_REFUSED.contains(&key)
        && ENV_PREFIXES.iter().any(|p| key.starts_with(p))
}

fn env_value_allowed(value: &str) -> bool {
    value.chars().count() <= ENV_VALUE_MAX && !value.contains('\0')
}

/// A preset's Claude Code args as engine session options: the flags the
/// engine takes, and the words it does not.
#[derive(Default)]
struct ClaudeArgs {
    setting_sources: Option<Vec<String>>,
    tools: Option<Vec<String>>,
    allowed: Option<Vec<String>>,
    disallowed: Option<Vec<String>>,
    lost: Vec<String>,
}

impl ClaudeArgs {
    fn parse(args: &[String]) -> ClaudeArgs {
        let mut out = ClaudeArgs::default();
        let mut words = args.iter();
        while let Some(word) = words.next() {
            let (flag, inline) = match word.split_once('=') {
                Some((f, v)) if f.starts_with("--") => (f, Some(v.to_owned())),
                _ => (word.as_str(), None),
            };
            let slot = match flag {
                "--setting-sources" => &mut out.setting_sources,
                "--tools" => &mut out.tools,
                "--allowedTools" | "--allowed-tools" => &mut out.allowed,
                "--disallowedTools" | "--disallowed-tools" => &mut out.disallowed,
                _ => {
                    out.lost.push(word.clone());
                    continue;
                }
            };
            let Some(value) = inline.or_else(|| words.next().cloned()) else {
                out.lost.push(word.clone());
                continue;
            };
            // Claude Code's lists: comma separated (a rule like `Bash(git *)`
            // holds a space); `--tools ""` is no built-in at all.
            let list: Vec<String> = value
                .split(',')
                .map(str::trim)
                .filter(|t| !t.is_empty())
                .map(str::to_owned)
                .collect();
            slot.get_or_insert_with(Vec::new).extend(list);
        }
        if let Some(sources) = out.setting_sources.as_mut() {
            sources.retain(|s| matches!(s.as_str(), "user" | "project" | "local"));
        }
        out
    }
}

/// What `preset` holds that a session on the engine goes without: env names
/// the engine refuses and Claude Code args it has no option for. None: nothing.
fn preset_losses(preset: &Preset) -> Option<String> {
    let mut lost = String::new();
    let env: Vec<&str> = preset
        .env
        .iter()
        .filter(|(k, v)| !env_key_allowed(k) || !env_value_allowed(v))
        .map(|(k, _)| k.as_str())
        .collect();
    if !env.is_empty() {
        let _ = write!(lost, "env {env:?}");
    }
    let args = ClaudeArgs::parse(&preset.args).lost;
    if !args.is_empty() {
        if !lost.is_empty() {
            lost.push_str(", ");
        }
        let _ = write!(lost, "args {args:?}");
    }
    (!lost.is_empty()).then(|| format!("goes without {lost} on the engine"))
}

/// `thread.create.sessionOptions` for a session of `spec` that starts with
/// `preset`, and what it goes without (names only, never values).
fn session_options(spec: &SessionSpec, preset: Option<&Preset>) -> (Value, Vec<String>) {
    let mut options = serde_json::Map::new();
    let mut dropped = Vec::new();
    if let Some(text) = preset
        .and_then(|p| p.system_prompt.as_deref())
        .filter(|t| !t.trim().is_empty())
    {
        // acpmux passed the preset's text as `--system-prompt-file`: it
        // replaces Claude Code's own prompt.
        options.insert(
            "systemPrompt".into(),
            json!({"mode": "replace", "text": text}),
        );
    }
    // The preset's env (what it cannot carry is logged at `with_presets`),
    // then the session's own over it.
    let mut env = serde_json::Map::new();
    let preset_env = preset.into_iter().flat_map(|p| &p.env);
    for (k, v) in preset_env.filter(|(k, v)| env_key_allowed(k) && env_value_allowed(v)) {
        env.insert(k.clone(), json!(v));
    }
    for (k, v) in &spec.env {
        if env_key_allowed(k) && env_value_allowed(v) {
            env.insert(k.clone(), json!(v));
        } else {
            env.remove(k);
            dropped.push(format!("env {k}"));
        }
    }
    while env.len() > ENV_MAX_KEYS {
        if let Some(k) = env.keys().next_back().cloned() {
            env.remove(&k);
            dropped.push(format!("env {k} (over {ENV_MAX_KEYS} names)"));
        }
    }
    if !env.is_empty() {
        options.insert("environment".into(), Value::Object(env));
    }
    let args = preset
        .map(|p| ClaudeArgs::parse(&p.args))
        .unwrap_or_default();
    let sources = args
        .setting_sources
        .unwrap_or_else(|| DEFAULT_SETTING_SOURCES.map(str::to_owned).to_vec());
    options.insert("settingSources".into(), json!(sources));
    for (key, list) in [
        ("tools", args.tools),
        ("allowedTools", args.allowed),
        ("disallowedTools", args.disallowed),
    ] {
        if let Some(list) = list {
            options.insert(key.into(), json!(list));
        }
    }
    if let Some(goal) = spec
        .stop_condition
        .as_deref()
        .map(str::trim)
        .filter(|g| !g.is_empty())
    {
        let goal: String = goal.chars().take(STOP_CONDITION_MAX).collect();
        if goal.len() < spec.stop_condition.as_deref().map_or(0, |g| g.trim().len()) {
            dropped.push(format!(
                "the end of its stop condition (over {STOP_CONDITION_MAX} characters)"
            ));
        }
        options.insert("stopCondition".into(), json!(goal.trim_end()));
    }
    (Value::Object(options), dropped)
}
