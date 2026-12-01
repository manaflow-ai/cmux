//! The phone's ACP channel over one already authenticated Cloud daemon carrier.
//! Native surface ids never come from the phone. Discovery binds them to the
//! VM's stored agent tabs; pages and records retain their original ACP sequence
//! numbers. This adapter grants no approval, mode, filesystem or process API.
//!
//! `session/new` starts a Claude chat on the machine's own acpmux the way the
//! Mac does: a `registry:` agent tab in the machine's first workspace (one is
//! made when there is none), then `agent-session-start` with no folder (the
//! machine makes the chat's own folder) and policy `ask`. The phone names no
//! folder, harness other than Claude, model, MCP server, mode or policy.

use cmux_deadline::IdleDeadline;
use serde_json::{Value, json};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::time::{Duration, Instant};

const MAX_PENDING: usize = 32;
const MAX_SESSIONS: usize = 1024;
const DEADLINE: Duration = Duration::from_secs(15);
/// acpmux may start the agent process first (the phone's Mac `session/new` allows 90 s).
const START_DEADLINE: Duration = Duration::from_secs(90);
/// A prompt waits for acpmux's acceptance up to 30 s on the machine (cmux-tui
/// `agent_session_attach.rs` PROMPT_ACCEPT_TIMEOUT: a chat started a moment before is slow to
/// accept its first prompt), so the phone waits past that, never giving up on a prompt the
/// machine still takes.
///
/// It is a silence bound, not a total: every update the chat streams on the prompt's tab
/// restarts it, so a prompt whose chat keeps moving is never failed. Leo, 2026-11-24: "10s
/// timeout for messages being sendsble is a shame. if it's making good progress, it shiukd be
/// allowed to keep going?" No total cap: the pending slot is bounded by [`MAX_PENDING`] and
/// freed when the channel ends ([`Adapter::abandon`]).
const PROMPT_DEADLINE: Duration = Duration::from_secs(35);
/// The only agent a phone starts on a Cloud machine: its default mode asks before acting,
/// so the prompt preflight below admits the new chat.
const PHONE_START_HARNESS: &str = "claude";

#[derive(Default)]
pub struct Effects {
    pub to_phone: Vec<Value>,
    pub to_native: Vec<Value>,
}

struct Tab {
    surface: u64,
    summary: Value,
}

enum Reply {
    Directory,
    /// A request for a chat this adapter did not know: the directory read again by itself, then
    /// the request taken once more ([`Adapter::phone`]).
    Rediscover {
        request: Value,
    },
    Page {
        session: String,
        surface: u64,
        info: bool,
    },
    Prepare {
        session: String,
        surface: u64,
        command: Value,
        kind: Simple,
    },
    Simple {
        session: String,
        surface: u64,
        kind: Simple,
    },
    /// `session/new`: the tree, then (when it has no workspace) a new one, the tab, the start.
    NewTree,
    NewWorkspace {
        registry: String,
    },
    NewTab,
    Start {
        surface: u64,
    },
}

#[derive(Clone, Copy)]
enum Simple {
    Prompt,
    Cancel,
    Detach,
    Events,
}

struct Pending {
    phone_id: Option<Value>,
    reply: Reply,
    /// Ends this long after the call, or after the last update on the prompt's tab.
    deadline: IdleDeadline<Instant>,
}

pub struct Adapter {
    next: u64,
    pending: HashMap<u64, Pending>,
    tabs: BTreeMap<String, Tab>,
    surface_sessions: HashMap<u64, String>,
    attached: HashSet<u64>,
}

impl Adapter {
    // Machine/team authorization belongs to the service's fresh app snapshot,
    // and the native daemon's authenticated connection. Neither is an ACP arg.
    pub fn new(_machine: String, _team: String) -> Self {
        Self {
            next: 0,
            pending: HashMap::new(),
            tabs: BTreeMap::new(),
            surface_sessions: HashMap::new(),
            attached: HashSet::new(),
        }
    }

    fn call(&mut self, command: Value, phone_id: Option<Value>, reply: Reply) -> Effects {
        self.call_at(Instant::now(), command, phone_id, reply)
    }

    fn call_at(
        &mut self,
        now: Instant,
        mut command: Value,
        phone_id: Option<Value>,
        reply: Reply,
    ) -> Effects {
        if self.pending.len() >= MAX_PENDING {
            return error(phone_id, -32000, "Too many Cloud chat requests");
        }
        if phone_id.is_some() && self.pending.values().any(|p| p.phone_id == phone_id) {
            return error(phone_id, -32600, "ACP request id is already pending");
        }
        let deadline = match reply {
            Reply::Start { .. } => START_DEADLINE,
            Reply::Simple { kind: Simple::Prompt, .. } => PROMPT_DEADLINE,
            _ => DEADLINE,
        };
        self.next += 1;
        set_field(&mut command, "id", json!(self.next));
        let deadline = IdleDeadline::new_at(now, deadline, None);
        self.pending.insert(self.next, Pending { phone_id, reply, deadline });
        Effects { to_native: vec![command], ..Effects::default() }
    }

    pub fn phone(&mut self, request: Value) -> Result<Effects, String> {
        self.phone_after(request, false)
    }

    /// [`Self::phone`]; `rediscovered`: the directory was just read again for this request.
    fn phone_after(&mut self, request: Value, rediscovered: bool) -> Result<Effects, String> {
        let object = request.as_object().ok_or("ACP request must be an object")?;
        let id = object.get("id").cloned();
        if id.as_ref().is_some_and(|v| !v.is_string() && !v.is_number()) {
            return Err("ACP request id must be a string or number".into());
        }
        let method =
            object.get("method").and_then(Value::as_str).ok_or("ACP request has no method")?;
        let empty = json!({});
        let params = object.get("params").unwrap_or(&empty);
        if !params.is_object() {
            return Ok(error(id, -32602, "ACP params must be an object"));
        }
        match method {
            "initialize" => {
                return Ok(answer(
                    id,
                    json!({"protocolVersion":1,
                "serverInfo":{"name":"cmux-cloud","version":env!("CARGO_PKG_VERSION")},
                "_meta":{"acpmux":{"fullAccess":false}}}),
                ));
            }
            "_acpmux/watch" | "_acpmux/sessions" => {
                if params.get("cursor").is_some() {
                    return Ok(error(id, -32602, "Cloud session list has no continuation cursor"));
                }
                return Ok(self.call(json!({"cmd":"list-workspaces"}), id, Reply::Directory));
            }
            "session/new" => {
                if let Some(refusal) = new_session_refusal(params) {
                    return Ok(error(id, -32602, refusal));
                }
                return Ok(self.call(json!({"cmd":"list-workspaces"}), id, Reply::NewTree));
            }
            "_acpmux/attach" | "_acpmux/events" | "_acpmux/info" | "_acpmux/detach"
            | "session/prompt" | "session/cancel" => {}
            _ => {
                return Ok(error(
                    id,
                    -32601,
                    "This action is not supported by the Cloud chat relay",
                ));
            }
        }
        let Some(session) = params.get("sessionId").and_then(Value::as_str) else {
            return Ok(error(id, -32602, "sessionId is required"));
        };
        let Some(tab) = self.tabs.get(session) else {
            if !rediscovered {
                // A chat started since the phone's last directory read: read it again by itself.
                let request = request.clone();
                return Ok(self.call(
                    json!({"cmd":"list-workspaces"}),
                    id,
                    Reply::Rediscover { request },
                ));
            }
            return Ok(error(
                id,
                -32000,
                "Cloud chat is not in this machine's directory, read again just now",
            ));
        };
        let surface = tab.surface;
        if method == "_acpmux/attach" || method == "_acpmux/info" {
            let mut command = page_command("agent-session-attach", surface, params);
            let info = method == "_acpmux/info";
            if info {
                set_field(&mut command, "limit", json!(1));
            }
            return Ok(self.call(
                command,
                id,
                Reply::Page { session: session.into(), surface, info },
            ));
        }
        let (command, kind) = match method {
            "_acpmux/events" => {
                (page_command("agent-session-events", surface, params), Simple::Events)
            }
            "_acpmux/detach" => {
                (json!({"cmd":"agent-session-detach","surface":surface}), Simple::Detach)
            }
            "session/cancel" => {
                (json!({"cmd":"agent-session-cancel","surface":surface}), Simple::Cancel)
            }
            "session/prompt" => {
                let Some(blocks) = params.get("prompt").and_then(Value::as_array) else {
                    return Ok(error(id, -32602, "A text prompt is required"));
                };
                let mut text = String::new();
                for block in blocks {
                    if block.get("type").and_then(Value::as_str) != Some("text") {
                        return Ok(error(
                            id,
                            -32602,
                            "Cloud relay currently supports text prompts",
                        ));
                    }
                    let Some(part) = block.get("text").and_then(Value::as_str) else {
                        return Ok(error(id, -32602, "Invalid text prompt"));
                    };
                    text.push_str(part);
                }
                let Some(prompt) = params
                    .pointer("/_meta/acpmux/promptId")
                    .and_then(Value::as_str)
                    .filter(|p| !p.is_empty() && p.len() <= 160)
                else {
                    return Ok(error(id, -32602, "A stable promptId is required"));
                };
                if text.trim().is_empty() {
                    return Ok(error(id, -32602, "A text prompt is required"));
                }
                // The relay can't steer: a steer runs after the turn, as acpmux runs one an agent
                // can't steer, so the phone's Send never loses a message to a running Cloud turn.
                // Only a prompt that must steer or not run is refused.
                if params.pointer("/_meta/acpmux/steerOnly") == Some(&json!(true)) {
                    return Ok(error(
                        id,
                        -32602,
                        "Steering is not supported by the Cloud chat relay",
                    ));
                }
                (
                    json!({"cmd":"agent-session-prompt","surface":surface,"prompt_id":prompt,"text":text}),
                    Simple::Prompt,
                )
            }
            _ => {
                return Ok(error(
                    id,
                    -32601,
                    "This action is not supported by the Cloud chat relay",
                ));
            }
        };
        // Always read current mode/policy immediately before prompting. A cached
        // attachment can outlive a mode change made on the Mac.
        if matches!(kind, Simple::Prompt)
            || (!self.attached.contains(&surface) && !matches!(kind, Simple::Detach))
        {
            return Ok(self.call(
                json!({"cmd":"agent-session-attach","surface":surface,"limit":1}),
                id,
                Reply::Prepare { session: session.into(), surface, command, kind },
            ));
        }
        Ok(self.call(command, id, Reply::Simple { session: session.into(), surface, kind }))
    }

    /// Takes a directory read: the tabs it names, and a detach for each attached surface that
    /// no longer names the same chat.
    fn note_directory(&mut self, data: &Value) -> Result<Effects, String> {
        let tabs = discover(data)?;
        let next: HashMap<_, _> =
            tabs.iter().map(|(session, tab)| (tab.surface, session.clone())).collect();
        let stale: Vec<_> = self
            .attached
            .iter()
            .copied()
            .filter(|surface| self.surface_sessions.get(surface) != next.get(surface))
            .collect();
        let mut effects = Effects::default();
        for surface in stale {
            self.attached.remove(&surface);
            effects.to_native.push(json!({"cmd":"agent-session-detach","surface":surface}));
        }
        self.surface_sessions = next;
        self.tabs = tabs;
        Ok(effects)
    }

    pub fn native(&mut self, response: Value) -> Result<Effects, String> {
        self.native_at(Instant::now(), response)
    }

    fn native_at(&mut self, now: Instant, response: Value) -> Result<Effects, String> {
        if response.get("event").is_some() {
            return self.event(now, response);
        }
        let Some(id) = response.get("id").and_then(Value::as_u64) else {
            return Ok(Effects::default());
        };
        let Some(pending) = self.pending.remove(&id) else {
            return Ok(Effects::default());
        };
        if response.get("ok") != Some(&json!(true)) {
            let message = response
                .get("error")
                .and_then(Value::as_str)
                .unwrap_or("Cloud daemon refused the request");
            let mut out = error(pending.phone_id, -32000, message);
            // A start the machine refused leaves no empty chat tab behind.
            if let Reply::Start { surface } = pending.reply {
                out.to_native.push(json!({"cmd":"close-surface","surface":surface}));
            }
            return Ok(out);
        }
        let data = response.get("data").cloned().unwrap_or_else(|| json!({}));
        let phone = pending.phone_id;
        match pending.reply {
            Reply::Rediscover { request } => {
                let mut effects = self.note_directory(&data)?;
                let again = self.phone_after(request, true)?;
                effects.to_phone.extend(again.to_phone);
                effects.to_native.extend(again.to_native);
                Ok(effects)
            }
            Reply::Directory => {
                let mut reply = self.note_directory(&data)?;
                let summaries = self.tabs.values().map(|t| t.summary.clone()).collect::<Vec<_>>();
                reply.to_phone.extend(answer(phone, json!({"sessions":summaries})).to_phone);
                Ok(reply)
            }
            Reply::Page { session, surface, info } => {
                if self.surface_sessions.get(&surface) != Some(&session)
                    || data.pointer("/session/sessionId").and_then(Value::as_str)
                        != Some(session.as_str())
                {
                    return Ok(error(phone, -32000, "Cloud tab no longer names the selected chat"));
                }
                self.attached.insert(surface);
                if let Some(tab) = self.tabs.get_mut(&session) {
                    tab.summary = field(&data, "session");
                }
                Ok(answer(phone, if info { field(&data, "session") } else { data }))
            }
            Reply::Prepare { session, surface, command, kind } => {
                if self.surface_sessions.get(&surface) != Some(&session)
                    || data.pointer("/session/sessionId").and_then(Value::as_str)
                        != Some(session.as_str())
                {
                    return Ok(error(phone, -32000, "Cloud tab no longer names the selected chat"));
                }
                self.attached.insert(surface);
                if matches!(kind, Simple::Prompt) && !phone_prompt_mode(&field(&data, "session")) {
                    return Ok(error(
                        phone,
                        -32000,
                        "Cloud phone prompts require an asking agent mode and permission policy",
                    ));
                }
                Ok(self.call_at(now, command, phone, Reply::Simple { session, surface, kind }))
            }
            Reply::NewTree => {
                let Some(registry) =
                    data.get("registry_id").and_then(Value::as_str).filter(|r| !r.is_empty())
                else {
                    return Ok(error(
                        phone,
                        -32000,
                        "Cloud machine did not name its workspace store",
                    ));
                };
                let registry = registry.to_owned();
                match chat_workspace(&data) {
                    Some(workspace) => Ok(self.new_tab(phone, &registry, workspace)),
                    None => Ok(self.call(
                        json!({"cmd":"create-workspace"}),
                        phone,
                        Reply::NewWorkspace { registry },
                    )),
                }
            }
            Reply::NewWorkspace { registry } => match data.get("workspace").and_then(Value::as_u64)
            {
                Some(workspace) => Ok(self.new_tab(phone, &registry, workspace)),
                None => Ok(error(phone, -32000, "Cloud machine did not make a workspace")),
            },
            Reply::NewTab => {
                let Some(surface) = data.get("surface").and_then(Value::as_u64) else {
                    return Ok(error(phone, -32000, "Cloud machine did not make the chat tab"));
                };
                // The machine's own acpmux starts the chat with policy `ask`, in a folder it
                // makes for it; the owner word lets it start on this owned machine at all.
                let start = json!({"cmd":"agent-session-start","surface":surface,
                    "harness":PHONE_START_HARNESS,"vm_kind":"owner"});
                Ok(self.call(start, phone, Reply::Start { surface }))
            }
            Reply::Start { surface } => {
                let Some(session) = data
                    .get("session")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty() && s.len() <= 160)
                else {
                    return Ok(error(phone, -32000, "Cloud machine did not start the chat"));
                };
                // The directory refuses a machine past MAX_SESSIONS chats; a start past it would
                // drop this channel at the next refresh, so it closes its tab instead.
                if self.tabs.len() >= MAX_SESSIONS && !self.tabs.contains_key(session) {
                    let mut out = error(phone, -32000, "Cloud machine has too many chats");
                    out.to_native.push(json!({"cmd":"close-surface","surface":surface}));
                    return Ok(out);
                }
                let summary = json!({"sessionId":session,"name":"","harness":PHONE_START_HARNESS,
                    "updatedAt":now_ms()});
                self.tabs.insert(session.to_owned(), Tab { surface, summary: summary.clone() });
                self.surface_sessions.insert(surface, session.to_owned());
                // The phone lists the chat now, before its next directory read.
                let listed = json!({"jsonrpc":"2.0","method":"_acpmux/session_changed",
                    "params":{"sessionId":session,"session":summary,"kind":"created"}});
                let mut out = answer(phone, json!({"sessionId":session}));
                out.to_phone.insert(0, listed);
                Ok(out)
            }
            Reply::Simple { session, surface, kind } => {
                if matches!(kind, Simple::Detach) {
                    self.attached.remove(&surface);
                }
                if matches!(kind, Simple::Prompt) {
                    // Native prompt replies only after durable prompt_accepted, not turn end.
                    let accepted = json!({"jsonrpc":"2.0","method":"_acpmux/prompt_accepted","params":{
                        "sessionId":session,"promptId":field(&data, "prompt_id"),"turnId":field(&data, "turn_id"),"queued":field(&data, "queued")}});
                    let mut result = answer(phone, json!({}));
                    result.to_phone.insert(0, accepted);
                    Ok(result)
                } else {
                    Ok(answer(phone, data))
                }
            }
        }
    }

    fn event(&mut self, now: Instant, event: Value) -> Result<Effects, String> {
        let Some(surface) = event.get("surface").and_then(Value::as_u64) else {
            return Ok(Effects::default());
        };
        let Some(session) = self.surface_sessions.get(&surface) else {
            return Ok(Effects::default());
        };
        // The chat on this tab moved: a prompt waiting on it is making progress, so its silence
        // bound starts again.
        for pending in self.pending.values_mut() {
            if let Reply::Simple { surface: waiting, kind: Simple::Prompt, .. } = pending.reply
                && waiting == surface
            {
                pending.deadline.progressed_at(now);
            }
        }
        let (method, field) = match event.get("event").and_then(Value::as_str) {
            Some("agent-session-record") => ("_acpmux/event", "record"),
            Some("agent-session-permission") => ("_acpmux/permission_pending", "request"),
            Some("agent-session-changed") => ("_acpmux/session_changed", "change"),
            Some("agent-session-closed") => {
                self.attached.remove(&surface);
                return Ok(Effects {
                    to_phone: vec![json!({"jsonrpc":"2.0","method":"_acpmux/lagged","params":{}})],
                    ..Effects::default()
                });
            }
            _ => return Ok(Effects::default()),
        };
        let Some(params) = event.get(field) else {
            return Err("Invalid Cloud event".into());
        };
        let event_session = params
            .get("sessionId")
            .or_else(|| params.pointer("/session/sessionId"))
            .and_then(Value::as_str);
        if event_session != Some(session.as_str()) {
            return Ok(Effects::default());
        }
        Ok(Effects {
            to_phone: vec![json!({"jsonrpc":"2.0","method":method,"params":params})],
            ..Effects::default()
        })
    }

    /// The phone left: every start still waiting closes its empty tab, since no one will open it.
    pub fn abandon(&mut self) -> Effects {
        let mut out = Effects::default();
        for (_, pending) in self.pending.drain() {
            if let Reply::Start { surface } = pending.reply {
                out.to_native.push(json!({"cmd":"close-surface","surface":surface}));
            }
        }
        out
    }

    pub fn expire(&mut self) -> Effects {
        self.expire_at(Instant::now())
    }

    fn expire_at(&mut self, now: Instant) -> Effects {
        let expired = self
            .pending
            .iter()
            .filter(|(_, p)| p.deadline.stalled_at(now).is_some())
            .map(|(id, _)| *id)
            .collect::<Vec<_>>();
        let mut out = Effects::default();
        for id in expired {
            if let Some(pending) = self.pending.remove(&id) {
                out.to_phone.extend(
                    error(pending.phone_id, -32000, "Cloud chat request timed out").to_phone,
                );
                // A start that never answered leaves no empty chat tab behind either.
                if let Reply::Start { surface } = pending.reply {
                    out.to_native.push(json!({"cmd":"close-surface","surface":surface}));
                }
            }
        }
        out
    }
}

impl Adapter {
    fn new_tab(&mut self, phone: Option<Value>, registry: &str, workspace: u64) -> Effects {
        let tab = json!({"cmd":"new-conversation-tab","workspace":workspace,
            "agent_session":{"host":format!("registry:{registry}"),"harness":PHONE_START_HARNESS}});
        self.call(tab, phone, Reply::NewTab)
    }
}

/// Why a phone `session/new` is refused, if it is: it may carry only the ACP fields a client
/// always sends (`cwd` is ignored, `mcpServers` must be empty) and acpmux's `harness` and
/// `policy` when they name Claude and `ask`.
fn new_session_refusal(params: &Value) -> Option<&'static str> {
    let object = params.as_object()?;
    if object.keys().any(|key| !matches!(key.as_str(), "cwd" | "mcpServers" | "_meta")) {
        return Some("Cloud chats from a phone take no other options");
    }
    if object.get("mcpServers").is_some_and(|m| m.as_array().is_none_or(|m| !m.is_empty())) {
        return Some("Cloud chats from a phone take no MCP servers");
    }
    if object
        .get("_meta")
        .is_some_and(|m| m.as_object().is_none_or(|m| m.keys().any(|k| k != "acpmux")))
    {
        return Some("Cloud chats from a phone take no other options");
    }
    let acpmux = params.pointer("/_meta/acpmux");
    if acpmux.is_some_and(|a| {
        a.as_object().is_none_or(|a| a.keys().any(|k| !matches!(k.as_str(), "harness" | "policy")))
    }) {
        return Some("Cloud chats from a phone take no other options");
    }
    let harness = acpmux.and_then(|a| a.get("harness"));
    if harness.is_some_and(|h| h.as_str() != Some(PHONE_START_HARNESS)) {
        return Some("A phone starts Claude chats on a Cloud machine");
    }
    let policy = acpmux.and_then(|a| a.get("policy"));
    if policy.is_some_and(|p| p.as_str() != Some("ask")) {
        return Some("Cloud chats from a phone ask before acting");
    }
    None
}

/// The workspace a phone's new chat goes in: the active ordinary workspace (`kind` `normal`, or
/// none from an older daemon), else the first ordinary one; a home or app workspace is skipped.
fn chat_workspace(tree: &Value) -> Option<u64> {
    let ordinary = tree
        .get("workspaces")?
        .as_array()?
        .iter()
        .filter(|w| w.get("kind").is_none_or(|k| k.is_null() || k == "normal"))
        .collect::<Vec<_>>();
    ordinary
        .iter()
        .find(|w| w.get("active") == Some(&json!(true)))
        .or_else(|| ordinary.first())
        .and_then(|w| w.get("id")?.as_u64())
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
}

/// Reads one object field without `Value`'s indexing, `Null` when absent.
fn field(value: &Value, key: &str) -> Value {
    value.get(key).cloned().unwrap_or(Value::Null)
}

/// Writes one object field; a non-object value is left as it is.
fn set_field(value: &mut Value, key: &str, entry: Value) {
    if let Some(map) = value.as_object_mut() {
        map.insert(key.to_owned(), entry);
    }
}

fn page_command(cmd: &str, surface: u64, params: &Value) -> Value {
    let mut out = json!({"cmd":cmd,"surface":surface});
    for (from, to) in [
        ("afterSeq", "after_seq"),
        ("beforeSeq", "before_seq"),
        ("limit", "limit"),
        ("kinds", "kinds"),
    ] {
        if let Some(value) = params.get(from) {
            set_field(&mut out, to, value.clone());
        }
    }
    out
}

fn discover(data: &Value) -> Result<BTreeMap<String, Tab>, String> {
    let workspaces = data
        .get("workspaces")
        .and_then(Value::as_array)
        .ok_or("Cloud directory has no workspace list")?;
    let mut out = BTreeMap::<String, Tab>::new();
    for workspace in workspaces {
        for screen in workspace.get("screens").and_then(Value::as_array).into_iter().flatten() {
            for pane in screen.get("panes").and_then(Value::as_array).into_iter().flatten() {
                for tab in pane.get("tabs").and_then(Value::as_array).into_iter().flatten() {
                    let Some(surface) = tab.get("surface").and_then(Value::as_u64) else {
                        continue;
                    };
                    let Some(agent) = tab.pointer("/conversation/agent_session") else {
                        continue;
                    };
                    let Some(session) =
                        agent.get("session").and_then(Value::as_str).filter(|s| !s.is_empty())
                    else {
                        continue;
                    };
                    if session.len() > 160 {
                        return Err("Invalid Cloud session identity".into());
                    }
                    if out.len() >= MAX_SESSIONS && !out.contains_key(session) {
                        return Err("Cloud directory exceeds session limit".into());
                    }
                    let summary = json!({"sessionId":session,"name":tab.get("name").and_then(Value::as_str)
                        .or_else(|| tab.get("title").and_then(Value::as_str)).unwrap_or(session),
                        "harness":agent.get("harness").and_then(Value::as_str).unwrap_or("agent")});
                    // The same chat may have multiple tabs; choose one deterministically.
                    if out.get(session).is_none_or(|old| surface < old.surface) {
                        out.insert(session.into(), Tab { surface, summary });
                    }
                }
            }
        }
    }
    Ok(out)
}

// A fail-closed preflight, not the VM's authorization boundary: the VM must
// enforce the mobile restriction atomically at dispatch and throughout the turn.
// In particular a Codex mode name cannot establish which bridge profile runs.
fn phone_prompt_mode(session: &Value) -> bool {
    let family = session
        .get("family")
        .and_then(Value::as_str)
        .or_else(|| session.get("harness").and_then(Value::as_str));
    let mode = session.get("currentModeId").and_then(Value::as_str);
    matches!(
        (family, mode),
        (Some("claude"), Some("default" | "plan")) | (Some("codex"), Some("ask"))
    ) && session.pointer("/enforcement/policy").and_then(Value::as_str) == Some("ask")
}

fn answer(id: Option<Value>, result: Value) -> Effects {
    Effects {
        to_phone: id
            .map(|id| json!({"jsonrpc":"2.0","id":id,"result":result}))
            .into_iter()
            .collect(),
        ..Effects::default()
    }
}

fn error(id: Option<Value>, code: i32, message: &str) -> Effects {
    Effects {
        to_phone: id
            .map(|id| json!({"jsonrpc":"2.0","id":id,"error":{"code":code,"message":message}}))
            .into_iter()
            .collect(),
        ..Effects::default()
    }
}

#[cfg(test)]
#[path = "adapter_tests.rs"]
mod tests;
