//! Widget push, the Mac's half (PROTOCOL.md "Widget push", `widget-push-v1`): Home Screen
//! agent widgets follow this Mac while the phone's app is closed.
//!
//! The notifier's watchers already read what a widget shows, the same data the phone reads over
//! its link: the daemon's tree (`list-workspaces`), its agents (`list-agents`, `agent-changed`),
//! acpmux's sessions (`_acpmux/watch`: status, open asks, last lines, titles) and every
//! notification the notifier reports. They hand it to a [`Feed`]; [`run`] builds the widget
//! slice from it (`build`, the phone's own `AgentWidgetsBridge.snapshot` mapping, read from the
//! Mac's data), seals it to each paired phone's push key (`seal.rs`, context
//! [`crate::seal::widget_context`]), signs each box with this Mac's identity key, and puts it to
//! the Worker (`PUT /v1/devices/:macId/widget-snapshot`), at most 8 boxes per request.
//!
//! Pacing ([`Pacer`]): at most one slice per 20 s, trailing edge, so the last state always goes
//! out; a change that needs the person (an agent becomes `waiting`, a question or permission
//! arrives) goes at once with `urgent: true`; nothing when nothing a widget reads changed (the
//! slice compared without `seq` and `takenAt`). A 404 (`widget_push.off`, or a Worker without
//! the route) stops it for an hour; `widgetPhones: 0` sends only urgent changes for an hour.
//!
//! On by default (the Worker answers 404 while its `WIDGET_PUSH` is off, which costs one request
//! an hour); `CMUX_MOBILE_WIDGET_PUSH=0` turns it off. It rides the notifier's watchers, so
//! `CMUX_MOBILE_PUSH=0` turns it off too, and it needs a supervised hostd (the identity key and
//! the paired phones). A chat the person did not expose (`SessionExposure`) never appears:
//! acpmux traffic is filtered before the watchers see it, its tab is left out, and its
//! notifications follow the notifier's own rule.

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use cmux_mobile_link::api::{ApiClient, ApiError, NotifyEvent};
use serde::Serialize;
use serde_json::{Map, Value, json};
use tokio::sync::watch;

use crate::auth::Tokens;
use crate::control::SessionExposure;
use crate::pairing::{DeviceTrust, MacIdentity};
use crate::push_keys::PushKeys;

/// The most workspaces, agents and notifications one slice keeps, newest first.
pub const MAX_WORKSPACES: usize = 40;
pub const MAX_AGENTS: usize = 40;
pub const MAX_NOTIFICATIONS: usize = 20;
/// An agent's `lastMessage` and a notification's `body`, in characters.
pub const MAX_TEXT: usize = 200;
/// The Worker's limit for one box, in base64url characters.
pub const MAX_BOX_CHARS: usize = 49_152;
/// The most plaintext one box holds: its bytes less the version, the ephemeral point, the
/// nonce and the tag.
pub const MAX_BOX_PLAINTEXT: usize = MAX_BOX_CHARS * 3 / 4 - (1 + 65 + 12 + 16);
/// The most boxes one request carries; more phones take more requests with the same `seq`.
pub const MAX_BOXES_PER_REQUEST: usize = 8;
/// At most one slice per this, except urgent changes.
pub const SEND_EVERY: Duration = Duration::from_secs(20);
/// How long a 404 (`widget_push.off`) stops it.
pub const OFF_FOR: Duration = Duration::from_secs(3600);
/// How long `widgetPhones: 0` keeps it to urgent changes.
pub const QUIET_FOR: Duration = Duration::from_secs(3600);
/// The longest wait after failed sends (doubling from [`SEND_EVERY`]).
const RETRY_MAX: Duration = Duration::from_secs(600);
/// Agents per workspace, as the phone's own snapshot keeps.
const AGENTS_PER_WORKSPACE: usize = 12;
/// acpmux sessions remembered at most; past it they are relearned from the next change.
const SESSIONS_LIMIT: usize = 4096;
/// The header around the lists (`v`, `mac`, `macName`, `seq`, `takenAt`), at most.
const HEADER_BYTES: usize = 512;

/// Whether widget push is on (`CMUX_MOBILE_WIDGET_PUSH=0` turns it off).
pub fn enabled() -> bool {
    std::env::var("CMUX_MOBILE_WIDGET_PUSH").map(|v| v.trim() != "0").unwrap_or(true)
}

/// `CmuxWidgetSnapshot.Workspace` (`CmuxMobileWidgets/WidgetSpec.swift`). An optional field
/// is left out when it has no value; Swift's `decodeIfPresent` reads that as nil.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Workspace {
    pub id: String,
    pub name: String,
    pub mac: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    pub unread: u32,
    pub agents: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub updated_at: Option<String>,
}

/// `CmuxWidgetSnapshot.Agent`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Agent {
    pub id: String,
    pub name: String,
    /// `claude`, `codex`, `chief` or `other`.
    pub kind: String,
    /// `running`, `waiting`, `idle`, `done` or `failed`.
    pub state: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub workspace: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mac: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_message: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub updated_at: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
}

/// `CmuxWidgetSnapshot.Notification`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Notification {
    pub id: String,
    pub title: String,
    pub body: String,
    /// `question`, `permission`, `completed`, `failed` or `info`.
    pub kind: String,
    pub at: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
}

/// What a widget reads: the slice without `v`, `mac`, `macName`, `seq` and `takenAt`. Two equal
/// contents send nothing.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
pub struct Content {
    pub workspaces: Vec<Workspace>,
    pub agents: Vec<Agent>,
    pub notifications: Vec<Notification>,
}

/// The slice's plaintext: `{"v": 1, "mac", "macName", "seq", "takenAt", "workspaces", "agents",
/// "notifications"}`.
pub fn plaintext(mac: &str, mac_name: &str, seq: u64, taken_at_secs: u64, content: &Content) -> String {
    let mut slice = Map::new();
    slice.insert("v".into(), json!(1));
    slice.insert("mac".into(), json!(mac));
    slice.insert("macName".into(), json!(mac_name));
    slice.insert("seq".into(), json!(seq));
    slice.insert("takenAt".into(), json!(crate::timeline::iso8601_seconds(taken_at_secs)));
    if let Ok(Value::Object(lists)) = serde_json::to_value(content) {
        slice.extend(lists);
    }
    Value::Object(slice).to_string()
}

/// `content` cut until its slice fits one box: the oldest of the longest list goes first.
pub fn fit(content: &mut Content) {
    let size = |c: &Content| serde_json::to_string(c).map_or(0, |s| s.len()) + HEADER_BYTES;
    while size(content) > MAX_BOX_PLAINTEXT {
        let lists = [content.workspaces.len(), content.agents.len(), content.notifications.len()];
        let longest = (0..3).max_by_key(|&i| lists[i]).unwrap_or(0);
        if lists[longest] == 0 {
            break;
        }
        match longest {
            0 => {
                content.workspaces.pop();
            }
            1 => {
                content.agents.pop();
            }
            _ => {
                content.notifications.pop();
            }
        }
    }
}

/// Whether `next` needs the person, against what went out last: an agent that is `waiting` now
/// and was not, or a question or permission that is new.
pub fn urgent(previous: Option<&Content>, next: &Content) -> bool {
    let waiting_before: HashSet<&str> = previous
        .map(|p| p.agents.iter().filter(|a| a.state == "waiting").map(|a| a.id.as_str()).collect())
        .unwrap_or_default();
    let asks_before: HashSet<&str> =
        previous.map(|p| p.notifications.iter().map(|n| n.id.as_str()).collect()).unwrap_or_default();
    next.agents.iter().any(|a| a.state == "waiting" && !waiting_before.contains(a.id.as_str()))
        || next.notifications.iter().any(|n| {
            matches!(n.kind.as_str(), "question" | "permission") && !asks_before.contains(n.id.as_str())
        })
}

/// What a surface's agent reports (`list-agents`, `agent-changed`).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
struct SurfaceAgent {
    state: String,
    agent: Option<String>,
    updated_ms: Option<u64>,
}

/// What a widget reads of one acpmux session.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
struct Session {
    harness: String,
    status: String,
    pending: bool,
    chat_name: Option<String>,
    last_line: Option<String>,
    updated_ms: Option<u64>,
    last_turn: Option<String>,
}

/// One notification the notifier reported, and when.
#[derive(Debug, Clone)]
struct Note {
    event: NotifyEvent,
    at_secs: u64,
}

/// The data a slice is built from, as the watchers last saw it.
#[derive(Debug, Default)]
struct Sources {
    tree: Option<Arc<Value>>,
    surfaces: HashMap<u64, SurfaceAgent>,
    sessions: HashMap<String, Session>,
    /// Newest last, at most [`MAX_NOTIFICATIONS`] after filtering, so a few more.
    notes: VecDeque<Note>,
}

/// Notes kept: a margin over the slice's 20 for those a chat's exposure hides.
const NOTES_KEPT: usize = 4 * MAX_NOTIFICATIONS;

/// What the watchers feed the widget sender; it wakes [`run`] on each change.
#[derive(Debug, Default)]
pub struct Feed {
    sources: Mutex<Sources>,
    changed: tokio::sync::Notify,
}

impl Feed {
    fn with<R>(&self, apply: impl FnOnce(&mut Sources) -> R) -> R {
        let result = apply(&mut self.sources.lock().unwrap_or_else(PoisonError::into_inner));
        self.changed.notify_one();
        result
    }

    /// Waits for the next change (one stored wake when it came before).
    pub async fn changed(&self) {
        self.changed.notified().await;
    }

    /// A `list-workspaces` reply.
    pub fn set_tree(&self, reply: &Value) {
        if reply.get("ok").and_then(Value::as_bool) == Some(false) {
            return;
        }
        let data = reply.get("data").unwrap_or(reply).clone();
        self.with(|s| s.tree = Some(Arc::new(data)));
    }

    /// A `list-agents` reply: every surface's agent.
    pub fn set_agents(&self, reply: &Value) {
        if reply.get("ok").and_then(Value::as_bool) == Some(false) {
            return;
        }
        let data = reply.get("data").unwrap_or(reply);
        let Some(rows) = data.get("agents").and_then(Value::as_array) else { return };
        let surfaces: HashMap<u64, SurfaceAgent> = rows.iter().filter_map(surface_agent).collect();
        self.with(|s| s.surfaces = surfaces);
    }

    /// A daemon event; only `agent-changed` is read.
    pub fn daemon_event(&self, event: &Value) {
        if event.get("event").and_then(Value::as_str) != Some("agent-changed") {
            return;
        }
        let Some((surface, agent)) = surface_agent(event) else { return };
        self.with(|s| {
            s.surfaces.insert(surface, agent);
        });
    }

    /// The sessions of an `_acpmux/watch` result or a later page of its list.
    pub fn acpmux_sessions(&self, result: &Value) {
        let Some(rows) = result.get("sessions").and_then(Value::as_array) else { return };
        if rows.is_empty() {
            return;
        }
        self.with(|s| {
            for row in rows {
                apply_session(s, row, None);
            }
        });
    }

    /// One acpmux notification: a session's row, or a new ask.
    pub fn acpmux_message(&self, message: &Value) {
        let Some(params) = message.get("params") else { return };
        match message.get("method").and_then(Value::as_str) {
            Some("_acpmux/session_changed") => {
                let Some(row) = params.get("session") else { return };
                let kind = params.get("kind").and_then(Value::as_str);
                self.with(|s| apply_session(s, row, kind));
            }
            Some("_acpmux/permission_pending") => {
                let Some(id) = params.get("sessionId").and_then(Value::as_str) else { return };
                self.with(|s| s.sessions.entry(id.to_owned()).or_default().pending = true);
            }
            _ => {}
        }
    }

    /// A notification the notifier reported (before it asks whether a phone wants its kind:
    /// a widget shows them all).
    pub fn note(&self, event: &NotifyEvent) {
        self.note_at(event, crate::mailbox::now());
    }

    /// [`Self::note`] at `at_secs` (Unix seconds). The same event again keeps its first time.
    pub fn note_at(&self, event: &NotifyEvent, at_secs: u64) {
        self.with(|s| {
            if s.notes.iter().any(|n| n.event.event_id == event.event_id) {
                return;
            }
            s.notes.push_back(Note { event: event.clone(), at_secs });
            while s.notes.len() > NOTES_KEPT {
                s.notes.pop_front();
            }
        });
    }

    /// The content a slice carries now.
    pub fn content(&self, mac_name: &str, exposure: &SessionExposure) -> Content {
        build(&self.sources.lock().unwrap_or_else(PoisonError::into_inner), mac_name, exposure)
    }
}

fn surface_agent(row: &Value) -> Option<(u64, SurfaceAgent)> {
    let surface = row.get("surface")?.as_u64()?;
    Some((
        surface,
        SurfaceAgent {
            state: row.get("state").and_then(Value::as_str).unwrap_or("unknown").to_owned(),
            agent: row.get("agent").and_then(Value::as_str).filter(|a| !a.is_empty()).map(str::to_owned),
            updated_ms: row.get("updated_at_ms").and_then(Value::as_u64).filter(|&ms| ms > 0),
        },
    ))
}

/// A session row (`_acpmux/session_changed` `kind` when it came as one).
fn apply_session(sources: &mut Sources, row: &Value, kind: Option<&str>) {
    let Some(id) = row.get("sessionId").and_then(Value::as_str) else { return };
    if kind == Some("purged") {
        sources.sessions.remove(id);
        return;
    }
    if sources.sessions.len() >= SESSIONS_LIMIT && !sources.sessions.contains_key(id) {
        sources.sessions.clear();
    }
    let text = |key: &str| row.get(key).and_then(Value::as_str).filter(|t| !t.trim().is_empty());
    let old = sources.sessions.get(id).cloned().unwrap_or_default();
    let pending = match row.get("pendingPermissions").and_then(Value::as_u64) {
        Some(n) => n > 0,
        None if kind == Some("permission_resolved") => false,
        None => old.pending,
    };
    let harness = text("harness").unwrap_or("agent").to_owned();
    let session = Session {
        chat_name: chat_name(text("title"), text("titleSource"), text("name"), &harness),
        harness,
        status: text("status").unwrap_or("idle").to_owned(),
        pending,
        last_line: text("preview").and_then(|p| crate::notify_content::tail(p).pop()),
        updated_ms: row.get("updatedAt").and_then(Value::as_u64).filter(|&ms| ms > 0),
        last_turn: row.pointer("/lastTurn/status").and_then(Value::as_str).map(str::to_owned),
    };
    if !pending {
        // An answered ask is done: the phone's Feed drops it the same way.
        sources.notes.retain(|n| {
            !(matches!(n.event.kind.as_str(), "question" | "permission")
                && n.event.session_id.as_deref() == Some(id))
        });
    }
    sources.sessions.insert(id.to_owned(), session);
}

/// The chat's own name (the phone's `AcpmuxSession.chatName`): a real title, else a name a
/// person or launcher gave it; never a prompt, a Chief's `optchat-` id or `<harness>-3`.
fn chat_name(title: Option<&str>, source: Option<&str>, name: Option<&str>, harness: &str) -> Option<String> {
    if let (Some(title), Some(source)) = (title, source)
        && matches!(source, "harness" | "generated" | "adopted" | "kept")
    {
        return Some(title.trim().to_owned());
    }
    let name = name?.trim();
    if name.starts_with("optchat-") {
        return None;
    }
    let bare = name.rsplit('/').next().unwrap_or(name);
    let mut parts = bare.split('-');
    let first = parts.next().unwrap_or("").to_ascii_lowercase();
    let harness = harness.to_ascii_lowercase();
    let digits = |p: &str| !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit());
    if (first == harness || harness.starts_with(&format!("{first}-")))
        && parts.all(|p| p == "fork" || digits(p))
    {
        return None;
    }
    let words: Vec<&str> = bare.split(['-', '_', '.']).collect();
    if words.len() > 1 && words.last().is_some_and(|w| digits(w)) {
        return None;
    }
    if words.iter().any(|w| {
        w.len() >= 6 && w.bytes().all(|b| b.is_ascii_hexdigit()) && w.bytes().any(|b| b.is_ascii_digit())
    }) {
        return None;
    }
    Some(name.to_owned())
}

/// `claude`, `codex`, `chief` or `other` from a harness or agent name.
fn agent_kind(harness: &str) -> &'static str {
    let harness = harness.to_ascii_lowercase();
    if harness.contains("claude") {
        "claude"
    } else if harness.contains("codex") {
        "codex"
    } else if harness.contains("chief") {
        "chief"
    } else {
        "other"
    }
}

/// What a list calls an agent with no name (the phone's `DaemonTree.agentName`).
fn agent_name(harness: &str) -> String {
    match harness {
        "claude" => "Claude".into(),
        "codex" => "Codex".into(),
        _ => {
            let mut chars = harness.chars();
            chars.next().map(|c| c.to_uppercase().chain(chars).collect()).unwrap_or_else(|| "Agent".into())
        }
    }
}

/// `~/` for paths under a home directory (the phone's `DaemonTree.abbreviated`).
fn abbreviated(path: &str) -> Option<String> {
    if path.is_empty() {
        return None;
    }
    let parts: Vec<&str> = path.split('/').collect();
    if parts.len() >= 3 && (parts[1] == "Users" || parts[1] == "home") {
        let rest = parts[3..].join("/");
        return Some(if rest.is_empty() { "~".into() } else { format!("~/{rest}") });
    }
    Some(path.to_owned())
}

/// The Mac's Homes (the phone's `DaemonTree.isHomeRow`): never workspace rows.
fn is_home_row(ws: &Value) -> bool {
    if ws.get("kind").and_then(Value::as_str) == Some("home") {
        return true;
    }
    each(ws, "screens").flat_map(|s| each(s, "panes")).any(|pane| {
        pane.get("tabs").and_then(Value::as_array).and_then(|t| t.first()).is_some_and(|first| {
            first.get("kind").and_then(Value::as_str) == Some("conversation")
                && first.pointer("/conversation/page").and_then(Value::as_str) == Some("home-dock")
        })
    })
}

fn each<'a>(value: &'a Value, key: &str) -> impl Iterator<Item = &'a Value> {
    value.get(key).and_then(Value::as_array).into_iter().flatten()
}

fn nonempty<'a>(value: &'a Value, key: &str) -> Option<&'a str> {
    value.get(key).and_then(Value::as_str).filter(|t| !t.trim().is_empty())
}

/// `cmux://tab/<tab_…>` for a tab with a resource id, as the phone links a tab.
fn tab_url(tab: &Value) -> Option<String> {
    nonempty(tab, "tab_resource_id").filter(|id| id.starts_with("tab_")).map(|id| format!("cmux://tab/{id}"))
}

fn iso_ms(ms: u64) -> String {
    crate::timeline::iso8601_seconds(ms / 1000)
}

/// The slice's content from `sources`: the phone's `AgentWidgetsBridge.snapshot` mapping, from
/// the Mac's own tree, agents, acpmux sessions and notifications.
fn build(sources: &Sources, mac_name: &str, exposure: &SessionExposure) -> Content {
    let mut workspaces: Vec<(Option<u64>, Workspace)> = Vec::new();
    let mut agents: Vec<(Option<u64>, Agent)> = Vec::new();
    let mut urls: HashMap<String, String> = HashMap::new();
    let empty = Value::Null;
    let tree = sources.tree.as_deref().unwrap_or(&empty);
    for ws in each(tree, "workspaces") {
        let home = is_home_row(ws);
        let Some(key) = nonempty(ws, "key")
            .map(str::to_owned)
            .or_else(|| ws.get("id").and_then(Value::as_u64).map(|n| format!("w{n}")))
        else {
            continue;
        };
        let mut front: Option<&Value> = None;
        let mut first: Option<&Value> = None;
        let mut updated: Option<u64> = None;
        let mut rows: Vec<(Option<u64>, Agent)> = Vec::new();
        for screen in each(ws, "screens") {
            let active = screen.get("active").and_then(Value::as_bool) == Some(true);
            let active_pane = screen.get("active_pane").and_then(Value::as_u64);
            for pane in each(screen, "panes") {
                let pane_id = pane.get("id").and_then(Value::as_u64);
                let active_tab = pane.get("active_tab").and_then(Value::as_u64);
                for (index, tab) in each(pane, "tabs").enumerate() {
                    let Some(surface) = tab.get("surface").and_then(Value::as_u64) else { continue };
                    let kind = tab.get("kind").and_then(Value::as_str).unwrap_or("");
                    let dead = tab.get("dead").and_then(Value::as_bool) == Some(true);
                    if dead && kind != "pty" {
                        continue;
                    }
                    first.get_or_insert(tab);
                    if active && pane_id == active_pane && active_tab == Some(index as u64) {
                        front = Some(tab);
                    }
                    if let Some(url) = tab_url(tab) {
                        urls.insert(format!("s{surface}"), url);
                    }
                    let state = if dead { None } else { sources.surfaces.get(&surface) };
                    let reported = state.and_then(|s| s.updated_ms);
                    updated = updated.max(reported);
                    let Some((at, agent)) = tab_agent(tab, surface, state, sources, exposure) else {
                        continue;
                    };
                    updated = updated.max(at);
                    rows.push((at, agent));
                }
            }
        }
        if home {
            continue;
        }
        let source = front.or(first);
        let name = nonempty(ws, "name");
        let default_name = name.is_none_or(|n| {
            n.strip_prefix("workspace-")
                .is_some_and(|d| !d.is_empty() && d.bytes().all(|b| b.is_ascii_digit()))
        });
        let chat = source
            .filter(|_| default_name)
            .filter(|tab| {
                tab.get("kind").and_then(Value::as_str) == Some("conversation")
                    && nonempty(tab, "name").is_none()
            })
            .and_then(|tab| tab.pointer("/conversation/agent_session/session").and_then(Value::as_str))
            .filter(|session| !exposure.blocked.contains(*session))
            .and_then(|session| sources.sessions.get(session)?.chat_name.clone());
        let title = nonempty(ws, "title").map(str::to_owned).or(chat).or(name.map(str::to_owned));
        let unread = ws.get("unread_count").and_then(Value::as_u64).unwrap_or(0) > 0
            || ws.get("marked_unread").and_then(Value::as_bool) == Some(true);
        let count = rows.len();
        let workspace_name = crate::notify::label(title.as_deref().unwrap_or("Workspace"), 80);
        for (at, mut agent) in rows.into_iter().take(AGENTS_PER_WORKSPACE) {
            agent.workspace = Some(workspace_name.clone());
            agents.push((at, agent));
        }
        workspaces.push((
            updated,
            Workspace {
                id: key,
                name: workspace_name,
                mac: mac_name.to_owned(),
                branch: source.and_then(|t| nonempty(t, "git_branch")).map(|b| crate::notify::label(b, 120)),
                unread: u32::from(unread),
                agents: u32::try_from(count).unwrap_or(u32::MAX),
                updated_at: updated.map(iso_ms),
            },
        ));
    }
    // Newest first; the tree's order among equals (and for those with no time, last).
    let newest = |a: &Option<u64>, b: &Option<u64>| b.cmp(a);
    workspaces.sort_by(|a, b| newest(&a.0, &b.0));
    agents.sort_by(|a, b| newest(&a.0, &b.0));
    let notifications = sources
        .notes
        .iter()
        .rev()
        .filter(|n| crate::notify::exposure_allows(exposure, &n.event))
        .take(MAX_NOTIFICATIONS)
        .map(|n| notification(n, &urls))
        .collect();
    let mut content = Content {
        workspaces: workspaces.into_iter().take(MAX_WORKSPACES).map(|(_, w)| w).collect(),
        agents: agents.into_iter().take(MAX_AGENTS).map(|(_, a)| a).collect(),
        notifications,
    };
    for agent in &mut content.agents {
        agent.mac = Some(mac_name.to_owned());
    }
    fit(&mut content);
    content
}

/// One tab as a widget agent (with its time), or `None` for a tab that runs no agent (the
/// phone's `agentTabs`: an agent chat, or a terminal whose agent works or waits).
fn tab_agent(
    tab: &Value,
    surface: u64,
    state: Option<&SurfaceAgent>,
    sources: &Sources,
    exposure: &SessionExposure,
) -> Option<(Option<u64>, Agent)> {
    let reported = match state.map(|s| s.state.as_str()) {
        Some("blocked") => Some("waiting"),
        Some("working") => Some("running"),
        _ => None,
    };
    let title = nonempty(tab, "name")
        .or_else(|| nonempty(tab, "title").filter(|t| *t != "about:blank"))
        .map(str::to_owned);
    let updated = state.and_then(|s| s.updated_ms);
    let agent = |name: String, kind: &str, state: &str, last: Option<String>, at: Option<u64>| Agent {
        id: format!("s{surface}"),
        name: crate::notify::label(&name, 80),
        kind: agent_kind(kind).to_owned(),
        state: state.to_owned(),
        workspace: None,
        mac: None,
        last_message: last.map(|l| crate::notify::text_label(&l, MAX_TEXT)).filter(|l| !l.is_empty()),
        updated_at: at.map(iso_ms),
        url: tab_url(tab),
    };
    match tab.get("kind").and_then(Value::as_str) {
        Some("pty" | "remote-terminal") => {
            let status = reported?;
            let harness = state.and_then(|s| s.agent.clone()).unwrap_or_else(|| "other".into());
            let last = tab.get("cwd").and_then(Value::as_str).and_then(abbreviated);
            Some((
                updated,
                agent(title.unwrap_or_else(|| "Terminal".into()), &harness, status, last, updated),
            ))
        }
        Some("conversation") => {
            if tab.pointer("/conversation/page").and_then(Value::as_str) == Some("phone") {
                return None;
            }
            let binding = tab.pointer("/conversation/agent_session")?;
            let id = binding.get("session").and_then(Value::as_str);
            if id.is_some_and(|id| exposure.blocked.contains(id)) {
                return None;
            }
            let session = id.and_then(|id| sources.sessions.get(id));
            let harness = binding
                .get("harness")
                .and_then(Value::as_str)
                .or(session.map(|s| s.harness.as_str()))
                .unwrap_or("agent")
                .to_owned();
            let status = match (reported, session) {
                (_, Some(s)) if s.pending => "waiting",
                (Some(status), _) => status,
                (None, Some(s)) if matches!(s.status.as_str(), "running" | "working" | "busy") => "running",
                (None, Some(s)) if s.status == "waiting" => "waiting",
                (None, Some(s)) if s.last_turn.as_deref() == Some("failed") => "failed",
                (None, Some(s)) if s.last_turn.as_deref() == Some("completed") => "done",
                _ => "idle",
            };
            let name = title
                .or_else(|| session.and_then(|s| s.chat_name.clone()))
                .unwrap_or_else(|| agent_name(&harness));
            let at = updated.max(session.and_then(|s| s.updated_ms));
            Some((at, agent(name, &harness, status, session.and_then(|s| s.last_line.clone()), at)))
        }
        _ => None,
    }
}

/// A reported notification as the widget shows it (the phone's Feed item mapping).
fn notification(note: &Note, urls: &HashMap<String, String>) -> Notification {
    let event = &note.event;
    let kind = match event.kind.as_str() {
        "question" => "question",
        "permission" => "permission",
        "completed" => "completed",
        "failed" => "failed",
        _ => "info",
    };
    let text: Vec<&str> = [event.title.as_deref(), event.body.as_deref()]
        .into_iter()
        .flatten()
        .filter(|t| !t.trim().is_empty())
        .collect();
    let body =
        if text.is_empty() { event.tail.last().cloned().unwrap_or_default() } else { text.join(" — ") };
    let title = event.agent.as_deref().or(event.workspace.as_deref()).unwrap_or("cmux");
    Notification {
        id: event.event_id.clone(),
        title: crate::notify::label(title, 80),
        body: crate::notify::text_label(&body, MAX_TEXT),
        kind: kind.to_owned(),
        at: crate::timeline::iso8601_seconds(note.at_secs),
        url: event.tab_id.as_ref().and_then(|tab| urls.get(tab).cloned()),
    }
}

/// The request bodies for one slice, sealed for `phones` (`(phone, push key)`): at most
/// [`MAX_BOXES_PER_REQUEST`] boxes each, all with `seq`. A phone whose key is not a point, or
/// whose box would be over the limit, is left out.
pub fn bodies(
    plaintext: &str,
    mac: &str,
    identity: &MacIdentity,
    phones: &[(String, String)],
    seq: u64,
    urgent: bool,
) -> Vec<Value> {
    let mut sealed: Vec<(String, Value)> = Vec::with_capacity(phones.len());
    for (phone, push_key) in phones {
        let Ok(key) = crate::seal::public_key_hex(push_key) else { continue };
        let context = crate::seal::widget_context(mac, phone, seq);
        let Ok(boxed) = crate::seal::seal(&key, &context, plaintext.as_bytes()) else { continue };
        if boxed.len() > MAX_BOX_CHARS {
            tracing::warn!(phone, len = boxed.len(), "a widget slice is over the box limit; skipped");
            continue;
        }
        let Some(sig) = identity.sign(&crate::seal::widget_signature_message(mac, phone, seq, &boxed)) else {
            continue;
        };
        sealed.push((phone.clone(), json!({"box": boxed, "sig": sig})));
    }
    sealed
        .chunks(MAX_BOXES_PER_REQUEST)
        .map(|chunk| {
            json!({"seq": seq, "urgent": urgent,
                   "sealed": Value::Object(chunk.iter().cloned().collect())})
        })
        .collect()
}

/// What the sender does now.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Decision {
    /// Nothing a widget reads changed since the last slice that went out.
    Skip,
    /// Look again then (the 20 s window, a pause, or a retry).
    WaitUntil(Instant),
    Send {
        urgent: bool,
    },
}

/// How a slice's requests went.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    /// Every request was taken; the most `widgetPhones` any answer named.
    Stored { widget_phones: u64 },
    /// A 404: the Worker has widget push off.
    Off,
    /// Any other failure: the slice goes again later.
    Failed,
}

/// The sender's pacing, on a clock it is given (tests pass their own instants).
#[derive(Debug, Default)]
pub struct Pacer {
    last: Option<Content>,
    last_at: Option<Instant>,
    off_until: Option<Instant>,
    quiet_until: Option<Instant>,
    retry_at: Option<Instant>,
    failures: u32,
    seq: u64,
}

impl Pacer {
    /// What to do with `content` at `now`.
    pub fn decide(&self, now: Instant, content: &Content) -> Decision {
        if self.last.as_ref() == Some(content) {
            return Decision::Skip;
        }
        for until in [self.off_until, self.retry_at].into_iter().flatten() {
            if now < until {
                return Decision::WaitUntil(until);
            }
        }
        if urgent(self.last.as_ref(), content) {
            return Decision::Send { urgent: true };
        }
        if let Some(until) = self.quiet_until.filter(|&t| now < t) {
            return Decision::WaitUntil(until);
        }
        if let Some(due) = self.last_at.map(|at| at + SEND_EVERY).filter(|&due| now < due) {
            return Decision::WaitUntil(due);
        }
        Decision::Send { urgent: false }
    }

    /// The next `seq`: Unix milliseconds, always greater than the last.
    pub fn next_seq(&mut self, now_ms: u64) -> u64 {
        self.seq = now_ms.max(self.seq + 1);
        self.seq
    }

    /// `content` was sent at `now` and went as `outcome`.
    pub fn sent(&mut self, now: Instant, content: Content, outcome: Outcome) {
        self.last_at = Some(now);
        match outcome {
            Outcome::Stored { widget_phones } => {
                self.last = Some(content);
                self.failures = 0;
                self.retry_at = None;
                self.off_until = None;
                self.quiet_until = (widget_phones == 0).then(|| now + QUIET_FOR);
            }
            Outcome::Off => self.off_until = Some(now + OFF_FOR),
            Outcome::Failed => {
                self.failures = self.failures.saturating_add(1);
                let wait =
                    SEND_EVERY.saturating_mul(1 << self.failures.saturating_sub(1).min(8)).min(RETRY_MAX);
                self.retry_at = Some(now + wait);
            }
        }
    }
}

/// The outcome of a slice's answers.
pub fn outcome(answers: &[Result<Value, ApiError>]) -> Outcome {
    if answers.iter().any(|a| matches!(a, Err(ApiError::Status { status: 404, .. }))) {
        return Outcome::Off;
    }
    if answers.iter().any(Result::is_err) {
        return Outcome::Failed;
    }
    // An answer without `widgetPhones` says nothing about phones: not a quiet hour.
    let phones = answers
        .iter()
        .filter_map(|a| a.as_ref().ok())
        .map(|a| a.get("widgetPhones").and_then(Value::as_u64).unwrap_or(1))
        .max()
        .unwrap_or(1);
    Outcome::Stored { widget_phones: phones }
}

/// What the widget sender needs.
pub struct Sender {
    pub feed: Arc<Feed>,
    pub base_url: String,
    pub build_space: Option<cmux_mobile_link::BuildSpace>,
    /// This Mac's device id.
    pub mac: String,
    /// The name the phone shows for this Mac (its registration name).
    pub mac_name: String,
    pub tokens: Arc<Tokens>,
    pub identity: watch::Receiver<Option<MacIdentity>>,
    pub trust: watch::Receiver<Option<DeviceTrust>>,
    pub push_keys: Arc<PushKeys>,
    pub session_exposure: Option<watch::Receiver<SessionExposure>>,
}

/// Waits for `receiver`'s next change; forever once its sender is gone.
async fn next_change<T>(receiver: &mut Option<watch::Receiver<T>>) {
    let Some(live) = receiver.as_mut() else { return std::future::pending().await };
    if live.changed().await.is_err() {
        *receiver = None;
        std::future::pending::<()>().await;
    }
}

/// Runs until the process stops: build, pace, seal and put this Mac's widget slice.
pub async fn run(sender: Sender) {
    let Sender {
        feed,
        base_url,
        build_space,
        mac,
        mac_name,
        tokens,
        identity,
        trust,
        push_keys,
        session_exposure,
    } = sender;
    let http = ApiClient::http_client();
    let mut pacer = Pacer::default();
    let mut wake: Option<tokio::time::Instant> = None;
    let (mut identity_rx, mut trust_rx, mut exposure_rx) =
        (Some(identity.clone()), Some(trust.clone()), session_exposure.clone());
    let exposure_now = || session_exposure.as_ref().map(|e| e.borrow().clone()).unwrap_or_default();
    loop {
        tokio::select! {
            () = feed.changed() => {}
            () = next_change(&mut identity_rx) => {}
            () = next_change(&mut trust_rx) => {}
            () = next_change(&mut exposure_rx) => {}
            () = async {
                match wake {
                    Some(at) => tokio::time::sleep_until(at).await,
                    None => std::future::pending().await,
                }
            } => {}
        }
        wake = None;
        let exposure = exposure_now();
        if !exposure.available {
            continue;
        }
        let content = feed.content(&mac_name, &exposure);
        let urgent = match pacer.decide(Instant::now(), &content) {
            Decision::Skip => continue,
            Decision::WaitUntil(at) => {
                wake = Some(tokio::time::Instant::from_std(at));
                continue;
            }
            Decision::Send { urgent } => urgent,
        };
        let Some(key) = identity.borrow().clone() else { continue };
        let phones = match trust.borrow().clone() {
            Some(trust) => push_keys.for_paired(&trust),
            None => continue,
        };
        if phones.is_empty() {
            continue;
        }
        let token = match tokens.access_token().await {
            Ok(token) => token,
            Err(error) => {
                tracing::debug!("no access token for a widget slice ({error:#})");
                pacer.sent(Instant::now(), content, Outcome::Failed);
                wake = Some(tokio::time::Instant::now() + SEND_EVERY);
                continue;
            }
        };
        // Built again after the wait: a chat turned off meanwhile is not in it.
        let exposure = exposure_now();
        if !exposure.available {
            continue;
        }
        let content = feed.content(&mac_name, &exposure);
        let now_ms = u64::try_from(
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap_or_default()
                .as_millis(),
        )
        .unwrap_or(0);
        let seq = pacer.next_seq(now_ms);
        let text = plaintext(&mac, &mac_name, seq, now_ms / 1000, &content);
        let requests = bodies(&text, &mac, &key, &phones, seq, urgent);
        let api = ApiClient::with_http(&base_url, &token, http.clone()).with_build_space(build_space.clone());
        let mut answers = Vec::with_capacity(requests.len());
        for body in &requests {
            let answer = api.put_widget_snapshot(&mac, body).await;
            let stop = matches!(answer, Err(ApiError::Status { status: 404, .. }));
            answers.push(answer);
            if stop {
                break;
            }
        }
        let result = outcome(&answers);
        match result {
            Outcome::Stored { widget_phones } => {
                tracing::debug!(seq, urgent, phones = phones.len(), widget_phones, "widget slice put");
            }
            Outcome::Off => tracing::info!("widget push is off on the service; asking again in an hour"),
            Outcome::Failed => tracing::warn!(seq, "widget slice put failed"),
        }
        pacer.sent(Instant::now(), content, result);
        // Look again at once: a change during the send, or a retry's time.
        wake = Some(tokio::time::Instant::now());
    }
}

#[cfg(test)]
#[path = "widget_push_tests.rs"]
mod tests;
