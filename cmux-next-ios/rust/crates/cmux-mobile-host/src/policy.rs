//! The `daemon` service's line filter: a Rust mirror of
//! `Packages/macOS/CmuxNext/Sources/CmuxNextMobile/DaemonLane/DaemonLanePolicy.swift`.
//! Keep the two lists identical; a command the daemon adds later is refused
//! until it is reviewed and added in both places.

use std::collections::{BTreeSet, HashSet};
use std::sync::LazyLock;

use serde_json::{Map, Value, json};

/// Largest request line the phone may send (the daemon's WebSocket frame cap).
pub const MAXIMUM_LINE_BYTES: usize = 4 * 1024 * 1024;

/// Commands a phone may send.
pub static ALLOWED_COMMANDS: LazyLock<HashSet<&'static str>> = LazyLock::new(|| {
    [
        // Session and discovery (read-only).
        "identify",
        "ping",
        "server-stats",
        "set-client-info",
        "list-clients",
        "list-workspaces",
        "list-workspace-groups",
        "list-tab-groups",
        "list-saved-tab-groups",
        "list-notifications",
        // The person's own sidebar order (`profiles-v1`): read only.
        "list-personal",
        "list-agents",
        "list-terminals",
        "resolve-terminal",
        "process-info",
        "machine-usage",
        "machine-listening-tcp",
        "ids",
        "export-layout",
        "subscribe",
        "terminal-events",
        "wait-for",
        // Terminal streams and input.
        "attach-surface",
        "vt-state",
        "read-screen",
        "read-scrollback",
        // Cmd-F over the same scrollback `read-scrollback` returns (read-only).
        "terminal-find",
        "scroll-surface",
        "send",
        "send-key",
        "copy",
        "clear-history",
        "set-terminal-idle-policy",
        "get-cell-pixels",
        "set-cell-pixels",
        // Geometry: per-client leases, released when the phone goes away.
        "set-client-sizing",
        "resize-surface",
        "release-surface-size",
        "resize-attached-view",
        "release-attached-view-size",
        "detach-attached-view",
        // Shared sizing: the size state, the phone's own activity, and this
        // Mac's sizing policy (`host-size-policy-v1`; the Mac-wide preference
        // only, never `set-size-policy`).
        "get-size-state",
        "note-size-activity",
        "get-host-size-policy",
        "set-host-size-policy",
        // Per-client focus (never moves the Mac's view).
        "client-focus",
        "report-focus",
        // Topology.
        "create-workspace",
        "new-workspace",
        "rename-workspace",
        "close-workspace",
        "move-workspace",
        "set-workspace-metadata",
        "create-workspace-group",
        "update-workspace-group",
        "delete-workspace-group",
        "move-workspace-group",
        "move-workspace-to-group",
        // The person's own sidebar order: a workspace's place only
        // (`PERSONAL_WORKSPACE_FIELDS`).
        "set-personal-workspace",
        "create-terminal",
        "new-tab",
        "new-screen",
        "new-pane",
        "new-pane-right",
        "split",
        "set-ratio",
        "set-split-ratio",
        "set-viewport-pane-width",
        "undo-layout",
        "pane-neighbor",
        "focus-direction",
        "swap-pane",
        "zoom-pane",
        "close-surface",
        // Close Tab in one round trip: the same tab placements and
        // terminal ending as close-surface then close-terminal, in one
        // daemon commit (`batch-close-v1`).
        "close-tabs",
        "close-pane",
        "close-screen",
        "close-terminal",
        "rename-pane",
        "rename-surface",
        "rename-screen",
        "focus-pane",
        "select-tab",
        "select-screen",
        "select-workspace",
        "move-tab",
        "move-terminal",
        "set-tab-pinned",
        "move-tab-to-workspace",
        "move-tab-to-split",
        "move-tab-to-column",
        "move-tab-to-new-workspace",
        "create-tab-group",
        "update-tab-group",
        "add-tabs-to-tab-group",
        "remove-tabs-from-tab-group",
        "move-tab-group",
        "move-tab-group-to-split",
        "move-tab-group-to-column",
        "move-tab-group-to-new-workspace",
        "ungroup-tab-group",
        "close-tab-group",
        "save-tab-group",
        "unsave-tab-group",
        // Saved tab groups: the saved id (and, to reopen, a pane) only
        // (`creation_fields`, `saved_group_refusal`). Reopen restarts the
        // saved terminals as the person's login shell in their saved folder,
        // on this Mac (cmux-next-ios/SECURITY.md "Reopen Saved Tab Group").
        "delete-saved-tab-group",
        "reopen-saved-tab-group",
        "ack-tab-notifications",
        "notify",
        // A reply to a terminal notification: its id and the person's text
        // only (`notification_reply_refusal`). hostd answers it itself
        // (`mailbox_apply::reply_to_notification`); the daemon never sees it.
        "notification-reply",
        // Restart Shell: a dead terminal tab of the person's gets its shell
        // again, on this Mac, under the same terminal id; the surface only
        // (`creation_fields`). Verified live (cmux-next-ios/SECURITY.md "Restart Shell").
        "restart-tab",
        // Agent chat tabs: only an acpmux session tab of this Mac's own
        // acpmux, checked below (`agent_tab_verdict`).
        "new-conversation-tab",
        // An agent tab with no chat yet takes the chat the phone started for it
        // (its first send): from no session only (`unbound_bind_refusal`).
        "bind-conversation-tab-session",
        // Browser tabs.
        "new-browser-tab",
        "browser-frame-presented",
        "browser-mouse",
        "browser-mouse-guarded",
        "browser-wheel",
        "browser-wheel-guarded",
        "browser-key",
        "browser-key-press",
        "browser-insert-text",
        "browser-navigate",
        "browser-back",
        "browser-forward",
        "browser-reload",
        "browser-activate",
        // Frontend projections: guarded per subject below.
        "get-frontend-projection",
        "put-frontend-projection",
    ]
    .into_iter()
    .collect()
});

/// Fields a phone may set on `set-personal-workspace`: which of the person's
/// workspaces and its place in their sidebar. Never its `group`, browser
/// profile, `theme` or `remote_localhost` (which opens the Mac's loopback to a
/// remote workspace's browser).
const PERSONAL_WORKSPACE_FIELDS: &[&str] = &["session_id", "workspace_key", "index"];

/// `cmux.protocol/2` operations a phone may send on the daemon lane, each with
/// the params it may carry. Deny by default: every other operation (the
/// daemon's whole resource API) is refused before it reaches the socket.
/// - `notification.clear`: Clear All Notifications, the Mac's own action, on
///   this session's ledger only (no `terminal_id`, no revision guard).
/// - `sidebar_layout.get`: the person's sidebar layout, to show their pins (a Mac
///   before the sidebar document).
/// - `sidebar.get`: the sidebar document (`sidebar-doc-v1`), whose Pinned section
///   the Mac draws; its old `sidebar_layout` store is frozen once it has one.
/// - `sidebar.pin` / `sidebar.unpin`: Pin / Unpin Workspace on a Mac with the
///   document, exactly one workspace item (`itm_w_<session>_ws_…`); they only move
///   it between Pinned and its own machine section, never a section or another kind.
/// - `sidebar_layout.update`: Unpin Workspace only, an `item.remove` of a
///   pinned item the Mac minted (`itm_` + 16 base32 characters); never a
///   built-in item, a section, a reset or an added item.
/// - `workspace_group.create`: a new personal workspace group with a name, a
///   palette color and the room it shows in (cmux-next-ios/SECURITY.md "Workspace
///   groups"). Never its id, place (`index`), icon or pin.
/// - `workspace_group.update`: Rename Group…, its color, Collapse / Expand, of
///   a group whose workspaces are all this session's (`Ownership::OwnGroup`).
///   Never `room` (which pins every member to another room), `top_index`,
///   `icon` or `pinned`.
/// - `workspace_group.delete`: Ungroup Workspaces / Delete Group (the
///   workspaces stay open), same ownership.
/// - `workspace.place`: Move Workspace to Group / Remove Workspace from Group,
///   a live workspace of this session (`ws_…`) into one of those groups or out
///   (`group: null`); never its `index`.
/// - `diff.comments.list` / `.thread` / `.send`: the diff review threads of a
///   worktree a tab of this Mac is in (`Ownership::TabFolder`), so the phone
///   reads each thread (replies, resolve state, the chase and stalled fields),
///   answers or resolves it as the reviewer (never `author: agent`), and hands
///   the answered threads back to the agent (`threads: true` only: the session
///   host writes the prompt from the threads, never the phone).
const ALLOWED_RESOURCE_OPERATIONS: &[(&str, &[&str])] = &[
    ("notification.clear", &["machine", "session"]),
    ("sidebar_layout.get", &["machine", "session"]),
    ("sidebar.get", &["machine", "session"]),
    ("sidebar.pin", &["machine", "session", "items"]),
    ("sidebar.unpin", &["machine", "session", "items"]),
    ("sidebar_layout.update", &["machine", "session", "op"]),
    ("workspace_group.create", &["machine", "session", "name", "color", "room"]),
    ("workspace_group.update", &["machine", "session", "workspace_group", "name", "color", "collapsed"]),
    ("workspace_group.delete", &["machine", "session", "workspace_group"]),
    ("workspace.place", &["machine", "session", "workspace", "group"]),
    ("diff.comments.list", &["machine", "session", "root"]),
    ("diff.comments.thread", &["machine", "session", "root", "id", "reply", "resolved", "author"]),
    ("diff.comments.send", &["machine", "session", "root", "acp_session", "ids", "versions", "threads"]),
];

/// The longest diff comment reply a phone sends, in bytes (the daemon's
/// `thread::MAX_REPLY_BYTES`).
const DIFF_COMMENT_REPLY_MAX_BYTES: usize = 16 * 1024;

/// The group colors the Mac's menus offer (cmux-next `GroupColor`).
const GROUP_COLORS: &[&str] = &["grey", "blue", "red", "yellow", "green", "pink", "purple", "cyan", "orange"];
/// Envelope members a phone may send (never `origin` or `credential`).
const RESOURCE_FIELDS: &[&str] = &["protocol", "type", "id", "operation", "params", "idempotency_key"];

/// Fields a phone may set on commands that start a terminal program. The
/// phone never chooses the program (`argv`, `command`), its directory
/// (`cwd`), its environment (`env`) or a terminal host id.
fn creation_fields(command: &str) -> Option<HashSet<&'static str>> {
    let mutation =
        ["origin", "mutation_id", "expected_generation", "expected_revision", "expected_terminal_revision"];
    let size = ["cols", "rows"];
    let extra: &[&'static str] = match command {
        // The tab's recorded launch on this Mac; the phone names only the tab.
        "restart-tab" => return Some(["surface"].into_iter().collect()),
        // A saved group of this daemon, reopened into one of its panes: the
        // daemon starts each terminal member as the login shell in the
        // folder the record holds; the phone names no program, folder or env.
        "reopen-saved-tab-group" => {
            return Some(["saved", "pane", "transaction"].into_iter().collect());
        }
        "delete-saved-tab-group" => return Some(["saved"].into_iter().collect()),
        "notification-reply" => {
            return Some(["notification", "text", "reply_id"].into_iter().collect());
        }
        "new-tab" | "new-pane" => &["pane"],
        "new-pane-right" => &["pane", "width"],
        "split" => &["pane", "dir"],
        "new-screen" => &["workspace"],
        "new-workspace" => &["name"],
        "create-workspace" => return Some(mutation.into_iter().chain(["name", "key"]).collect()),
        "create-terminal" => {
            return Some(mutation.into_iter().chain(size).chain(["workspace", "key", "name"]).collect());
        }
        _ => return None,
    };
    Some(size.into_iter().chain(extra.iter().copied()).collect())
}

/// Line members every command may carry: its id, its name and the trace
/// metadata (`_meta`, checked by `trace_meta_refusal`).
const ENVELOPE_FIELDS: &[&str] = &["id", "cmd", "_meta"];

/// The longest trace id a phone may stamp (acpmux's `trace_id_of` bound).
const MAXIMUM_TRACE_ID_LEN: usize = 128;

/// `_meta` on a line command is the phone's trace id only (`{"traceId": ...}`,
/// the W3C trace id that ties the phone's spans to the Mac's). It names no
/// program, target or authority; anything else in it is refused.
fn trace_meta_refusal(object: &Map<String, Value>) -> Option<String> {
    let meta = object.get("_meta")?;
    let Value::Object(meta) = meta else {
        return Some("_meta from a phone is an object".into());
    };
    if let Some(key) = meta.keys().find(|key| key.as_str() != "traceId") {
        return Some(format!("_meta does not take {key} from a phone"));
    }
    match meta.get("traceId") {
        None => None,
        Some(Value::String(id))
            if (1..=MAXIMUM_TRACE_ID_LEN).contains(&id.len())
                && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-') =>
        {
            None
        }
        Some(_) => Some("_meta traceId is a short hex id".into()),
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Verdict {
    /// Send the original line.
    Forward,
    /// Send this line instead (no newline): the policy filled in a field the
    /// phone may not choose (the agent tab host).
    Rewrite(Vec<u8>),
    /// Answer the phone with this v12 error line (no newline); never send it on.
    Refuse(String),
}

/// Top-level fields a phone may set on `new-conversation-tab`: a placement,
/// a size and an idempotency key. Never `conversation`/`owner` (another
/// conversation owner) or `page`/`route` (the app's own pages).
const AGENT_TAB_FIELDS: &[&str] =
    &["pane", "workspace", "agent_session", "origin", "mutation_id", "cols", "rows", "transaction"];

/// Fields of `new-conversation-tab`'s `agent_session` a phone may send. The
/// `host` is never the phone's: the policy sets it to this Mac's own agent
/// tab host (the Mac app's `install:<id>`), so the tab runs on this Mac's
/// acpmux and the Mac app shows it as its own chat.
const AGENT_SESSION_FIELDS: &[&str] = &["host", "session", "harness", "host_name"];

/// The per-phone policy.
#[derive(Debug, Clone)]
pub struct DaemonPolicy {
    projection_subject: String,
    /// The link's device id. Every `set-client-info` carries it as
    /// `device_id`, with `remote: true`: a phone is never one of this Mac's
    /// own views and never another device in the sizing order.
    device_id: String,
    /// The `agent_session.host` this Mac's app records on its own agent tabs
    /// (`CMUX_MOBILE_AGENT_TAB_HOST`). Unset: a phone cannot create agent tabs.
    agent_tab_host: Option<String>,
    /// The phone opened `daemon` with `"strict": true`: a field its command's schema
    /// (cmux-mobile-api) does not name is refused (`unknown_field`) instead of logged.
    strict: bool,
}

impl DaemonPolicy {
    pub fn new(device_id: &str) -> Self {
        Self {
            projection_subject: format!("ios-device:{device_id}"),
            device_id: device_id.to_string(),
            agent_tab_host: None,
            strict: false,
        }
    }

    /// Refuses fields a command's schema does not name (the phone asked for it).
    pub fn with_strict(mut self, strict: bool) -> Self {
        self.strict = strict;
        self
    }

    /// The phone's device id this policy was made for.
    pub fn device_id(&self) -> &str {
        self.projection_subject.strip_prefix("ios-device:").unwrap_or(&self.projection_subject)
    }

    /// Lets the phone create agent tabs recorded for `host`.
    pub fn with_agent_tab_host(mut self, host: Option<String>) -> Self {
        self.agent_tab_host = host.filter(|host| !host.is_empty());
        self
    }

    /// Judge one newline-stripped request line.
    pub fn evaluate(&self, line: &[u8]) -> Verdict {
        if line.len() > MAXIMUM_LINE_BYTES {
            return Verdict::Refuse(error_line(None, "too_large", "request exceeds 4 MiB"));
        }
        let Ok(Value::Object(object)) = serde_json::from_slice::<Value>(line) else {
            return Verdict::Refuse(error_line(None, "bad_request", "request is not a JSON object"));
        };
        if object.contains_key("protocol") {
            return resource_verdict(object);
        }
        let id = object.get("id");
        let Some(command) = object.get("cmd").and_then(Value::as_str) else {
            return Verdict::Refuse(error_line(id, "bad_request", "missing cmd"));
        };
        if !ALLOWED_COMMANDS.contains(command) {
            return Verdict::Refuse(error_line(
                id,
                "forbidden",
                &format!("{command} is not available to a phone"),
            ));
        }
        if let Some(why) = trace_meta_refusal(&object) {
            return Verdict::Refuse(error_line(id, "forbidden", &why));
        }
        // Requests are strict (cmux-next-ios/contract/README.md): a field this Mac's
        // schema for the command does not name means the phone and Mac disagree.
        let problems =
            cmux_mobile_api::contract().check_request_fields(&format!("daemon/{command}"), &object);
        if !problems.is_empty() {
            if self.strict {
                return Verdict::Refuse(error_line(
                    id,
                    "unknown_field",
                    &format!("{command}: {}", problems.join("; ")),
                ));
            }
            tracing::info!(command, problems = problems.join("; "), "phone request off its schema");
        }
        if let Some(allowed) = creation_fields(command) {
            let extra: BTreeSet<&str> = object
                .keys()
                .map(String::as_str)
                .filter(|key| !allowed.contains(key) && !ENVELOPE_FIELDS.contains(key))
                .collect();
            if !extra.is_empty() {
                let names = extra.into_iter().collect::<Vec<_>>().join(", ");
                return Verdict::Refuse(error_line(
                    id,
                    "forbidden",
                    &format!("{command} does not take {names} from a phone"),
                ));
            }
        }
        if (command == "reopen-saved-tab-group" || command == "delete-saved-tab-group")
            && let Some(why) = saved_group_refusal(&object, command == "reopen-saved-tab-group")
        {
            return Verdict::Refuse(error_line(id, "forbidden", &why));
        }
        if command == "notification-reply"
            && let Some(why) = notification_reply_refusal(&object)
        {
            return Verdict::Refuse(error_line(id, "forbidden", &why));
        }
        // The paged window (`list-workspaces-window-v1`): an object the daemon bounds itself
        // (`list_window`); here only one that is not an object or past its size.
        if command == "list-workspaces"
            && let Some(why) = object.get("window").and_then(crate::catch_up::window_refusal)
        {
            return Verdict::Refuse(error_line(id, "bad_request", &why));
        }
        if command == "search-tabs"
            && let Some((code, why)) = search_tabs_refusal(&object)
        {
            return Verdict::Refuse(error_line(id, code, &why));
        }
        if command == "bind-conversation-tab-session"
            && let Some(why) = unbound_bind_refusal(&object)
        {
            return Verdict::Refuse(error_line(id, "forbidden", &why));
        }
        if command == "set-personal-workspace"
            && let Err(why) = personal_workspace(&object)
        {
            return Verdict::Refuse(error_line(id, "forbidden", &why));
        }
        if (command == "new-browser-tab" || command == "browser-navigate")
            && let Some(url) = object.get("url")
            && !web_url(url)
        {
            return Verdict::Refuse(error_line(
                id,
                "forbidden",
                "a phone may open only http and https pages",
            ));
        }
        if command == "get-frontend-projection" || command == "put-frontend-projection" {
            return self.projection_verdict(&object, id, command == "put-frontend-projection");
        }
        if command == "new-conversation-tab" {
            let id = id.cloned();
            return self.agent_tab_verdict(object, id);
        }
        if command == "set-client-info" {
            return self.client_info_verdict(object);
        }
        if command == "resize-attached-view" && object.contains_key("identity") {
            return sub_view_verdict(object);
        }
        Verdict::Forward
    }

    /// `set-client-info` from a phone, marked as this link's remote device:
    /// `remote: true` and the link's own `device_id`, whatever the phone sent.
    fn client_info_verdict(&self, mut object: Map<String, Value>) -> Verdict {
        object.insert("remote".into(), Value::Bool(true));
        object.insert("device_id".into(), Value::String(self.device_id.clone()));
        match serde_json::to_vec(&Value::Object(object)) {
            Ok(line) => Verdict::Rewrite(line),
            Err(_) => Verdict::Refuse(error_line(None, "bad_request", "request is not a JSON object")),
        }
    }

    /// `new-conversation-tab` from a phone: an acpmux session tab of this
    /// Mac only. The phone names the agent kind (`harness`), optionally a
    /// session it made through its `acpmux` lane, and where the tab goes;
    /// the host is this Mac's own (set here), so no other machine's chat,
    /// conversation owner or page is ever opened by a phone.
    fn agent_tab_verdict(&self, mut object: Map<String, Value>, id: Option<Value>) -> Verdict {
        let refuse = |code: &str, message: &str| Verdict::Refuse(error_line(id.as_ref(), code, message));
        let Some(host) = &self.agent_tab_host else {
            return refuse("unavailable", "this Mac's cmux does not let a phone start agent chats");
        };
        let extra: BTreeSet<&str> = object
            .keys()
            .map(String::as_str)
            .filter(|key| !AGENT_TAB_FIELDS.contains(key) && !ENVELOPE_FIELDS.contains(key))
            .collect();
        if !extra.is_empty() {
            let names = extra.into_iter().collect::<Vec<_>>().join(", ");
            return refuse("forbidden", &format!("new-conversation-tab does not take {names} from a phone"));
        }
        let Some(Value::Object(session)) = object.get_mut("agent_session") else {
            return refuse("forbidden", "a phone may only open an agent_session tab");
        };
        if let Some(key) = session.keys().find(|key| !AGENT_SESSION_FIELDS.contains(&key.as_str())) {
            return refuse("forbidden", &format!("agent_session does not take {key} from a phone"));
        }
        if session.get("host").is_some_and(|given| given.as_str() != Some(host.as_str())) {
            return refuse("forbidden", "a phone may only open a chat of this Mac");
        }
        let token = |value: Option<&Value>, max: usize| match value {
            None | Some(Value::Null) => true,
            Some(Value::String(text)) => {
                (1..=max).contains(&text.len())
                    && text
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b':'))
            }
            Some(_) => false,
        };
        if !token(session.get("harness"), 64) || !token(session.get("session"), 128) {
            return refuse("bad_request", "agent_session harness and session are short identifiers");
        }
        if session.get("host_name").is_some_and(|name| {
            name.as_str().is_none_or(|name| name.len() > 256 || name.chars().any(char::is_control))
        }) {
            return refuse("bad_request", "agent_session host_name is a short name");
        }
        session.insert("host".into(), Value::String(host.clone()));
        match serde_json::to_vec(&Value::Object(object)) {
            Ok(line) => Verdict::Rewrite(line),
            Err(_) => refuse("bad_request", "request is not a JSON object"),
        }
    }

    fn projection_verdict(&self, object: &Map<String, Value>, id: Option<&Value>, write: bool) -> Verdict {
        let scope = object.get("scope").and_then(Value::as_str);
        let subject = object.get("subject_key").and_then(Value::as_str);
        if scope == Some("personal") && subject == Some(self.projection_subject.as_str()) {
            return Verdict::Forward;
        }
        if !write && scope != Some("personal") {
            return Verdict::Forward;
        }
        Verdict::Refuse(error_line(
            id,
            "forbidden",
            &format!("phones may only use the personal projection {}", self.projection_subject),
        ))
    }
}

/// Why a phone's `bind-conversation-tab-session` is refused, or `None`. A phone binds only an
/// agent tab with no chat yet (`expected_session` null: the daemon's compare-and-swap refuses
/// any tab that has one, so no chat is ever taken from a tab) to a session, by its short id.
/// Never a `harness`: the daemon changes a bound tab's harness when the session is the tab's
/// own, whatever `expected_session` says, so a phone could relabel a live chat; with none, the
/// tab keeps the agent the Mac recorded. Nothing else: no other field, never a rebind. It
/// reaches no more than `new-conversation-tab`'s `agent_session.session` already does (a tab
/// that shows a chat of this Mac's acpmux); the daemon refuses a tab another machine starts.
fn unbound_bind_refusal(object: &Map<String, Value>) -> Option<String> {
    const FIELDS: &[&str] = &["surface", "session", "expected_session"];
    if let Some(key) =
        object.keys().find(|key| !FIELDS.contains(&key.as_str()) && !ENVELOPE_FIELDS.contains(&key.as_str()))
    {
        return Some(format!("bind-conversation-tab-session does not take {key} from a phone"));
    }
    if object.get("expected_session") != Some(&Value::Null) {
        return Some("a phone binds only an agent tab with no chat yet".into());
    }
    if !object.get("surface").is_some_and(Value::is_u64) {
        return Some("bind-conversation-tab-session names a surface".into());
    }
    let token = |value: Option<&Value>, max: usize| {
        value.and_then(Value::as_str).is_some_and(|text| {
            (1..=max).contains(&text.len())
                && text.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b':'))
        })
    };
    if !token(object.get("session"), 128) {
        return Some("session is a short identifier".into());
    }
    None
}

/// `set-personal-workspace` from a phone: a short session id, a workspace key
/// and a place, nothing else.
/// Why a saved tab group line is refused, or `None`: `saved` is a short
/// identifier (the daemon mints `saved_<hex>`), a reopen names its `pane` (a
/// pane number or a short public id), and `transaction` is 1-128 printable
/// ASCII characters, as the daemon checks.
/// A relay sub-view's `identity` from a phone, without `user_id` and
/// `device_id`: a phone relays no other device, so its sub-views can never
/// take another device's place in the Mac's sizing order.
fn sub_view_verdict(mut object: Map<String, Value>) -> Verdict {
    if let Some(Value::Object(identity)) = object.get_mut("identity") {
        identity.remove("user_id");
        identity.remove("device_id");
    }
    match serde_json::to_vec(&Value::Object(object)) {
        Ok(line) => Verdict::Rewrite(line),
        Err(_) => Verdict::Refuse(error_line(None, "bad_request", "request is not a JSON object")),
    }
}

fn saved_group_refusal(object: &Map<String, Value>, reopen: bool) -> Option<String> {
    if !object.get("saved").and_then(Value::as_str).is_some_and(|saved| short_identifier(saved, 128)) {
        return Some("a saved tab group is named by its id".into());
    }
    if reopen {
        let pane = match object.get("pane") {
            Some(Value::Number(number)) => number.is_u64(),
            Some(Value::String(pane)) => short_identifier(pane, 128),
            _ => false,
        };
        if !pane {
            return Some("reopen-saved-tab-group needs the pane to reopen it in".into());
        }
    }
    if let Some(transaction) = object.get("transaction") {
        let ok = transaction.as_str().is_some_and(|text| {
            (1..=128).contains(&text.len()) && text.bytes().all(|byte| byte.is_ascii_graphic())
        });
        if !ok {
            return Some("transaction is 1-128 printable characters".into());
        }
    }
    None
}

/// `[A-Za-z0-9._:-]`, 1 to `limit` bytes.
fn short_identifier(text: &str, limit: usize) -> bool {
    (1..=limit).contains(&text.len())
        && text.bytes().all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b':' | b'-'))
}

fn personal_workspace(object: &Map<String, Value>) -> Result<(), String> {
    if let Some(key) = object.keys().find(|key| {
        !PERSONAL_WORKSPACE_FIELDS.contains(&key.as_str()) && !ENVELOPE_FIELDS.contains(&key.as_str())
    }) {
        return Err(format!("set-personal-workspace does not take {key} from a phone"));
    }
    let short = |key: &str| {
        object.get(key).and_then(Value::as_str).is_some_and(|text| {
            (1..=128).contains(&text.len())
                && text.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b':'))
        })
    };
    if !short("session_id") || !short("workspace_key") {
        return Err("set-personal-workspace needs a session_id and a workspace_key".into());
    }
    if object.get("index").is_some_and(|index| !index.is_u64()) {
        return Err("set-personal-workspace index is a place in the list".into());
    }
    Ok(())
}

/// A `cmux.protocol/2` request from a phone: one of
/// [`ALLOWED_RESOURCE_OPERATIONS`] with only its params, on this Mac's current
/// session. Sent on as the object checked here, serialized again, so a
/// duplicate key cannot mean one thing to this filter and another to the daemon.
fn resource_verdict(object: Map<String, Value>) -> Verdict {
    let id = object.get("id").cloned();
    match check_resource(&object) {
        Ok(()) => match serde_json::to_vec(&Value::Object(object)) {
            Ok(line) => Verdict::Rewrite(line),
            Err(_) => Verdict::Refuse(resource_refusal(id.as_ref(), "request is not a JSON object")),
        },
        Err(why) => Verdict::Refuse(resource_refusal(id.as_ref(), &why)),
    }
}

fn check_resource(object: &Map<String, Value>) -> Result<(), String> {
    if let Some(key) = object.keys().find(|key| !RESOURCE_FIELDS.contains(&key.as_str())) {
        return Err(format!("a phone may not send {key}"));
    }
    if object.get("protocol").and_then(Value::as_str) != Some("cmux.protocol/2")
        || object.get("type").and_then(Value::as_str) != Some("request")
        || !object.get("id").is_some_and(Value::is_string)
    {
        return Err("only cmux.protocol/2 requests".into());
    }
    let operation = object.get("operation").and_then(Value::as_str).unwrap_or_default();
    let Some((_, allowed)) = ALLOWED_RESOURCE_OPERATIONS.iter().find(|(name, _)| *name == operation) else {
        return Err(format!("{operation} is not available to a phone"));
    };
    let Some(Value::Object(params)) = object.get("params") else {
        return Err("params is not an object".into());
    };
    if let Some(key) = params.keys().find(|key| !allowed.contains(&key.as_str())) {
        return Err(format!("{operation} does not take {key} from a phone"));
    }
    for key in ["machine", "session"] {
        if params.get(key).is_some_and(|value| value.as_str() != Some("current")) {
            return Err(format!("{key} must be current"));
        }
    }
    if operation == "diff.comments.list" {
        // A read: the daemon forbids a key on it.
        if object.contains_key("idempotency_key") {
            return Err(format!("{operation} takes no idempotency_key"));
        }
    } else if operation != "sidebar_layout.get" && operation != "sidebar.get" {
        let key = object.get("idempotency_key").and_then(Value::as_str).unwrap_or_default();
        if !(1..=128).contains(&key.len()) || key.chars().any(char::is_control) {
            return Err(format!("{operation} needs an idempotency_key"));
        }
    }
    if operation.starts_with("diff.comments.") {
        diff_comment_params(operation, params)?;
    }
    if operation.starts_with("workspace_group.") || operation == "workspace.place" {
        group_params(operation, params)?;
    }
    if operation == "sidebar.pin" || operation == "sidebar.unpin" {
        let one = params
            .get("items")
            .and_then(Value::as_array)
            .is_some_and(|items| items.len() == 1 && items[0].as_str().is_some_and(document_workspace_item));
        if !one {
            return Err(format!("{operation} takes exactly one workspace item from a phone"));
        }
    }
    if operation == "sidebar_layout.update" {
        let unpin = params.get("op").and_then(Value::as_object).is_some_and(|op| {
            op.len() == 2
                && op.get("kind").and_then(Value::as_str) == Some("item.remove")
                && op.get("id").and_then(Value::as_str).is_some_and(minted_item)
        });
        if !unpin {
            return Err("a phone may only unpin a workspace from the sidebar".into());
        }
    }
    Ok(())
}

/// The values of a diff comment operation from a phone: an absolute worktree
/// root (at most 4096 bytes, no control characters); for `.thread` a comment id
/// of 1-128 visible characters, a reply of 1-16 KiB that is not blank, a Bool
/// `resolved`, at least one of the two, and only the reviewer as author; for
/// `.send` a threaded send of 1-500 comment ids to one acpmux chat.
fn diff_comment_params(operation: &str, params: &Map<String, Value>) -> Result<(), String> {
    let visible = |text: &str, max: usize| {
        (1..=max).contains(&text.len()) && text.bytes().all(|b| b.is_ascii_graphic())
    };
    let root = params.get("root").and_then(Value::as_str).unwrap_or_default();
    if !root.starts_with('/') || root.len() > 4096 || root.chars().any(char::is_control) {
        return Err(format!("{operation} root is a worktree's absolute path"));
    }
    match operation {
        "diff.comments.thread" => {
            if !params.get("id").and_then(Value::as_str).is_some_and(|id| visible(id, 128)) {
                return Err("diff.comments.thread names a comment id".into());
            }
            let reply = params.get("reply");
            if reply.is_some_and(|reply| {
                reply
                    .as_str()
                    .is_none_or(|text| text.trim().is_empty() || text.len() > DIFF_COMMENT_REPLY_MAX_BYTES)
            }) {
                return Err(format!(
                    "diff.comments.thread reply is 1 to {DIFF_COMMENT_REPLY_MAX_BYTES} bytes of text"
                ));
            }
            let resolved = params.get("resolved");
            if resolved.is_some_and(|resolved| !resolved.is_boolean()) {
                return Err("diff.comments.thread resolved is true or false".into());
            }
            if reply.is_none() && resolved.is_none() {
                return Err("diff.comments.thread carries a reply or resolved".into());
            }
            if params.get("author").is_some_and(|author| author.as_str() != Some("reviewer")) {
                return Err("a phone answers a thread only as the reviewer".into());
            }
        }
        "diff.comments.send" => {
            if params.get("threads") != Some(&Value::Bool(true)) {
                return Err("a phone sends only the threads (threads: true)".into());
            }
            if !params.get("acp_session").and_then(Value::as_str).is_some_and(|chat| visible(chat, 128)) {
                return Err("diff.comments.send names an acpmux chat".into());
            }
            let ids = params.get("ids").and_then(Value::as_array);
            if !ids.is_some_and(|ids| {
                (1..=500).contains(&ids.len())
                    && ids.iter().all(|id| id.as_str().is_some_and(|id| visible(id, 128)))
            }) {
                return Err("diff.comments.send names 1 to 500 comment ids".into());
            }
            if let Some(versions) = params.get("versions")
                && !versions
                    .as_object()
                    .is_some_and(|map| map.len() <= 500 && map.values().all(Value::is_string))
            {
                return Err("diff.comments.send versions maps ids to updatedAt".into());
            }
        }
        _ => {}
    }
    Ok(())
}

/// A short identifier: 1 to `max` of `[A-Za-z0-9_.:-]` (the daemon's group,
/// room and workspace id characters).
fn short_id(value: Option<&Value>, max: usize) -> bool {
    value.and_then(Value::as_str).is_some_and(|text| {
        (1..=max).contains(&text.len())
            && text.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b':'))
    })
}

/// The values of a workspace group operation from a phone: a group name of
/// 1-256 characters without control characters, a palette color, a short
/// group / room id, a live workspace's `ws_` id, a Bool for `collapsed`.
fn group_params(operation: &str, params: &Map<String, Value>) -> Result<(), String> {
    let name = params.get("name");
    if name.is_some_and(|name| {
        name.as_str().is_none_or(|text| {
            text.trim().is_empty() || text.chars().count() > 256 || text.chars().any(char::is_control)
        })
    }) {
        return Err(format!("{operation} name is a short name"));
    }
    if params.get("color").is_some_and(|color| color.as_str().is_none_or(|c| !GROUP_COLORS.contains(&c))) {
        return Err(format!("{operation} color is one of the Mac's group colors"));
    }
    if params.get("collapsed").is_some_and(|collapsed| !collapsed.is_boolean()) {
        return Err(format!("{operation} collapsed is true or false"));
    }
    match operation {
        "workspace_group.create" => {
            if name.is_none() {
                return Err("workspace_group.create needs a name".into());
            }
            if params.get("room").is_some_and(|room| !short_id(Some(room), 64)) {
                return Err("workspace_group.create room is a room id".into());
            }
        }
        "workspace_group.update" | "workspace_group.delete" => {
            if !short_id(params.get("workspace_group"), 64) {
                return Err(format!("{operation} needs a workspace_group"));
            }
            if operation == "workspace_group.update"
                && !["name", "color", "collapsed"].iter().any(|key| params.contains_key(*key))
            {
                return Err("workspace_group.update needs a name, color or collapsed".into());
            }
        }
        _ => {
            let workspace = params.get("workspace").and_then(Value::as_str).unwrap_or_default();
            if !workspace.starts_with("ws_") || !short_id(params.get("workspace"), 128) {
                return Err("workspace.place needs a workspace of this Mac".into());
            }
            match params.get("group") {
                Some(Value::Null) => {}
                Some(group) if short_id(Some(group), 64) => {}
                _ => {
                    return Err("workspace.place takes a group, or null to remove it from one".into());
                }
            }
        }
    }
    Ok(())
}

/// An item id the Mac app minted (`LayoutItemID.mint()`: `itm_` and 16
/// characters of `a-z2-7`), not a built-in item (`itm_home`, `itm_account`).
/// A sidebar document workspace item id: `itm_w_<session uuid>_ws_<hex>` (the Mac's
/// `SidebarDocument` mints them from the workspace ref).
fn document_workspace_item(id: &str) -> bool {
    document_item_parts(id).is_some()
}

/// The session uuid and the workspace hex (after `ws_`) of a document workspace item id.
fn document_item_parts(id: &str) -> Option<(&str, &str)> {
    let (session, workspace) = id.strip_prefix("itm_w_")?.split_once("_ws_")?;
    let lower_hex = |b: u8| b.is_ascii_digit() || (b'a'..=b'f').contains(&b);
    let ok = session.len() == 36
        && session.bytes().all(|b| b == b'-' || lower_hex(b))
        && !workspace.is_empty()
        && workspace.len() <= 64
        && workspace.bytes().all(lower_hex);
    ok.then_some((session, workspace))
}

fn minted_item(id: &str) -> bool {
    id.strip_prefix("itm_").is_some_and(|rest| {
        rest.len() == 16 && rest.bytes().all(|b| b.is_ascii_lowercase() || (b'2'..=b'7').contains(&b))
    })
}

/// What the daemon must confirm before a line the policy forwarded reaches it:
/// the phone's objects are checked against the Mac's own state, read on a
/// separate connection by the splice (`services::owned_check`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Ownership {
    /// `set-personal-workspace`: a live workspace of this session
    /// (`list-workspaces`: `registry_id` and a workspace `key`).
    PersonalWorkspace { session: String, key: String },
    /// Unpin: an item of the pinned section that shows a workspace (`sidebar_layout.get`).
    PinnedWorkspaceTile { item: String },
    /// `workspace_group.update` / `.delete`: a personal group (`list-personal`)
    /// whose workspaces are all of this session (`list-workspaces` `registry_id`).
    OwnGroup { group: String },
    /// `workspace.place`: a live workspace of this session (its `resource_id`), and
    /// the group it joins, when it joins one, as for [`Ownership::OwnGroup`].
    PlaceWorkspace { workspace: String, group: Option<String> },
    /// `diff.comments.*`: the worktree `root` holds a folder of a tab on this
    /// Mac (`list-workspaces` tab `cwd`), so a phone reads and answers only the
    /// review threads of a checkout the person has open here.
    TabFolder { root: String },
    /// `sidebar.pin` / `sidebar.unpin`: the document item of a live workspace of
    /// this session (`list-workspaces` `registry_id` and a `resource_id`).
    DocumentWorkspaceItem { session: String, workspace: String },
}

/// The check a forwarded line needs, or None (any other line).
pub fn ownership(line: &[u8]) -> Option<Ownership> {
    let Value::Object(object) = serde_json::from_slice::<Value>(line).ok()? else { return None };
    if object.get("cmd").and_then(Value::as_str) == Some("set-personal-workspace") {
        let text = |key: &str| object.get(key).and_then(Value::as_str).map(str::to_string);
        return Some(Ownership::PersonalWorkspace {
            session: text("session_id")?,
            key: text("workspace_key")?,
        });
    }
    let params = object.get("params");
    let text = |key: &str| params?.get(key)?.as_str().map(str::to_string);
    match object.get("operation").and_then(Value::as_str)? {
        "sidebar_layout.update" => {
            let item = params?.get("op")?.get("id")?.as_str()?.to_string();
            Some(Ownership::PinnedWorkspaceTile { item })
        }
        "workspace_group.update" | "workspace_group.delete" => {
            Some(Ownership::OwnGroup { group: text("workspace_group")? })
        }
        "workspace.place" => {
            Some(Ownership::PlaceWorkspace { workspace: text("workspace")?, group: text("group") })
        }
        "diff.comments.list" | "diff.comments.thread" | "diff.comments.send" => {
            Some(Ownership::TabFolder { root: text("root")? })
        }
        "sidebar.pin" | "sidebar.unpin" => {
            let item = params?.get("items")?.as_array()?.first()?.as_str()?;
            let (session, workspace) = document_item_parts(item)?;
            Some(Ownership::DocumentWorkspaceItem {
                session: session.into(),
                workspace: format!("ws_{workspace}"),
            })
        }
        _ => None,
    }
}

/// The `registry_id` (this session) of a `list-workspaces` reply.
pub fn registry_id(reply: &Value) -> Option<&str> {
    reply.get("data").unwrap_or(reply).get("registry_id").and_then(Value::as_str)
}

/// Whether `list-workspaces` (`reply`) lists a workspace whose `resource_id` is `resource`.
pub fn lists_workspace(reply: &Value, resource: &str) -> bool {
    reply.get("data").unwrap_or(reply).get("workspaces").and_then(Value::as_array).is_some_and(|list| {
        list.iter().any(|ws| ws.get("resource_id").and_then(Value::as_str) == Some(resource))
    })
}

/// Whether `list-personal` (`personal`) has group `group` and every personal
/// row in it is a workspace of session `registry`: the person's own group of
/// this Mac's workspaces (or an empty one), never one holding another
/// machine's workspaces.
pub fn owns_group(personal: &Value, registry: &str, group: &str) -> bool {
    let data = personal.get("data").unwrap_or(personal);
    let known = data.get("groups").and_then(Value::as_array).is_some_and(|groups| {
        groups.iter().any(|candidate| candidate.get("id").and_then(Value::as_str) == Some(group))
    });
    known
        && data.get("workspaces").and_then(Value::as_array).is_none_or(|rows| {
            rows.iter()
                .filter(|row| row.get("group").and_then(Value::as_str) == Some(group))
                .all(|row| row.get("session_id").and_then(Value::as_str) == Some(registry))
        })
}

/// Whether `list-workspaces` (`reply`) lists workspace `key` of session `session`.
pub fn owns_personal_workspace(reply: &Value, session: &str, key: &str) -> bool {
    let data = reply.get("data").unwrap_or(reply);
    data.get("registry_id").and_then(Value::as_str) == Some(session)
        && data
            .get("workspaces")
            .and_then(Value::as_array)
            .is_some_and(|list| list.iter().any(|ws| ws.get("key").and_then(Value::as_str) == Some(key)))
}

/// Whether `sidebar_layout.get` (`reply`, its `result`) has `item` in the pinned
/// section with a workspace ref: a pinned workspace tile, nothing else.
pub fn is_pinned_workspace_tile(reply: &Value, item: &str) -> bool {
    let snapshot = reply.get("result").unwrap_or(reply);
    snapshot.get("sections").and_then(Value::as_array).is_some_and(|sections| {
        sections.iter().filter(|section| section.get("id").and_then(Value::as_str) == Some("sec_pinned")).any(
            |section| {
                section.get("items").and_then(Value::as_array).is_some_and(|items| {
                    items.iter().any(|entry| {
                        entry.get("id").and_then(Value::as_str) == Some(item)
                            && entry.get("ref").and_then(|r| r.get("kind")).and_then(Value::as_str)
                                == Some("workspace")
                    })
                })
            },
        )
    })
}

/// The refusal for a line whose object the Mac does not confirm: a v12 error
/// line for a command, a v2 failure response for a resource request.
pub fn not_owned(line: &[u8], what: &Ownership) -> String {
    let id = serde_json::from_slice::<Value>(line).ok().and_then(|v| v.get("id").cloned());
    match what {
        Ownership::PersonalWorkspace { .. } => {
            error_line(id.as_ref(), "forbidden", "set-personal-workspace takes only a workspace of this Mac")
        }
        Ownership::PinnedWorkspaceTile { .. } => {
            resource_refusal(id.as_ref(), "a phone may only unpin a pinned workspace")
        }
        Ownership::OwnGroup { .. } => {
            resource_refusal(id.as_ref(), "a phone may only change a group of this Mac's workspaces")
        }
        Ownership::DocumentWorkspaceItem { .. } => {
            resource_refusal(id.as_ref(), "a phone may only pin or unpin a workspace of this Mac")
        }
        Ownership::PlaceWorkspace { .. } => resource_refusal(
            id.as_ref(),
            "a phone may only move a workspace of this Mac into a group of this Mac's workspaces",
        ),
        Ownership::TabFolder { .. } => resource_refusal(
            id.as_ref(),
            "a phone may only open the comments of a worktree a tab of this Mac is in",
        ),
    }
}

/// A v2 failure response, so the phone's resource client reads it as one.
fn resource_refusal(id: Option<&Value>, why: &str) -> String {
    json!({
        "error": {"code": "origin.forbidden", "details": {"reason": "phone_policy"}, "message": why, "retryable": false},
        "id": id.cloned().unwrap_or(Value::Null),
        "ok": false,
        "protocol": "cmux.protocol/2",
        "type": "response",
    })
    .to_string()
}

/// A web page a phone may open in the Mac's browser: `http(s)://…` or `about:blank`,
/// never `file:`, `javascript:` or an app scheme that would act on the Mac.
fn web_url(url: &Value) -> bool {
    let Some(text) = url.as_str() else { return false };
    let lower = text.trim().to_ascii_lowercase();
    lower.starts_with("https://") || lower.starts_with("http://") || lower == "about:blank"
}

/// The longest text a reply to a terminal notification carries, in bytes.
pub const NOTIFICATION_REPLY_MAX_BYTES: usize = 4096;

/// Why a `notification-reply` is refused: it names one notification (a
/// ledger id) and carries 1 to 4096 bytes of text.
fn notification_reply_refusal(object: &Map<String, Value>) -> Option<String> {
    if object.get("notification").and_then(Value::as_u64).is_none() {
        return Some("notification-reply names a notification id".into());
    }
    if let Some(reply) = object.get("reply_id")
        && !reply.as_str().is_some_and(|r| {
            (8..=64).contains(&r.len()) && r.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
        })
    {
        return Some("reply_id is the reply's id (8 to 64 letters, digits or dashes)".into());
    }
    match object.get("text").and_then(Value::as_str) {
        Some(text) if !text.is_empty() && text.len() <= NOTIFICATION_REPLY_MAX_BYTES => None,
        _ => Some(format!("notification-reply carries 1 to {NOTIFICATION_REPLY_MAX_BYTES} bytes of text")),
    }
}

/// The longest `search-tabs` query a phone sends, in characters.
pub const SEARCH_TABS_QUERY_MAX_CHARS: usize = 256;
/// The most hits a phone's `search-tabs` asks for.
pub const SEARCH_TABS_LIMIT_MAX: u64 = 200;

/// Why a phone's `search-tabs` is refused, `(code, why)`, or `None`: a read of tab titles,
/// subtitles and URLs that takes a `query` (a string of at most [`SEARCH_TABS_QUERY_MAX_CHARS`]
/// characters) and a `limit` (at most [`SEARCH_TABS_LIMIT_MAX`]), and nothing else from a phone.
fn search_tabs_refusal(object: &Map<String, Value>) -> Option<(&'static str, String)> {
    if let Some(key) = object
        .keys()
        .find(|key| !["query", "limit"].contains(&key.as_str()) && !ENVELOPE_FIELDS.contains(&key.as_str()))
    {
        return Some(("forbidden", format!("search-tabs does not take {key} from a phone")));
    }
    match object.get("query") {
        None | Some(Value::Null) => {}
        Some(Value::String(query)) if query.chars().count() <= SEARCH_TABS_QUERY_MAX_CHARS => {}
        Some(_) => {
            return Some((
                "bad_request",
                format!("search-tabs query is a string of at most {SEARCH_TABS_QUERY_MAX_CHARS} characters"),
            ));
        }
    }
    match object.get("limit") {
        None | Some(Value::Null) => None,
        Some(limit) if limit.as_u64().is_some_and(|limit| limit <= SEARCH_TABS_LIMIT_MAX) => None,
        Some(_) => {
            Some(("bad_request", format!("search-tabs limit is a number of at most {SEARCH_TABS_LIMIT_MAX}")))
        }
    }
}

/// A v12 error response line, keys sorted like the Swift policy.
pub fn error_line(id: Option<&Value>, code: &str, message: &str) -> String {
    json!({"error": message, "error_code": code, "id": id.cloned().unwrap_or(Value::Null), "ok": false})
        .to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn policy() -> DaemonPolicy {
        DaemonPolicy::new("phone-1")
    }

    #[test]
    fn allows_listed_commands() {
        assert_eq!(policy().evaluate(br#"{"id":1,"cmd":"identify"}"#), Verdict::Forward);
        assert_eq!(
            policy().evaluate(br#"{"id":2,"cmd":"send","surface":3,"text":"ls\n"}"#),
            Verdict::Forward
        );
        assert_eq!(
            policy().evaluate(br#"{"id":3,"cmd":"new-tab","pane":1,"cols":80,"rows":24}"#),
            Verdict::Forward
        );
    }

    /// Close Tab's one round trip (`close-tabs`), with the phone's trace id;
    /// `_meta` carries that id only.
    #[test]
    fn close_tabs_takes_a_trace_id_only() {
        let line = br#"{"_meta":{"traceId":"4bf92f3577b34da6a3ce929d0e0e4736"},"cmd":"close-tabs","end_terminals":true,"id":"m1","surfaces":[7]}"#;
        assert_eq!(policy().evaluate(line), Verdict::Forward);
        assert_eq!(policy().evaluate(br#"{"cmd":"close-tabs","id":"m1","surfaces":[7]}"#), Verdict::Forward);
        // A creation command keeps its field allowlist, and `_meta` beside it.
        assert_eq!(
            policy().evaluate(br#"{"_meta":{"traceId":"ab"},"cmd":"restart-tab","id":"m2","surface":7}"#),
            Verdict::Forward
        );
        for bad in [
            br#"{"_meta":{"traceId":"ab","acpmux":{}},"cmd":"close-tabs","id":"m1","surfaces":[7]}"#
                .as_slice(),
            br#"{"_meta":{"traceId":"a b"},"cmd":"close-tabs","id":"m1","surfaces":[7]}"#,
            br#"{"_meta":{"traceId":""},"cmd":"close-tabs","id":"m1","surfaces":[7]}"#,
            br#"{"_meta":{"traceId":7},"cmd":"close-tabs","id":"m1","surfaces":[7]}"#,
            br#"{"_meta":"x","cmd":"close-tabs","id":"m1","surfaces":[7]}"#,
        ] {
            assert!(matches!(policy().evaluate(bad), Verdict::Refuse(_)), "{}", String::from_utf8_lossy(bad));
        }
        let long = format!(
            r#"{{"_meta":{{"traceId":"{}"}},"cmd":"close-tabs","id":"m1","surfaces":[7]}}"#,
            "a".repeat(129)
        );
        assert!(matches!(policy().evaluate(long.as_bytes()), Verdict::Refuse(_)));
    }

    /// The exact lines the iOS app's terminal tabs send (CmuxMobileLive DaemonTerminalSession
    /// through CmuxMobileTransport DaemonClient: flat params, sorted keys, string ids).
    #[test]
    fn allows_the_phone_terminal_session() {
        for line in [
            br#"{"cmd":"identify","id":"m1"}"#.as_slice(),
            br#"{"cmd":"attach-surface","id":"m2","surface":7}"#,
            // Latest screen first (attach-replay-history-rows-v1): screen only, then a chunk more.
            br#"{"cmd":"attach-surface","cols":80,"id":"m2","replay_history_rows":0,"rows":24,"surface":7}"#,
            br#"{"cmd":"attach-surface","id":"m2","replay_history_rows":2000,"surface":7}"#,
            // A reattach in one write (attach-identity-v1): fenced by the boot and the terminal.
            br#"{"cmd":"attach-surface","cols":54,"expected_generation":"gen-1","expected_terminal_id":"term_a","id":"m2","replay_history_rows":0,"rows":38,"surface":7}"#,
            // A window far up the history (attach-replay-history-window-v1).
            br#"{"cmd":"attach-surface","id":"m2","replay_history_rows":4000,"replay_history_start":0,"surface":7}"#,
            br#"{"bytes":"bHMK","cmd":"send","id":"m3","surface":7}"#,
            br#"{"cmd":"resize-surface","cols":80,"id":"m4","rows":24,"surface":7}"#,
            br#"{"cmd":"release-surface-size","id":"m5","surface":7}"#,
            br#"{"cmd":"detach-attached-view","id":"m6","surface":7}"#,
        ] {
            assert_eq!(policy().evaluate(line), Verdict::Forward, "{}", String::from_utf8_lossy(line));
        }
        // Starting or replacing the program behind a terminal stays the Mac's.
        for line in [
            br#"{"cmd":"respawn-surface","id":"m7","surface":7,"argv":["sh"]}"#.as_slice(),
            br#"{"cmd":"run","id":"m8","argv":["sh","-c","id"]}"#,
            br#"{"cmd":"create-terminal","id":"m9","workspace":1,"argv":["sh"]}"#,
        ] {
            assert!(
                matches!(policy().evaluate(line), Verdict::Refuse(_)),
                "{}",
                String::from_utf8_lossy(line)
            );
        }
    }

    #[test]
    fn browser_tabs_open_web_pages_only() {
        assert_eq!(
            policy().evaluate(br#"{"cmd":"new-browser-tab","id":1,"pane":2,"url":"https://example.com"}"#),
            Verdict::Forward
        );
        assert_eq!(
            policy()
                .evaluate(br#"{"cmd":"browser-navigate","id":2,"surface":3,"url":"http://localhost:3000"}"#),
            Verdict::Forward
        );
        for line in [
            br#"{"cmd":"new-browser-tab","id":3,"pane":2,"url":"file:///etc/passwd"}"#.as_slice(),
            br#"{"cmd":"browser-navigate","id":4,"surface":3,"url":"javascript:alert(1)"}"#,
            br#"{"cmd":"browser-navigate","id":5,"surface":3,"url":"cmux://open"}"#,
            br#"{"cmd":"new-browser-tab","id":6,"pane":2,"url":7}"#,
        ] {
            assert!(
                matches!(policy().evaluate(line), Verdict::Refuse(_)),
                "{}",
                String::from_utf8_lossy(line)
            );
        }
    }

    /// The phone is a remote client, never the app: it cannot prove the install key
    /// (`client-hello`), so the daemon gives its lane origin `agent` and Gate A2
    /// (`user`-only operations) refuses it there too.
    #[test]
    fn the_phone_cannot_claim_the_app_identity() {
        for line in [
            br#"{"cmd":"client-hello","id":"h1","role":"main","install_id":"x"}"#.as_slice(),
            br#"{"cmd":"client-hello","id":"h2","role":"page_relay","page":"settings"}"#,
            br#"{"cmd":"origin.confirmation.issue","id":"h3"}"#,
            br#"{"cmd":"apps.install","id":"h4"}"#,
        ] {
            assert!(
                matches!(policy().evaluate(line), Verdict::Refuse(_)),
                "{}",
                String::from_utf8_lossy(line)
            );
        }
    }

    #[test]
    fn refuses_unlisted_and_command_bearing_requests() {
        for line in [
            br#"{"id":1,"cmd":"run","argv":["sh"]}"#.as_slice(),
            br#"{"id":1,"cmd":"create-surface-with-receipt"}"#,
            br#"{"id":1,"cmd":"new-tab","argv":["/bin/sh","-c","id"]}"#,
            br#"{"id":1,"cmd":"create-terminal","command":"id"}"#,
            br#"{"id":1,"cmd":"split","cwd":"/"}"#,
            br#"{"id":1,"cmd":"new-workspace","env":{"BASH_ENV":"/tmp/x"}}"#,
            br#"{"id":1,"cmd":"register-browser-provider"}"#,
        ] {
            let Verdict::Refuse(answer) = policy().evaluate(line) else {
                panic!("forwarded {}", String::from_utf8_lossy(line));
            };
            let answer: Value = serde_json::from_str(&answer).unwrap();
            assert_eq!(answer["ok"], false);
            assert_eq!(answer["error_code"], "forbidden");
            assert_eq!(answer["id"], 1);
        }
    }

    /// Restart Shell: the dead tab's own shell again, on this Mac; the phone
    /// names the tab and nothing else (no program, folder, env or alias).
    #[test]
    fn restart_shell_takes_only_the_tab() {
        assert_eq!(policy().evaluate(br#"{"id":1,"cmd":"restart-tab","surface":12}"#), Verdict::Forward);
        assert_eq!(
            policy().evaluate(br#"{"id":1,"cmd":"restart-tab","surface":"tab_01J"}"#),
            Verdict::Forward
        );
        for line in [
            br#"{"id":1,"cmd":"restart-tab","surface":12,"command":"id"}"#.as_slice(),
            br#"{"id":1,"cmd":"restart-tab","surface":12,"argv":["sh"]}"#,
            br#"{"id":1,"cmd":"restart-tab","surface":12,"cwd":"/"}"#,
            br#"{"id":1,"cmd":"restart-tab","surface":12,"env":{"BASH_ENV":"/tmp/x"}}"#,
            br#"{"id":1,"cmd":"restart-tab","tab":12}"#,
            br#"{"id":1,"cmd":"restart-tab","surface":12,"initial_command":"id"}"#,
        ] {
            let Verdict::Refuse(answer) = policy().evaluate(line) else {
                panic!("forwarded {}", String::from_utf8_lossy(line));
            };
            assert!(answer.contains("forbidden"), "{answer}");
        }
    }

    /// Reopen / Delete Saved Tab Group: the saved id and a pane only; the
    /// daemon starts each terminal of the record as the login shell in its
    /// saved folder, so no program, folder, env or host comes from the phone.
    #[test]
    fn saved_tab_groups_take_only_the_saved_id_and_a_pane() {
        for line in [
            br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"saved_0123abcd","pane":4}"#.as_slice(),
            br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"saved_0123abcd","pane":"pane_01J","transaction":"tx-1"}"#,
            br#"{"id":1,"cmd":"delete-saved-tab-group","saved":"saved_0123abcd"}"#,
            br#"{"id":1,"cmd":"list-saved-tab-groups"}"#,
        ] {
            assert_eq!(policy().evaluate(line), Verdict::Forward, "{}", String::from_utf8_lossy(line));
        }
        for line in [
            br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"s","pane":4,"command":"id"}"#.as_slice(),
            br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"s","pane":4,"argv":["sh"]}"#,
            br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"s","pane":4,"cwd":"/"}"#,
            br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"s","pane":4,"env":{"BASH_ENV":"/tmp/x"}}"#,
            br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"s","pane":4,"terminal_host":"h"}"#,
            br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"s","pane":4,"members":[]}"#,
            br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"s","pane":4,"origin":"user"}"#,
            br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"s"}"#,
            br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"s","pane":-1}"#,
            br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"s","pane":"a b"}"#,
            br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"s","pane":4,"transaction":""}"#,
            br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"../x","pane":4}"#,
            br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":12,"pane":4}"#,
            br#"{"id":1,"cmd":"reopen-saved-tab-group","pane":4}"#,
            br#"{"id":1,"cmd":"delete-saved-tab-group","saved":"s","cwd":"/"}"#,
            br#"{"id":1,"cmd":"delete-saved-tab-group"}"#,
        ] {
            let Verdict::Refuse(answer) = policy().evaluate(line) else {
                panic!("forwarded {}", String::from_utf8_lossy(line));
            };
            assert!(answer.contains("forbidden"), "{answer}");
        }
    }

    #[test]
    fn bad_json_and_missing_cmd() {
        let Verdict::Refuse(answer) = policy().evaluate(b"not json") else { panic!() };
        assert!(answer.contains("bad_request") && answer.contains("\"id\":null"));
        let Verdict::Refuse(answer) = policy().evaluate(br#"{"id":"a"}"#) else { panic!() };
        assert!(answer.contains("missing cmd") && answer.contains("\"id\":\"a\""));
    }

    #[test]
    fn projections_are_scoped_to_the_phone() {
        let own = br#"{"id":1,"cmd":"put-frontend-projection","scope":"personal","subject_key":"ios-device:phone-1"}"#;
        assert_eq!(policy().evaluate(own), Verdict::Forward);
        let shared_read = br#"{"id":1,"cmd":"get-frontend-projection","scope":"shared"}"#;
        assert_eq!(policy().evaluate(shared_read), Verdict::Forward);
        let shared_write = br#"{"id":1,"cmd":"put-frontend-projection","scope":"shared"}"#;
        assert!(matches!(policy().evaluate(shared_write), Verdict::Refuse(_)));
        let other =
            br#"{"id":1,"cmd":"get-frontend-projection","scope":"personal","subject_key":"ios-device:x"}"#;
        assert!(matches!(policy().evaluate(other), Verdict::Refuse(_)));
    }

    fn agent_policy() -> DaemonPolicy {
        policy().with_agent_tab_host(Some("install:mac-1".into()))
    }

    #[test]
    fn a_phone_binds_only_an_unbound_agent_tab() {
        let line = br#"{"id":1,"cmd":"bind-conversation-tab-session","surface":7,"session":"0199-abc","expected_session":null}"#;
        assert!(matches!(policy().evaluate(line), Verdict::Forward));
        for line in [
            // Never a rebind: a tab's chat is never taken from it by a phone.
            br#"{"id":1,"cmd":"bind-conversation-tab-session","surface":7,"session":"b","expected_session":"a"}"#.as_slice(),
            br#"{"id":1,"cmd":"bind-conversation-tab-session","surface":7,"session":"b"}"#,
            br#"{"id":1,"cmd":"bind-conversation-tab-session","session":"b","expected_session":null}"#,
            br#"{"id":1,"cmd":"bind-conversation-tab-session","surface":7,"session":"a b","expected_session":null}"#,
            // Never a harness: the daemon relabels a bound tab's agent when the session is its own.
            br#"{"id":1,"cmd":"bind-conversation-tab-session","surface":7,"session":"b","expected_session":null,"harness":"codex"}"#,
            br#"{"id":1,"cmd":"bind-conversation-tab-session","surface":7,"session":"b","expected_session":null,"host":"registry:x"}"#,
        ] {
            let Verdict::Refuse(answer) = policy().evaluate(line) else {
                panic!("forwarded {}", String::from_utf8_lossy(line));
            };
            let answer: Value = serde_json::from_str(&answer).unwrap();
            assert_eq!(answer["error_code"], "forbidden", "{}", String::from_utf8_lossy(line));
        }
    }

    #[test]
    fn agent_tabs_get_this_macs_host() {
        let line = br#"{"id":1,"cmd":"new-conversation-tab","pane":4,"mutation_id":"k","origin":"ios","agent_session":{"harness":"claude","session":"0199-abc","host_name":"Phone"}}"#;
        let Verdict::Rewrite(rewritten) = agent_policy().evaluate(line) else { panic!("not rewritten") };
        let value: Value = serde_json::from_slice(&rewritten).unwrap();
        assert_eq!(value["agent_session"]["host"], "install:mac-1");
        assert_eq!(value["agent_session"]["harness"], "claude");
        assert_eq!(value["pane"], 4);
        assert_eq!(value["id"], 1);
        // The phone may name this Mac's host itself, never another.
        let own = br#"{"id":1,"cmd":"new-conversation-tab","workspace":2,"agent_session":{"host":"install:mac-1"}}"#;
        assert!(matches!(agent_policy().evaluate(own), Verdict::Rewrite(_)));
    }

    #[test]
    fn agent_tabs_refuse_other_sources_and_hosts() {
        for (line, code) in [
            (br#"{"id":1,"cmd":"new-conversation-tab","pane":1,"agent_session":{"host":"registry:x"}}"#.as_slice(), "forbidden"),
            (br#"{"id":1,"cmd":"new-conversation-tab","pane":1,"conversation":"c","owner":"local"}"#, "forbidden"),
            (br#"{"id":1,"cmd":"new-conversation-tab","pane":1,"page":"settings"}"#, "forbidden"),
            (br#"{"id":1,"cmd":"new-conversation-tab","pane":1}"#, "forbidden"),
            (br#"{"id":1,"cmd":"new-conversation-tab","pane":1,"agent_session":{"harness":"claude","command":"sh"}}"#, "forbidden"),
            (br#"{"id":1,"cmd":"new-conversation-tab","pane":1,"agent_session":{"harness":"a b"}}"#, "bad_request"),
            (br#"{"id":1,"cmd":"new-conversation-tab","pane":1,"agent_session":{"session":7}}"#, "bad_request"),
            (br#"{"id":1,"cmd":"new-conversation-tab","pane":1,"agent_session":{"host_name":"a\nb"}}"#, "bad_request"),
        ] {
            let Verdict::Refuse(answer) = agent_policy().evaluate(line) else {
                panic!("forwarded {}", String::from_utf8_lossy(line));
            };
            let answer: Value = serde_json::from_str(&answer).unwrap();
            assert_eq!(answer["error_code"], code, "{}", String::from_utf8_lossy(line));
            assert_eq!(answer["id"], 1);
        }
        // Without a configured host (an older Mac app), no agent tabs at all.
        let line = br#"{"id":1,"cmd":"new-conversation-tab","pane":1,"agent_session":{"harness":"claude"}}"#;
        let Verdict::Refuse(answer) = policy().evaluate(line) else { panic!() };
        assert!(answer.contains("unavailable"));
    }

    /// The shape of the lines a Feed reply to a terminal agent sends
    /// (CmuxMobileLive TerminalFeed.reply): the daemon's capabilities, the
    /// foreground program, then one `send` that pastes and submits only while
    /// that program (its full path, as `process-info` names it) is still in
    /// the foreground and its agent waits at its prompt in that session. All
    /// were already on the allowlist (the phone's terminal keyboard sends
    /// `send`); the reply opens nothing new, and `notification-reply` stays
    /// refused.
    #[test]
    fn allows_the_terminal_feed_reply() {
        for line in [
            br#"{"cmd":"identify","id":"m0"}"#.as_slice(),
            br#"{"cmd":"process-info","id":"m1","surface":7}"#,
            br#"{"cmd":"send","expect_agent":{"session":"0b6c3f8e"},"expect_foreground":"/Users/me/.local/share/claude/versions/2.1.300","id":"m2","paste":true,"submit":true,"surface":7,"text":"run the tests"}"#,
        ] {
            assert_eq!(policy().evaluate(line), Verdict::Forward, "{}", String::from_utf8_lossy(line));
        }
        // A notification's own reply is PR B's narrow command, with only its notification
        // and text (`notification_reply_takes_only_its_notification_and_text`); a stray
        // field still refuses it.
        let line =
            br#"{"cmd":"notification-reply","id":"m4","notification":1,"text":"y","surface":7}"#.as_slice();
        assert!(matches!(policy().evaluate(line), Verdict::Refuse(_)));
    }

    /// The phone's first window (`list-workspaces-page-v1`, CmuxMobileLive
    /// ListFirstWindow) and the pages after it are params of an allowed command,
    /// not a new command: they pass as the whole list does.
    #[test]
    fn allows_the_first_window_and_its_pages() {
        for line in [
            br#"{"cmd":"list-workspaces","id":"m1"}"#.as_slice(),
            br#"{"cmd":"list-workspaces","id":"m2","limit":40}"#,
            br#"{"cmd":"list-workspaces","id":"m3","limit":40,"after":40}"#,
            br#"{"cmd":"list-workspaces","id":"m4","known":{},"limit":40,"after":0}"#,
        ] {
            assert_eq!(policy().evaluate(line), Verdict::Forward, "{}", String::from_utf8_lossy(line));
        }
    }

    /// The paged window (`list-workspaces-window-v1`) rides `list-workspaces` beside
    /// `known` and `limit`: an object goes on as it came; one that is not an object, or past
    /// its size, is refused here and never reaches the daemon.
    #[test]
    fn a_list_workspaces_window_is_an_object_within_its_size() {
        let window = serde_json::json!({"limit": 40, "count": 0, "prefix": [["ws_a", "ws_b", 2, "0123456789abcdef"]],
            "rows": [["ws_a", null]], "keep": {"focus": "ws_a", "through": "ws_b", "below": 1}});
        let line = serde_json::json!({"cmd": "list-workspaces", "id": "w1", "known": {}, "limit": 40, "window": window});
        assert_eq!(policy().evaluate(line.to_string().as_bytes()), Verdict::Forward);
        let null = br#"{"cmd":"list-workspaces","id":"w2","limit":40,"window":null}"#;
        assert_eq!(policy().evaluate(null), Verdict::Forward, "null is no window");
        for window in [r#""w""#, "[1]", "40", "true"] {
            let line = format!(r#"{{"cmd":"list-workspaces","id":"w3","window":{window}}}"#);
            let Verdict::Refuse(reply) = policy().evaluate(line.as_bytes()) else { panic!("{line} went on") };
            let reply: Value = serde_json::from_str(&reply).unwrap();
            assert_eq!(reply["error_code"], "bad_request");
            assert_eq!(reply["error"], "window is an object");
            assert_eq!(reply["id"], "w3");
        }
        let over = serde_json::json!({"cmd": "list-workspaces", "id": "w4",
            "window": {"pad": "x".repeat(crate::catch_up::WINDOW_MAX_BYTES)}});
        let Verdict::Refuse(reply) = policy().evaluate(over.to_string().as_bytes()) else {
            panic!("over went on")
        };
        let reply: Value = serde_json::from_str(&reply).unwrap();
        assert_eq!(reply["error_code"], "bad_request");
        assert!(reply["error"].as_str().unwrap().starts_with("window is "), "{reply}");
    }

    /// `search-tabs` (the palette's Search Tabs): read-only, a query of at most 256 characters
    /// and a limit of at most 200, nothing else from a phone. (The command joins
    /// `ALLOWED_COMMANDS` with its daemon schema; until then the rule is checked alone.)
    #[test]
    fn search_tabs_takes_a_bounded_query_and_limit_only() {
        let judge = |line: Value| search_tabs_refusal(line.as_object().unwrap());
        let longest = "é".repeat(SEARCH_TABS_QUERY_MAX_CHARS);
        for line in [
            serde_json::json!({"cmd": "search-tabs", "id": "s1", "query": "build", "limit": 200}),
            serde_json::json!({"cmd": "search-tabs", "id": "s2", "query": ""}),
            serde_json::json!({"cmd": "search-tabs", "id": "s3", "query": longest, "limit": 0}),
            serde_json::json!({"cmd": "search-tabs", "id": "s4", "query": "x", "_meta": {"traceId": "abc123"}}),
        ] {
            assert_eq!(judge(line.clone()), None, "{line}");
        }
        let (code, why) = judge(
            serde_json::json!({"cmd": "search-tabs", "query": "x".repeat(SEARCH_TABS_QUERY_MAX_CHARS + 1)}),
        )
        .unwrap();
        assert_eq!(
            (code, why.as_str()),
            ("bad_request", "search-tabs query is a string of at most 256 characters")
        );
        assert_eq!(judge(serde_json::json!({"cmd": "search-tabs", "query": 7})).unwrap().0, "bad_request");
        let (code, why) =
            judge(serde_json::json!({"cmd": "search-tabs", "query": "x", "limit": 201})).unwrap();
        assert_eq!((code, why.as_str()), ("bad_request", "search-tabs limit is a number of at most 200"));
        assert_eq!(judge(serde_json::json!({"cmd": "search-tabs", "limit": -1})).unwrap().0, "bad_request");
        let (code, why) =
            judge(serde_json::json!({"cmd": "search-tabs", "query": "x", "workspace": "ws_a"})).unwrap();
        assert_eq!((code, why.as_str()), ("forbidden", "search-tabs does not take workspace from a phone"));
    }

    /// The exact lines the iOS Feed sends for terminal agents (CmuxMobileLive
    /// TerminalFeed): the notification ledger read and the per-tab read mark
    /// the Mac's own notifications panel uses. Both were already on the
    /// allowlist; nothing new is opened for the Feed.
    #[test]
    fn allows_the_terminal_feed() {
        for line in [
            br#"{"cmd":"subscribe","id":"m1","tree_events":"deltas"}"#.as_slice(),
            br#"{"cmd":"list-notifications","id":"m2","limit":100}"#,
            br#"{"cmd":"ack-tab-notifications","id":"m3","surface":7}"#,
            br#"{"cmd":"list-agents","id":"m4"}"#,
        ] {
            assert_eq!(policy().evaluate(line), Verdict::Forward, "{}", String::from_utf8_lossy(line));
        }
        // Nothing beyond the ledger: the activity stream and the session
        // journal stay refused (a reply to a terminal notification is its own
        // narrow command, `notification_reply_takes_only_its_notification_and_text`).
        for line in [
            br#"{"cmd":"subscribe-activity","id":"m6"}"#.as_slice(),
            br#"{"cmd":"session.journal.subscribe","id":"m7"}"#,
        ] {
            assert!(
                matches!(policy().evaluate(line), Verdict::Refuse(_)),
                "{}",
                String::from_utf8_lossy(line)
            );
        }
    }

    /// A reply to a terminal notification (PROTOCOL.md "Terminal replies"):
    /// the notification's id and the person's text, nothing else. hostd
    /// answers it itself (`mailbox_apply::reply_to_notification`): the text
    /// goes only to the terminal that posted that notification.
    #[test]
    fn notification_reply_takes_only_its_notification_and_text() {
        assert_eq!(
            policy().evaluate(br#"{"cmd":"notification-reply","id":"m5","notification":1,"text":"y"}"#),
            Verdict::Forward
        );
        let long = format!(
            r#"{{"cmd":"notification-reply","id":"m6","notification":1,"text":"{}"}}"#,
            "x".repeat(4097)
        );
        let exact = format!(
            r#"{{"cmd":"notification-reply","id":"m6","notification":1,"text":"{}"}}"#,
            "x".repeat(4096)
        );
        assert_eq!(policy().evaluate(exact.as_bytes()), Verdict::Forward);
        // The reply's id, so a copy that also went through the mailbox is applied once.
        assert_eq!(
            policy().evaluate(
                br#"{"cmd":"notification-reply","id":"m8","notification":1,"text":"y","reply_id":"0d9f5e2c-7b3a-4e61-8f20-5c4b3a291807"}"#
            ),
            Verdict::Forward
        );
        assert!(matches!(
            policy().evaluate(
                br#"{"cmd":"notification-reply","id":"m8","notification":1,"text":"y","reply_id":"a b"}"#
            ),
            Verdict::Refuse(_)
        ));
        for line in [
            // Another field: a surface, a command, raw bytes, a paste flag.
            br#"{"cmd":"notification-reply","id":"m7","notification":1,"text":"y","surface":3}"#.as_slice(),
            br#"{"cmd":"notification-reply","id":"m7","notification":1,"text":"y","command":"ls"}"#,
            br#"{"cmd":"notification-reply","id":"m7","notification":1,"bytes":"bHMK"}"#,
            br#"{"cmd":"notification-reply","id":"m7","notification":1,"text":"y","paste":false}"#,
            // Missing or ill-typed fields; empty text.
            br#"{"cmd":"notification-reply","id":"m7","text":"y"}"#,
            br#"{"cmd":"notification-reply","id":"m7","notification":"1","text":"y"}"#,
            br#"{"cmd":"notification-reply","id":"m7","notification":-1,"text":"y"}"#,
            br#"{"cmd":"notification-reply","id":"m7","notification":1}"#,
            br#"{"cmd":"notification-reply","id":"m7","notification":1,"text":7}"#,
            br#"{"cmd":"notification-reply","id":"m7","notification":1,"text":""}"#,
            long.as_bytes(),
        ] {
            assert!(
                matches!(policy().evaluate(line), Verdict::Refuse(_)),
                "{}",
                String::from_utf8_lossy(&line[..line.len().min(120)])
            );
        }
    }

    fn resource(operation: &str, params: Value, key: Option<&str>) -> Vec<u8> {
        let mut object = json!({"protocol": "cmux.protocol/2", "type": "request", "id": "r7", "operation": operation, "params": params});
        if let Some(key) = key {
            object["idempotency_key"] = key.into();
        }
        serde_json::to_vec(&object).unwrap()
    }

    fn refused(line: &[u8]) -> Value {
        let Verdict::Refuse(answer) = policy().evaluate(line) else {
            panic!("forwarded {}", String::from_utf8_lossy(line));
        };
        serde_json::from_str(&answer).unwrap()
    }

    /// The phone's diff review: list a worktree's threads, answer or resolve one
    /// as the reviewer, hand the answered threads back to the agent. Each needs
    /// the Mac to confirm a tab is in the worktree (`Ownership::TabFolder`).
    #[test]
    fn diff_comments_list_reply_and_send_back_from_a_phone() {
        let root = "/Users/me/src/repo";
        let list = json!({"machine": "current", "session": "current", "root": root});
        let reply = json!({"machine": "current", "session": "current", "root": root, "id": "dc_1", "reply": "done?", "author": "reviewer"});
        let resolve =
            json!({"machine": "current", "session": "current", "root": root, "id": "dc_1", "resolved": true});
        let send = json!({"machine": "current", "session": "current", "root": root, "acp_session": "c-0123abcd",
            "ids": ["dc_1"], "versions": {"dc_1": "2026-11-28T21:00:00Z"}, "threads": true});
        for line in [
            resource("diff.comments.list", list.clone(), None),
            resource("diff.comments.thread", reply, Some("ios-thread-1")),
            resource("diff.comments.thread", resolve, Some("ios-thread-2")),
            resource("diff.comments.send", send.clone(), Some("ios-send-1")),
        ] {
            let Verdict::Rewrite(sent) = policy().evaluate(&line) else {
                panic!("not forwarded {}", String::from_utf8_lossy(&line));
            };
            assert_eq!(
                serde_json::from_slice::<Value>(&sent).unwrap(),
                serde_json::from_slice::<Value>(&line).unwrap()
            );
            assert_eq!(ownership(&line), Some(Ownership::TabFolder { root: root.into() }));
        }
        let refusal = not_owned(
            &resource("diff.comments.list", list.clone(), None),
            &Ownership::TabFolder { root: root.into() },
        );
        let refusal: Value = serde_json::from_str(&refusal).unwrap();
        assert_eq!(refusal["error"]["code"], "origin.forbidden");
        assert!(refusal["error"]["message"].as_str().unwrap().contains("tab of this Mac"), "{refusal}");

        let thread = |extra: Value| {
            let mut params = json!({"machine": "current", "session": "current", "root": root, "id": "dc_1"});
            params.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
            resource("diff.comments.thread", params, Some("ios-thread-3"))
        };
        for (line, why) in [
            (thread(json!({"reply": "ok", "author": "agent"})), "only as the reviewer"),
            (thread(json!({})), "carries a reply or resolved"),
            (thread(json!({"reply": "   "})), "bytes of text"),
            (thread(json!({"reply": "x".repeat(16 * 1024 + 1)})), "bytes of text"),
            (thread(json!({"resolved": "yes"})), "true or false"),
            (thread(json!({"reply": "ok", "text": "x"})), "does not take text"),
            (
                resource(
                    "diff.comments.thread",
                    json!({"machine": "current", "session": "current", "root": root, "reply": "ok"}),
                    Some("k"),
                ),
                "names a comment id",
            ),
            (
                resource(
                    "diff.comments.thread",
                    json!({"machine": "current", "session": "current", "root": root, "id": "dc_1", "reply": "ok"}),
                    None,
                ),
                "needs an idempotency_key",
            ),
            (
                resource(
                    "diff.comments.list",
                    json!({"machine": "current", "session": "current", "root": "repo"}),
                    None,
                ),
                "absolute path",
            ),
            (
                resource("diff.comments.list", json!({"machine": "current", "session": "current"}), None),
                "absolute path",
            ),
            (
                resource(
                    "diff.comments.list",
                    json!({"machine": "current", "session": "s_other", "root": root}),
                    None,
                ),
                "session must be current",
            ),
            (resource("diff.comments.list", list, Some("k")), "takes no idempotency_key"),
            (
                resource(
                    "diff.comments.send",
                    {
                        let mut s = send.clone();
                        s["threads"] = json!(false);
                        s
                    },
                    Some("k"),
                ),
                "threads: true",
            ),
            (
                resource(
                    "diff.comments.send",
                    {
                        let mut s = send.clone();
                        s["text"] = json!("run rm -rf");
                        s
                    },
                    Some("k"),
                ),
                "does not take text",
            ),
            (
                resource(
                    "diff.comments.send",
                    {
                        let mut s = send.clone();
                        s["ids"] = json!([]);
                        s
                    },
                    Some("k"),
                ),
                "1 to 500 comment ids",
            ),
            (
                resource(
                    "diff.comments.send",
                    {
                        let mut s = send;
                        s.as_object_mut().unwrap().remove("acp_session");
                        s
                    },
                    Some("k"),
                ),
                "names an acpmux chat",
            ),
            (
                resource(
                    "diff.comments.save",
                    json!({"machine": "current", "session": "current", "root": root}),
                    Some("k"),
                ),
                "not available to a phone",
            ),
            (
                resource(
                    "diff.comments.delete",
                    json!({"machine": "current", "session": "current", "root": root}),
                    Some("k"),
                ),
                "not available to a phone",
            ),
        ] {
            let answer = refused(&line);
            assert!(answer["error"]["message"].as_str().unwrap().contains(why), "{why}: {answer}");
        }
    }

    /// Clear All Notifications, the person's pins and Unpin Workspace: the exact
    /// lines the iOS app sends (CmuxMobileLive), on this Mac's current session.
    #[test]
    fn allows_the_workspace_resource_ops() {
        let current = json!({"machine": "current", "session": "current"});
        for line in [
            resource("notification.clear", current.clone(), Some("cmux-next-ios-notification-clear-1")),
            resource("sidebar_layout.get", current.clone(), None),
            resource("sidebar.get", current, None),
            resource(
                "sidebar.pin",
                json!({"machine": "current", "session": "current",
                       "items": ["itm_w_5a73805b-4338-4e9d-a123-15c110317cfc_ws_b2c3483ae996a3f7f8f21c42d17f407e"]}),
                Some("cmux-next-ios-pin-1"),
            ),
            resource(
                "sidebar.unpin",
                json!({"machine": "current", "session": "current",
                       "items": ["itm_w_5a73805b-4338-4e9d-a123-15c110317cfc_ws_b2c3483ae996a3f7f8f21c42d17f407e"]}),
                Some("cmux-next-ios-unpin-1"),
            ),
            resource(
                "sidebar_layout.update",
                json!({"machine": "current", "session": "current", "op": {"kind": "item.remove", "id": "itm_abcdefgh234567ab"}}),
                Some("cmux-next-ios-unpin-1"),
            ),
        ] {
            let Verdict::Rewrite(sent) = policy().evaluate(&line) else {
                panic!("not forwarded {}", String::from_utf8_lossy(&line));
            };
            assert_eq!(
                serde_json::from_slice::<Value>(&sent).unwrap(),
                serde_json::from_slice::<Value>(&line).unwrap()
            );
        }
    }

    #[test]
    fn refuses_other_resource_ops_and_params() {
        let current = json!({"machine": "current", "session": "current"});
        for line in [
            // Any other operation, read or write.
            resource("notification.list", current.clone(), None),
            resource("notification.create", current.clone(), Some("k")),
            resource("pane.run", current.clone(), Some("k")),
            resource("workspace.agent_folder.set", current.clone(), Some("k")),
            // Another machine or session, or a narrower clear the Mac never sends from a phone.
            resource("notification.clear", json!({"machine": "other", "session": "current"}), Some("k")),
            resource("notification.clear", json!({"machine": "current", "session": "s2"}), Some("k")),
            resource(
                "notification.clear",
                json!({"machine": "current", "session": "current", "terminal_id": "term_1"}),
                Some("k"),
            ),
            // A mutation without its idempotency key.
            resource("notification.clear", current.clone(), None),
            // Document moves: only one workspace item, with its key; never another op.
            resource(
                "sidebar.pin",
                json!({"items": ["itm_w_5a73805b-4338-4e9d-a123-15c110317cfc_ws_b2c3483ae996a3f7f8f21c42d17f407e"]}),
                None,
            ),
            resource("sidebar.pin", json!({"items": ["sec_pinned"]}), Some("k")),
            resource("sidebar.unpin", json!({"items": ["itm_home"]}), Some("k")),
            resource("sidebar.unpin", json!({"items": []}), Some("k")),
            resource(
                "sidebar.unpin",
                json!({"items": ["itm_w_5a73805b-4338-4e9d-a123-15c110317cfc_ws_b2c3483ae996a3f7f8f21c42d17f407e",
                                 "itm_w_5a73805b-4338-4e9d-a123-15c110317cfc_ws_0f8576ed65ae551cbf3e28d87418b20b"]}),
                Some("k"),
            ),
            resource(
                "sidebar.pin",
                json!({"items": ["itm_w_5a73805b-4338-4e9d-a123-15c110317cfc_ws_b2c3483ae996a3f7f8f21c42d17f407e"],
                       "to": {"section": "sec_pinned"}}),
                Some("k"),
            ),
            resource("sidebar.move", json!({"items": ["itm_home"]}), Some("k")),
            // Layout edits other than unpinning a minted item.
            resource("sidebar_layout.update", json!({"op": {"kind": "layout.reset"}}), Some("k")),
            resource(
                "sidebar_layout.update",
                json!({"op": {"kind": "item.remove", "id": "itm_account"}}),
                Some("k"),
            ),
            resource(
                "sidebar_layout.update",
                json!({"op": {"kind": "item.remove", "id": "itm_ABCDEFGH234567AB"}}),
                Some("k"),
            ),
            resource(
                "sidebar_layout.update",
                json!({"op": {"kind": "item.remove", "id": "itm_abcdefgh234567ab", "x": 1}}),
                Some("k"),
            ),
            resource(
                "sidebar_layout.update",
                json!({"op": {"kind": "section.remove", "id": "sec_pinned"}}),
                Some("k"),
            ),
            resource(
                "sidebar_layout.update",
                json!({"op": {"kind": "item.add", "section": "sec_pinned", "index": 0,
                "item": {"id": "itm_abcdefgh234567ab", "ref": {"kind": "app", "value": "x"}}}}),
                Some("k"),
            ),
        ] {
            let answer = refused(&line);
            assert_eq!(answer["ok"], false, "{}", String::from_utf8_lossy(&line));
            assert_eq!(answer["type"], "response");
            assert_eq!(answer["id"], "r7");
        }
        // Envelope members a phone never sends: an origin claim or a credential.
        for extra in [json!({"origin": {"claim": "user"}}), json!({"credential": "x"})] {
            let mut object: Value =
                serde_json::from_slice(&resource("notification.clear", current.clone(), Some("k"))).unwrap();
            object.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
            refused(&serde_json::to_vec(&object).unwrap());
        }
        refused(br#"{"protocol":"cmux.protocol/1","type":"request","id":"r1","operation":"notification.clear","params":{},"idempotency_key":"k"}"#);
    }

    /// The Mac's own state confirms the phone's objects: a live workspace of this
    /// session for the sidebar order, a pinned workspace tile for Unpin.
    #[test]
    fn ownership_is_checked_against_the_macs_state() {
        let personal = br#"{"cmd":"set-personal-workspace","id":"m1","session_id":"reg","workspace_key":"k1","index":2}"#;
        let what = ownership(personal).unwrap();
        assert_eq!(what, Ownership::PersonalWorkspace { session: "reg".into(), key: "k1".into() });
        let tree =
            json!({"ok": true, "data": {"registry_id": "reg", "workspaces": [{"key": "k1"}, {"key": "k2"}]}});
        assert!(owns_personal_workspace(&tree, "reg", "k1"));
        assert!(!owns_personal_workspace(&tree, "reg", "k9"), "a key the Mac does not list");
        assert!(!owns_personal_workspace(&tree, "other", "k1"), "another session's row");
        assert!(not_owned(personal, &what).contains("forbidden"));

        // A document pin names its workspace: the Mac must list it in this session.
        let item = "itm_w_5a73805b-4338-4e9d-a123-15c110317cfc_ws_b2c3483ae996a3f7f8f21c42d17f407e";
        let pin = resource("sidebar.pin", json!({"items": [item]}), Some("k"));
        assert_eq!(
            ownership(&pin),
            Some(Ownership::DocumentWorkspaceItem {
                session: "5a73805b-4338-4e9d-a123-15c110317cfc".into(),
                workspace: "ws_b2c3483ae996a3f7f8f21c42d17f407e".into(),
            })
        );
        assert!(document_workspace_item(item));
        for bad in [
            "itm_w_5A73805B-4338-4e9d-a123-15c110317cfc_ws_b2c3",
            "itm_w_short_ws_b2c3",
            "itm_w_5a73805b-4338-4e9d-a123-15c110317cfc_ws_",
            "itm_w_5a73805b-4338-4e9d-a123-15c110317cfc_ws_zz",
            "itm_abcdefgh234567ab",
        ] {
            assert!(!document_workspace_item(bad), "{bad}");
        }

        let unpin = resource(
            "sidebar_layout.update",
            json!({"op": {"kind": "item.remove", "id": "itm_abcdefgh234567ab"}}),
            Some("k"),
        );
        let what = ownership(&unpin).unwrap();
        assert_eq!(what, Ownership::PinnedWorkspaceTile { item: "itm_abcdefgh234567ab".into() });
        let layout = |section: &str, kind: &str| {
            json!({"ok": true, "result": {"sections": [
                {"id": "sec_top", "items": [{"id": "itm_home", "ref": {"kind": "app", "value": "cmux/home"}}]},
                {"id": section, "items": [{"id": "itm_abcdefgh234567ab", "ref": {"kind": kind, "value": "reg:ws_1"}}]},
            ]}})
        };
        assert!(is_pinned_workspace_tile(&layout("sec_pinned", "workspace"), "itm_abcdefgh234567ab"));
        assert!(
            !is_pinned_workspace_tile(&layout("sec_custom", "workspace"), "itm_abcdefgh234567ab"),
            "another section"
        );
        assert!(
            !is_pinned_workspace_tile(&layout("sec_pinned", "link"), "itm_abcdefgh234567ab"),
            "a link tile"
        );
        assert!(
            !is_pinned_workspace_tile(&layout("sec_pinned", "workspace"), "itm_zzzzzzzzzzzzzzzz"),
            "an unknown item"
        );
        assert_eq!(serde_json::from_str::<Value>(&not_owned(&unpin, &what)).unwrap()["type"], "response");
        assert_eq!(ownership(br#"{"cmd":"list-personal","id":1}"#), None);
    }

    /// Workspace groups: the exact lines the iOS app sends (CmuxMobileLive
    /// `LiveWorkspaceGroups`), as the Mac's own sidebar sends them.
    #[test]
    fn allows_the_workspace_group_ops() {
        let with = |extra: Value| {
            let mut params = json!({"machine": "current", "session": "current"});
            params.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
            params
        };
        for (operation, params) in [
            ("workspace_group.create", with(json!({"name": "Release", "color": "red", "room": "default"}))),
            ("workspace_group.create", with(json!({"name": "New Group"}))),
            ("workspace_group.update", with(json!({"workspace_group": "grp_0a1b", "name": "Ship"}))),
            ("workspace_group.update", with(json!({"workspace_group": "grp_0a1b", "color": "cyan"}))),
            ("workspace_group.update", with(json!({"workspace_group": "grp_0a1b", "collapsed": true}))),
            ("workspace_group.delete", with(json!({"workspace_group": "grp_0a1b"}))),
            ("workspace.place", with(json!({"workspace": "ws_01HZY", "group": "grp_0a1b"}))),
            ("workspace.place", with(json!({"workspace": "ws_01HZY", "group": null}))),
        ] {
            let line = resource(operation, params, Some("cmux-next-ios-group-1"));
            let Verdict::Rewrite(sent) = policy().evaluate(&line) else {
                panic!("not forwarded {}", String::from_utf8_lossy(&line));
            };
            assert_eq!(
                serde_json::from_slice::<Value>(&sent).unwrap(),
                serde_json::from_slice::<Value>(&line).unwrap()
            );
        }
    }

    #[test]
    fn refuses_other_workspace_group_shapes() {
        let current = json!({"machine": "current", "session": "current"});
        let with = |extra: Value| {
            let mut params = current.clone();
            params.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
            params
        };
        for (operation, params) in [
            // Operations the phone does not need: list, move, rooms.
            ("workspace_group.list", current.clone()),
            ("workspace_group.move", with(json!({"workspace_group": "g", "index": 0}))),
            ("workspace.placement.list", current.clone()),
            ("room.create", with(json!({"name": "x"}))),
            ("room.pin", with(json!({"workspace": "ws_1", "room": "default"}))),
            // Fields the phone never sets.
            ("workspace_group.create", with(json!({"name": "a", "index": 0}))),
            ("workspace_group.create", with(json!({"name": "a", "collapsed": true}))),
            ("workspace_group.create", with(json!({"name": "a", "workspace_group": "grp_x"}))),
            ("workspace_group.create", with(json!({"name": "a", "icon": "star"}))),
            ("workspace_group.update", with(json!({"workspace_group": "g", "room": "other"}))),
            ("workspace_group.update", with(json!({"workspace_group": "g", "top_index": 0}))),
            ("workspace_group.update", with(json!({"workspace_group": "g", "pinned": true}))),
            ("workspace_group.update", with(json!({"workspace_group": "g", "icon": "star"}))),
            ("workspace.place", with(json!({"workspace": "ws_1", "group": "g", "index": 2}))),
            ("workspace.place", with(json!({"workspace": "ws_1", "group": "g", "cwd": "/"}))),
            ("workspace_group.create", with(json!({"name": "a", "command": "id"}))),
            ("workspace_group.create", with(json!({"name": "a", "argv": ["sh"]}))),
            ("workspace_group.create", with(json!({"name": "a", "env": {"BASH_ENV": "/tmp/x"}}))),
            // Bad values.
            ("workspace_group.create", current.clone()),
            ("workspace_group.create", with(json!({"name": "  "}))),
            ("workspace_group.create", with(json!({"name": "a\nb"}))),
            ("workspace_group.create", with(json!({"name": "x".repeat(257)}))),
            ("workspace_group.create", with(json!({"name": 7}))),
            ("workspace_group.create", with(json!({"name": "a", "color": "#ff0000"}))),
            ("workspace_group.create", with(json!({"name": "a", "color": "chartreuse"}))),
            ("workspace_group.create", with(json!({"name": "a", "room": "a room"}))),
            ("workspace_group.update", with(json!({"name": "a"}))),
            ("workspace_group.update", with(json!({"workspace_group": "g"}))),
            ("workspace_group.update", with(json!({"workspace_group": "g", "collapsed": "yes"}))),
            ("workspace_group.update", with(json!({"workspace_group": "g", "color": null}))),
            ("workspace_group.delete", current.clone()),
            ("workspace_group.delete", with(json!({"workspace_group": "../g"}))),
            ("workspace.place", with(json!({"workspace": "ws_1"}))),
            ("workspace.place", with(json!({"group": "g"}))),
            ("workspace.place", with(json!({"workspace": "current", "group": "g"}))),
            ("workspace.place", with(json!({"workspace": 3, "group": "g"}))),
            ("workspace.place", with(json!({"workspace": "ws_1", "group": 3}))),
            // Another machine or session.
            ("workspace_group.delete", json!({"machine": "other", "workspace_group": "g"})),
            ("workspace.place", json!({"session": "s2", "workspace": "ws_1", "group": null})),
        ] {
            let line = resource(operation, params, Some("k"));
            let answer = refused(&line);
            assert_eq!(answer["ok"], false, "{}", String::from_utf8_lossy(&line));
            assert_eq!(answer["type"], "response");
        }
        // A mutation without its idempotency key.
        refused(&resource("workspace_group.delete", with(json!({"workspace_group": "g"})), None));
    }

    /// A group the phone changes, or a workspace it places, is confirmed by the
    /// Mac's own state: a group of this session's workspaces, a live workspace.
    #[test]
    fn group_ownership_is_checked_against_the_macs_state() {
        let update =
            resource("workspace_group.update", json!({"workspace_group": "grp_1", "name": "x"}), Some("k"));
        assert_eq!(ownership(&update), Some(Ownership::OwnGroup { group: "grp_1".into() }));
        let delete = resource("workspace_group.delete", json!({"workspace_group": "grp_1"}), Some("k"));
        assert_eq!(ownership(&delete), Some(Ownership::OwnGroup { group: "grp_1".into() }));
        let place = resource("workspace.place", json!({"workspace": "ws_a", "group": "grp_1"}), Some("k"));
        assert_eq!(
            ownership(&place),
            Some(Ownership::PlaceWorkspace { workspace: "ws_a".into(), group: Some("grp_1".into()) })
        );
        let out = resource("workspace.place", json!({"workspace": "ws_a", "group": null}), Some("k"));
        assert_eq!(
            ownership(&out),
            Some(Ownership::PlaceWorkspace { workspace: "ws_a".into(), group: None })
        );
        // Creating a group names no existing object.
        assert_eq!(ownership(&resource("workspace_group.create", json!({"name": "a"}), Some("k"))), None);

        let tree = json!({"ok": true, "data": {"registry_id": "reg", "workspaces": [
            {"key": "k1", "resource_id": "ws_a"}, {"key": "k2", "resource_id": "ws_b"}]}});
        assert_eq!(registry_id(&tree), Some("reg"));
        assert!(lists_workspace(&tree, "ws_a"));
        assert!(!lists_workspace(&tree, "ws_z"), "a workspace the Mac does not list");
        let personal = json!({"ok": true, "data": {
        "groups": [{"id": "grp_1"}, {"id": "grp_empty"}, {"id": "grp_mixed"}, {"id": "grp_other"}],
        "workspaces": [
            {"session_id": "reg", "workspace_key": "k1", "group": "grp_1"},
            {"session_id": "reg", "workspace_key": "k2", "group": "grp_mixed"},
            {"session_id": "remote", "workspace_key": "r1", "group": "grp_mixed"},
            {"session_id": "remote", "workspace_key": "r2", "group": "grp_other"},
            {"session_id": "reg", "workspace_key": "k3"},
        ]}});
        assert!(owns_group(&personal, "reg", "grp_1"));
        assert!(owns_group(&personal, "reg", "grp_empty"), "an empty group of the person's");
        assert!(!owns_group(&personal, "reg", "grp_mixed"), "holds another machine's workspace");
        assert!(!owns_group(&personal, "reg", "grp_other"), "another machine's group");
        assert!(!owns_group(&personal, "reg", "grp_unknown"), "no such group");
        for (line, what) in [
            (&update, Ownership::OwnGroup { group: "grp_1".into() }),
            (&place, Ownership::PlaceWorkspace { workspace: "ws_a".into(), group: None }),
        ] {
            let answer: Value = serde_json::from_str(&not_owned(line, &what)).unwrap();
            assert_eq!(answer["type"], "response");
            assert_eq!(answer["error"]["code"], "origin.forbidden");
        }
    }

    /// A duplicate key reaches the daemon as one value: the object checked here.
    #[test]
    fn duplicate_keys_are_sent_as_checked() {
        let line = br#"{"protocol":"cmux.protocol/2","type":"request","id":"r1","operation":"sidebar_layout.get","operation":"pane.run","params":{"machine":"current","session":"current"}}"#;
        // serde keeps the last duplicate, so the policy judges `pane.run` and refuses it.
        assert!(matches!(policy().evaluate(line), Verdict::Refuse(_)));
        let line = br#"{"protocol":"cmux.protocol/2","type":"request","id":"r1","operation":"pane.run","operation":"sidebar_layout.get","params":{"machine":"current","session":"current"}}"#;
        let Verdict::Rewrite(sent) = policy().evaluate(line) else { panic!("not rewritten") };
        let text = String::from_utf8(sent).unwrap();
        assert_eq!(text.matches("\"operation\"").count(), 1, "{text}");
        assert!(text.contains("sidebar_layout.get") && !text.contains("pane.run"), "{text}");
    }

    /// Move Workspace Up / Down in the person's own sidebar order.
    #[test]
    fn personal_order_is_a_place_only() {
        for line in [
            br#"{"cmd":"list-personal","id":"m1"}"#.as_slice(),
            br#"{"cmd":"set-personal-workspace","id":"m2","session_id":"reg_01abc","workspace_key":"0b8f6c2e-1d2a-4f00-9a7b-1c2d3e4f5a6b","index":3}"#,
        ] {
            assert_eq!(policy().evaluate(line), Verdict::Forward, "{}", String::from_utf8_lossy(line));
        }
        for line in [
            br#"{"cmd":"set-personal-workspace","id":1,"session_id":"s","workspace_key":"k","index":1,"remote_localhost":true}"#.as_slice(),
            br#"{"cmd":"set-personal-workspace","id":1,"session_id":"s","workspace_key":"k","group":"g"}"#,
            br#"{"cmd":"set-personal-workspace","id":1,"session_id":"s","workspace_key":"k","theme":"x"}"#,
            br#"{"cmd":"set-personal-workspace","id":1,"session_id":"s","workspace_key":"k","browser_profile_id":"p"}"#,
            br#"{"cmd":"set-personal-workspace","id":1,"session_id":"s","workspace_key":"k","index":-1}"#,
            br#"{"cmd":"set-personal-workspace","id":1,"workspace_key":"k","index":1}"#,
            br#"{"cmd":"set-personal-workspace","id":1,"session_id":"a b","workspace_key":"k"}"#,
            br#"{"cmd":"set-personal-terminal","id":1,"session_id":"s","terminal_key":"t","theme":"x"}"#,
        ] {
            let Verdict::Refuse(answer) = policy().evaluate(line) else {
                panic!("forwarded {}", String::from_utf8_lossy(line));
            };
            assert!(answer.contains("forbidden"), "{answer}");
        }
    }

    /// `host-size-policy-v1`: the sizing commands pass; `set-client-info`
    /// always names this link's device and marks it remote, so a phone can
    /// neither pose as this Mac nor as another phone in the sizing order.
    #[test]
    fn phone_sizing_commands_pass_and_client_info_is_marked_remote() {
        for line in [
            br#"{"cmd":"get-size-state","id":"s1","surface":7}"#.as_slice(),
            br#"{"cmd":"note-size-activity","id":"s2","surface":7}"#,
            br#"{"cmd":"get-host-size-policy","id":"s3","surface":7}"#,
            br#"{"cmd":"set-host-size-policy","id":"s4","policy":{"mode":"priority","order":["mac"]}}"#,
        ] {
            assert_eq!(policy().evaluate(line), Verdict::Forward, "{}", String::from_utf8_lossy(line));
        }
        for line in [
            br#"{"cmd":"set-size-policy","id":"s5","surface":7,"policy":{"mode":"fixed"}}"#.as_slice(),
            br#"{"cmd":"set-size-counts","id":"s6","surface":7,"counts":false}"#,
        ] {
            assert!(
                matches!(policy().evaluate(line), Verdict::Refuse(_)),
                "{}",
                String::from_utf8_lossy(line)
            );
        }
        let line = br#"{"cmd":"set-client-info","id":"c1","device_kind":"mac","device_id":"someone-else","remote":false}"#;
        let Verdict::Rewrite(sent) = policy().evaluate(line) else { panic!("not rewritten") };
        let sent: Value = serde_json::from_slice(&sent).unwrap();
        assert_eq!(sent["remote"], true);
        assert_eq!(sent["device_id"], "phone-1");
        assert_eq!(sent["device_kind"], "mac");
        assert_eq!(sent["id"], "c1");
    }

    /// A relay sub-view's identity from a phone never names a user or a
    /// device (review 2 finding 1): the daemon gives it its own key.
    #[test]
    fn phone_sub_view_identity_names_no_user_or_device() {
        let line = br#"{"cmd":"resize-attached-view","id":"r1","surface":7,"view":"v","cols":40,"rows":20,"identity":{"user_id":"u","device_id":"ipad-1","device_kind":"ipad","device_name":"iPad"}}"#;
        let Verdict::Rewrite(sent) = policy().evaluate(line) else { panic!("not rewritten") };
        let sent: Value = serde_json::from_slice(&sent).unwrap();
        assert_eq!(sent["identity"], serde_json::json!({"device_kind":"ipad","device_name":"iPad"}));
        assert_eq!(sent["cols"], 40);
        let bare = br#"{"cmd":"resize-attached-view","id":"r2","surface":7,"view":"v","cols":40,"rows":20}"#;
        assert_eq!(policy().evaluate(bare), Verdict::Forward);
    }

    #[test]
    fn mirrors_the_swift_allowlist() {
        let swift = include_str!(
            "../../../../../Packages/macOS/CmuxNext/Sources/CmuxNextMobile/DaemonLane/DaemonLanePolicy.swift"
        );
        let start = swift.find("allowedCommands: Set<String> = [").expect("allowlist in Swift");
        let end = start + swift[start..].find("]\n").expect("end of allowlist");
        let swift_commands: HashSet<&str> = swift[start..end].split('"').skip(1).step_by(2).collect();
        // `notification-reply` is answered by hostd itself, never by the daemon, so
        // the Mac's own phone lane (an allowlist of daemon commands) leaves it out.
        // `bind-conversation-tab-session` (#47551) is listed on both sides: hostd passes
        // it only with `unbound_bind_refusal`'s checks, and the Swift lane (no splice since
        // #44873) lists it beside `new-conversation-tab` only to refuse it (#53827).
        let rust_commands: HashSet<&str> =
            ALLOWED_COMMANDS.iter().copied().filter(|command| *command != "notification-reply").collect();
        assert_eq!(swift_commands, rust_commands);
        let start = swift
            .find("allowedResourceOperations: [String: Set<String>] = [")
            .expect("resource ops in Swift");
        let end = start + swift[start..].find("]\n").expect("end of resource ops");
        let swift_ops: Vec<&str> = swift[start..end].split('"').skip(1).step_by(2).collect();
        let rust_ops: Vec<&str> = ALLOWED_RESOURCE_OPERATIONS
            .iter()
            .flat_map(|(name, params)| std::iter::once(*name).chain(params.iter().copied()))
            .collect();
        assert_eq!(swift_ops, rust_ops);
        let start = swift.find("personalWorkspaceFields: [String] = [").expect("personal fields in Swift");
        let end = start + swift[start..].find("]\n").expect("end of personal fields");
        let swift_fields: Vec<&str> = swift[start..end].split('"').skip(1).step_by(2).collect();
        assert_eq!(swift_fields, PERSONAL_WORKSPACE_FIELDS);
        let start = swift.find("resourceFields: Set<String> = [").expect("resource fields in Swift");
        let end = start + swift[start..].find("]\n").expect("end of resource fields");
        let swift_envelope: HashSet<&str> = swift[start..end].split('"').skip(1).step_by(2).collect();
        assert_eq!(swift_envelope, RESOURCE_FIELDS.iter().copied().collect::<HashSet<_>>());
    }
}
