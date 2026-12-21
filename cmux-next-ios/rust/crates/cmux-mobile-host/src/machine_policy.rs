//! The `daemon` service's line filter for a machine peer (another of the person's Macs or Linux
//! machines paired with the Control grant, `peer.rs`): the rules a paired phone had before T45,
//! unchanged. A phone has this Mac's own rights on its daemon now (`policy.rs`); a machine keeps
//! this allowlist: T45 covers the phone only, and widening what a Control-granted peer can do is
//! a trust change of its own. A command the daemon adds later is refused here until it is
//! reviewed and added.

use std::collections::{BTreeSet, HashSet};

use crate::policy::{MAXIMUM_LINE_BYTES, Verdict, error_line};
use std::sync::LazyLock;

use serde_json::{Map, Value, json};

/// Commands a machine may send.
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
        "scroll-surface",
        "send",
        "send-key",
        "copy",
        "clear-history",
        "set-terminal-idle-policy",
        "get-cell-pixels",
        "set-cell-pixels",
        // Geometry: per-client leases, released when the machine goes away.
        "set-client-sizing",
        "resize-surface",
        "release-surface-size",
        "resize-attached-view",
        "release-attached-view-size",
        "detach-attached-view",
        // Shared sizing: the size state, the machine's own activity, and this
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
        // The first prompt to an agent tab of this Mac's app starts its chat, as the Mac's
        // own first send would (cmux-tui `agent-session-start` with `app_host`): only a tab
        // of this Mac's app, which the policy names (`app_tab_start_verdict`).
        "agent-session-start",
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

/// Fields a machine may set on `set-personal-workspace`: which of the person's
/// workspaces and its place in their sidebar. Never its `group`, browser
/// profile, `theme` or `remote_localhost` (which opens the Mac's loopback to a
/// remote workspace's browser).
const PERSONAL_WORKSPACE_FIELDS: &[&str] = &["session_id", "workspace_key", "index"];

/// `cmux.protocol/2` operations a machine may send on the daemon lane, each with
/// the params it may carry. Deny by default: every other operation (the
/// daemon's whole resource API) is refused before it reaches the socket.
/// - `notification.clear`: Clear All Notifications, the Mac's own action, on
///   this session's ledger only (no `terminal_id`, no revision guard).
/// - `sidebar_layout.get`: the person's sidebar layout, to show their pins (a Mac
///   before the sidebar document).
/// - `sidebar.get`: the sidebar document (`sidebar-doc-v1`), whose Pinned section
///   the Mac draws; its old `sidebar_layout` store is frozen once it has one.
/// - `workspace.agent_start.get`: where a new agent chat of a workspace (`ws_…`)
///   starts, the daemon's one answer the Mac's own New Agent Chat reads (its chosen
///   folder, a terminal's folder, else the workspace's private agent-home folder).
///   A read: no idempotency key. Never a `cwd` seed: the daemon checks a seed on
///   disk, and a machine's would tell it which folders exist on the Mac
///   ([`agent_start_refusal`]).
/// - `sidebar.pin` / `sidebar.unpin`: Pin / Unpin Workspace on a Mac with the
///   document, exactly one workspace item (`itm_w_<session>_ws_…`); they only move
///   it between Pinned and its own machine section, never a section or another kind.
/// - `sidebar.apply`: Archive / Unarchive Workspace on a Mac with the document, as
///   the Mac's own row menu sends it (`SidebarDocStore.setArchived`): exactly one
///   op, `archive` or `unarchive`, of exactly one workspace item; never any other
///   reducer op (cmux-next-ios/SECURITY.md "Workspace archive").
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
const ALLOWED_RESOURCE_OPERATIONS: &[(&str, &[&str])] = &[
    ("notification.clear", &["machine", "session"]),
    ("sidebar_layout.get", &["machine", "session"]),
    ("sidebar.get", &["machine", "session"]),
    ("workspace.agent_start.get", &["machine", "session", "workspace"]),
    ("sidebar.pin", &["machine", "session", "items"]),
    ("sidebar.unpin", &["machine", "session", "items"]),
    ("sidebar.apply", &["machine", "session", "ops"]),
    ("sidebar_layout.update", &["machine", "session", "op"]),
    ("workspace_group.create", &["machine", "session", "name", "color", "room"]),
    ("workspace_group.update", &["machine", "session", "workspace_group", "name", "color", "collapsed"]),
    ("workspace_group.delete", &["machine", "session", "workspace_group"]),
    ("workspace.place", &["machine", "session", "workspace", "group"]),
];

/// The group colors the Mac's menus offer (cmux-next `GroupColor`).
const GROUP_COLORS: &[&str] = &["grey", "blue", "red", "yellow", "green", "pink", "purple", "cyan", "orange"];
/// Envelope members a machine may send (never `origin` or `credential`).
const RESOURCE_FIELDS: &[&str] = &["protocol", "type", "id", "operation", "params", "idempotency_key"];

/// Fields a machine may set on commands that start a terminal program. The
/// machine never chooses the program (`argv`, `command`), its directory
/// (`cwd`), its environment (`env`) or a terminal host id.
fn creation_fields(command: &str) -> Option<HashSet<&'static str>> {
    let mutation =
        ["origin", "mutation_id", "expected_generation", "expected_revision", "expected_terminal_revision"];
    let size = ["cols", "rows"];
    let extra: &[&'static str] = match command {
        // The tab's recorded launch on this Mac; the machine names only the tab.
        "restart-tab" => return Some(["surface"].into_iter().collect()),
        // A saved group of this daemon, reopened into one of its panes: the
        // daemon starts each terminal member as the login shell in the
        // folder the record holds; the machine names no program, folder or env.
        "reopen-saved-tab-group" => return Some(["saved", "pane", "transaction"].into_iter().collect()),
        "delete-saved-tab-group" => return Some(["saved"].into_iter().collect()),
        "notification-reply" => return Some(["notification", "text", "reply_id"].into_iter().collect()),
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

/// Top-level fields a machine may set on `new-conversation-tab`: a placement,
/// a size and an idempotency key. Never `conversation`/`owner` (another
/// conversation owner) or `page`/`route` (the app's own pages).
const AGENT_TAB_FIELDS: &[&str] =
    &["pane", "workspace", "agent_session", "origin", "mutation_id", "cols", "rows", "transaction"];

/// Fields of `new-conversation-tab`'s `agent_session` a machine may send. The
/// `host` is never the machine's: the policy sets it to this Mac's own agent
/// tab host (the Mac app's `install:<id>`), so the tab runs on this Mac's
/// acpmux and the Mac app shows it as its own chat.
const AGENT_SESSION_FIELDS: &[&str] = &["host", "session", "harness", "host_name"];

/// Fields a machine may send on `agent-session-start`: the tab, its agent, model and folder, and
/// the person's answer to starting in the home folder. Never `app_host` (the policy sets it),
/// `vm_kind`, a credential, a Cloud route, hosted MCP servers or a person key. The daemon checks
/// each value (`agent_session_start.rs` `StartParams`).
const APP_TAB_START_FIELDS: &[&str] =
    &["surface", "harness", "model", "cwd", "home_confirmed", "origin", "mutation_id"];

/// The policy of one machine peer's daemon lane.
#[derive(Debug, Clone)]
pub struct MachinePolicy {
    projection_subject: String,
    /// The link's device id. Every `set-client-info` carries it as
    /// `device_id`, with `remote: true`: a machine is never one of this Mac's
    /// own views and never another device in the sizing order.
    device_id: String,
    /// The `agent_session.host` this Mac's app records on its own agent tabs
    /// (`CMUX_MOBILE_AGENT_TAB_HOST`). Unset: a machine cannot create agent tabs.
    agent_tab_host: Option<String>,
}

impl MachinePolicy {
    pub fn new(device_id: &str) -> Self {
        Self {
            projection_subject: format!("ios-device:{device_id}"),
            device_id: device_id.to_string(),
            agent_tab_host: None,
        }
    }

    /// The machine's device id this policy was made for.
    pub fn device_id(&self) -> &str {
        self.projection_subject.strip_prefix("ios-device:").unwrap_or(&self.projection_subject)
    }

    /// Lets the machine create agent tabs recorded for `host`.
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
                &format!("{command} is not available to a machine"),
            ));
        }
        if let Some(allowed) = creation_fields(command) {
            let extra: BTreeSet<&str> = object
                .keys()
                .map(String::as_str)
                .filter(|key| !allowed.contains(key) && *key != "id" && *key != "cmd")
                .collect();
            if !extra.is_empty() {
                let names = extra.into_iter().collect::<Vec<_>>().join(", ");
                return Verdict::Refuse(error_line(
                    id,
                    "forbidden",
                    &format!("{command} does not take {names} from a machine"),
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
                "a machine may open only http and https pages",
            ));
        }
        if command == "get-frontend-projection" || command == "put-frontend-projection" {
            return self.projection_verdict(&object, id, command == "put-frontend-projection");
        }
        if command == "new-conversation-tab" {
            let id = id.cloned();
            return self.agent_tab_verdict(object, id);
        }
        if command == "agent-session-start" {
            let id = id.cloned();
            return self.app_tab_start_verdict(object, id);
        }
        if command == "set-client-info" {
            return self.client_info_verdict(object);
        }
        if command == "resize-attached-view" && object.contains_key("identity") {
            return sub_view_verdict(object);
        }
        Verdict::Forward
    }

    /// `set-client-info` from a machine, marked as this link's remote device:
    /// `remote: true` and the link's own `device_id`, whatever the machine sent. A machine is no
    /// phone: it never declares a phone's lane (T45), which would have the daemon name its device
    /// to acpmux as a phone's.
    fn client_info_verdict(&self, mut object: Map<String, Value>) -> Verdict {
        object.insert("remote".into(), Value::Bool(true));
        object.insert("device_id".into(), Value::String(self.device_id.clone()));
        if let Some(Value::Array(capabilities)) = object.get_mut("capabilities") {
            capabilities.retain(|c| c.as_str() != Some(crate::lane_mark::PHONE_LANE_CAPABILITY));
        }
        match serde_json::to_vec(&Value::Object(object)) {
            Ok(line) => Verdict::Rewrite(line),
            Err(_) => Verdict::Refuse(error_line(None, "bad_request", "request is not a JSON object")),
        }
    }

    /// `agent-session-start` from a machine: the first prompt to an unbound agent tab of this Mac's
    /// app starts its chat on this Mac, as the Mac's own first send would. The machine names the
    /// tab, optionally its agent, model and folder (and that the person chose the home folder);
    /// the app whose tab it must be is this Mac's own (`app_host`, set here, never the machine's),
    /// so a `registry:` tab, another app's tab or a Cloud start's params never pass.
    fn app_tab_start_verdict(&self, mut object: Map<String, Value>, id: Option<Value>) -> Verdict {
        let refuse = |code: &str, message: &str| Verdict::Refuse(error_line(id.as_ref(), code, message));
        let Some(host) = &self.agent_tab_host else {
            return refuse("unavailable", "this Mac's cmux does not let a machine start agent chats");
        };
        let extra: BTreeSet<&str> = object
            .keys()
            .map(String::as_str)
            .filter(|key| !APP_TAB_START_FIELDS.contains(key) && *key != "id" && *key != "cmd")
            .collect();
        if !extra.is_empty() {
            let names = extra.into_iter().collect::<Vec<_>>().join(", ");
            return refuse("forbidden", &format!("agent-session-start does not take {names} from a machine"));
        }
        if !object.get("surface").is_some_and(Value::is_u64) {
            return refuse("bad_request", "agent-session-start names the tab's surface");
        }
        if object.get("home_confirmed").is_some_and(|value| !value.is_boolean()) {
            return refuse("bad_request", "home_confirmed is true or false");
        }
        object.insert("app_host".into(), Value::String(host.clone()));
        match serde_json::to_vec(&Value::Object(object)) {
            Ok(line) => Verdict::Rewrite(line),
            Err(_) => refuse("bad_request", "request is not a JSON object"),
        }
    }

    /// `new-conversation-tab` from a machine: an acpmux session tab of this
    /// Mac only. The machine names the agent kind (`harness`), optionally a
    /// session it made through its `acpmux` lane, and where the tab goes;
    /// the host is this Mac's own (set here), so no other machine's chat,
    /// conversation owner or page is ever opened by a machine.
    fn agent_tab_verdict(&self, mut object: Map<String, Value>, id: Option<Value>) -> Verdict {
        let refuse = |code: &str, message: &str| Verdict::Refuse(error_line(id.as_ref(), code, message));
        let Some(host) = &self.agent_tab_host else {
            return refuse("unavailable", "this Mac's cmux does not let a machine start agent chats");
        };
        let extra: BTreeSet<&str> = object
            .keys()
            .map(String::as_str)
            .filter(|key| !AGENT_TAB_FIELDS.contains(key) && *key != "id" && *key != "cmd")
            .collect();
        if !extra.is_empty() {
            let names = extra.into_iter().collect::<Vec<_>>().join(", ");
            return refuse(
                "forbidden",
                &format!("new-conversation-tab does not take {names} from a machine"),
            );
        }
        let Some(Value::Object(session)) = object.get_mut("agent_session") else {
            return refuse("forbidden", "a machine may only open an agent_session tab");
        };
        if let Some(key) = session.keys().find(|key| !AGENT_SESSION_FIELDS.contains(&key.as_str())) {
            return refuse("forbidden", &format!("agent_session does not take {key} from a machine"));
        }
        if session.get("host").is_some_and(|given| given.as_str() != Some(host.as_str())) {
            return refuse("forbidden", "a machine may only open a chat of this Mac");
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
            &format!("machines may only use the personal projection {}", self.projection_subject),
        ))
    }
}

/// `set-personal-workspace` from a machine: a short session id, a workspace key
/// and a place, nothing else.
/// Why a saved tab group line is refused, or `None`: `saved` is a short
/// identifier (the daemon mints `saved_<hex>`), a reopen names its `pane` (a
/// pane number or a short public id), and `transaction` is 1-128 printable
/// ASCII characters, as the daemon checks.
/// A relay sub-view's `identity` from a machine, without `user_id` and
/// `device_id`: a machine relays no other device, so its sub-views can never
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
    if let Some(key) = object
        .keys()
        .find(|key| !PERSONAL_WORKSPACE_FIELDS.contains(&key.as_str()) && *key != "id" && *key != "cmd")
    {
        return Err(format!("set-personal-workspace does not take {key} from a machine"));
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

/// A `cmux.protocol/2` request from a machine: one of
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
        return Err(format!("a machine may not send {key}"));
    }
    if object.get("protocol").and_then(Value::as_str) != Some("cmux.protocol/2")
        || object.get("type").and_then(Value::as_str) != Some("request")
        || !object.get("id").is_some_and(Value::is_string)
    {
        return Err("only cmux.protocol/2 requests".into());
    }
    let operation = object.get("operation").and_then(Value::as_str).unwrap_or_default();
    if operation == "workspace.agent_start.get" {
        return agent_start_refusal(object).map_or(Ok(()), Err);
    }
    let Some((_, allowed)) = ALLOWED_RESOURCE_OPERATIONS.iter().find(|(name, _)| *name == operation) else {
        return Err(format!("{operation} is not available to a machine"));
    };
    let Some(Value::Object(params)) = object.get("params") else {
        return Err("params is not an object".into());
    };
    if let Some(key) = params.keys().find(|key| !allowed.contains(&key.as_str())) {
        return Err(format!("{operation} does not take {key} from a machine"));
    }
    for key in ["machine", "session"] {
        if params.get(key).is_some_and(|value| value.as_str() != Some("current")) {
            return Err(format!("{key} must be current"));
        }
    }
    if operation != "sidebar_layout.get" && operation != "sidebar.get" {
        let key = object.get("idempotency_key").and_then(Value::as_str).unwrap_or_default();
        if !(1..=128).contains(&key.len()) || key.chars().any(char::is_control) {
            return Err(format!("{operation} needs an idempotency_key"));
        }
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
            return Err(format!("{operation} takes exactly one workspace item from a machine"));
        }
    }
    if operation == "sidebar.apply" && archive_item(params).is_none() {
        return Err("a machine may only archive or unarchive one workspace in the sidebar".into());
    }
    if operation == "sidebar_layout.update" {
        let unpin = params.get("op").and_then(Value::as_object).is_some_and(|op| {
            op.len() == 2
                && op.get("kind").and_then(Value::as_str) == Some("item.remove")
                && op.get("id").and_then(Value::as_str).is_some_and(minted_item)
        });
        if !unpin {
            return Err("a machine may only unpin a workspace from the sidebar".into());
        }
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

/// Why a machine's `workspace.agent_start.get` is refused, or None: the current machine and
/// session, one live workspace id (`ws_…`) and nothing else, no idempotency key (a read).
fn agent_start_refusal(object: &Map<String, Value>) -> Option<String> {
    const OPERATION: &str = "workspace.agent_start.get";
    let Some(Value::Object(params)) = object.get("params") else {
        return Some("params is not an object".into());
    };
    if let Some(key) = params.keys().find(|key| !matches!(key.as_str(), "machine" | "session" | "workspace"))
    {
        return Some(format!("{OPERATION} does not take {key} from a machine"));
    }
    for key in ["machine", "session"] {
        if params.get(key).is_some_and(|value| value.as_str() != Some("current")) {
            return Some(format!("{key} must be current"));
        }
    }
    if object.contains_key("idempotency_key") {
        return Some(format!("{OPERATION} takes no idempotency_key"));
    }
    let workspace = params.get("workspace").and_then(Value::as_str).unwrap_or_default();
    if !workspace.starts_with("ws_") || !short_id(params.get("workspace"), 128) {
        return Some(format!("{OPERATION} needs a workspace of this Mac"));
    }
    None
}

/// The values of a workspace group operation from a machine: a group name of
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
                _ => return Err("workspace.place takes a group, or null to remove it from one".into()),
            }
        }
    }
    Ok(())
}

/// An item id the Mac app minted (`LayoutItemID.mint()`: `itm_` and 16
/// characters of `a-z2-7`), not a built-in item (`itm_home`, `itm_account`).
/// A sidebar document workspace item id: `itm_w_<session uuid>_ws_<hex>` (the Mac's
/// `SidebarDocument` mints them from the workspace ref).
/// The one workspace item of an Archive / Unarchive `sidebar.apply` (`{"ops": [{"op": "archive"
/// | "unarchive", "items": [item]}]}`), or None for any other `ops`.
fn archive_item(params: &Map<String, Value>) -> Option<&str> {
    let [op] = params.get("ops")?.as_array()?.as_slice() else { return None };
    let op = op.as_object()?;
    if op.len() != 2 || !matches!(op.get("op")?.as_str()?, "archive" | "unarchive") {
        return None;
    }
    let [item] = op.get("items")?.as_array()?.as_slice() else { return None };
    item.as_str().filter(|id| document_workspace_item(id))
}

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
/// the machine's objects are checked against the Mac's own state, read on a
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
    /// `sidebar.pin` / `sidebar.unpin`, and Archive / Unarchive (`sidebar.apply`): the
    /// document item of a live workspace of this session (`list-workspaces` `registry_id` and a `resource_id`).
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
        "sidebar.pin" | "sidebar.unpin" | "sidebar.apply" => {
            let item = match params?.get("ops") {
                Some(_) => archive_item(params?.as_object()?)?,
                None => params?.get("items")?.as_array()?.first()?.as_str()?,
            };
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
            resource_refusal(id.as_ref(), "a machine may only unpin a pinned workspace")
        }
        Ownership::OwnGroup { .. } => {
            resource_refusal(id.as_ref(), "a machine may only change a group of this Mac's workspaces")
        }
        Ownership::DocumentWorkspaceItem { .. } => {
            resource_refusal(id.as_ref(), "a machine may only pin or unpin a workspace of this Mac")
        }
        Ownership::PlaceWorkspace { .. } => resource_refusal(
            id.as_ref(),
            "a machine may only move a workspace of this Mac into a group of this Mac's workspaces",
        ),
    }
}

/// A v2 failure response, so the machine's resource client reads it as one.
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

/// A web page a machine may open in the Mac's browser: `http(s)://…` or `about:blank`,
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

#[cfg(test)]
#[path = "machine_policy_tests.rs"]
mod tests;
