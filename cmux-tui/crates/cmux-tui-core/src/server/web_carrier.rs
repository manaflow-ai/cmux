//! A signed-in browser's channel on this machine's hub carrier: a unix connection that declared
//! `web-browser-lane-v1` (acpmux `hub_carrier_web.rs`, before a byte of the browser's) reaches
//! only the commands the hosted page sends, each with the params it sends, and nothing else this
//! daemon serves. The declaration is sticky (`set-client-info` only adds capabilities), so once
//! made the connection stays held to this list.
//!
//! Default deny, by exact name: a command and its params ([`COMMANDS`]), the fields of a param that
//! is an object ([`FIELDS`]), and the few `cmux.protocol/2` operations of [`OPERATIONS`]. A line that
//! names one member twice is refused, so no reader of it sees another command than this one did.
//!
//! What it holds is what a person does in cmux: workspaces, screens, panes, tabs, terminals, agent
//! chats, the changes and file names of a workspace's folder, notifications, and opening a web page.
//! It is a list, not a sandbox: `send` types in the person's terminals, so a browser may do what
//! their shell may. Never in it, whatever the page asks: a browser's own consent or another's,
//! pairing, sign-ins and accounts, credentials and keys, this machine's settings and updates, a
//! folder's trust, shares, and anything that opens a socket, a port or a tunnel. A new terminal takes
//! no program, folder or environment: it is the person's own shell, as their own new tab is.
//!
//! A permission answer names one request's own id, which acpmux must have announced on this
//! connection's attachment and which is spent once (`agent_session_call.rs`), so a stale page
//! cannot answer another. It says no and never yes: `agent_session_call.rs` refuses every option that
//! does not reject, and acpmux asks an allow for the person's proof, which this list lets no browser
//! send (`person_decision`). For the same reason a chat's mode is only one that asks ([`MODES`]):
//! one that does not would be a yes to everything.

use super::agent_session_attach::agent_session_start::app_tab::app_host_valid;
use super::client_registry::WEB_BROWSER_LANE_CAPABILITY;
use super::*;
use crate::panic_free::RecoverPoison;

/// Every command a browser may send, with every param it may name (beside `id` and `cmd`).
const COMMANDS: &[(&str, &[&str])] = &[
    // The connection.
    ("identify", &[]),
    ("ping", &[]),
    ("set-client-info", &["name", "kind", "device_kind", "device_name", "capabilities"]),
    ("subscribe", &[]),
    // Workspaces.
    ("list-workspaces", &[]),
    ("new-workspace", &["name", "cols", "rows"]),
    ("create-workspace", &["name"]),
    ("rename-workspace", &["workspace", "name"]),
    ("move-workspace", &["workspace", "index"]),
    ("close-workspace", &["workspace", "end_terminals", "if_empty"]),
    ("select-workspace", &["index", "delta"]),
    ("set-workspace-label", &["workspace", "label"]),
    ("set-workspace-metadata", &["workspace", "color", "icon", "title", "pinned", "marked_unread"]),
    ("list-workspace-groups", &[]),
    ("create-workspace-group", &["name", "color", "collapsed", "index"]),
    ("update-workspace-group", &["group", "name", "color", "collapsed"]),
    ("move-workspace-group", &["group", "index"]),
    ("delete-workspace-group", &["group"]),
    ("move-workspace-to-group", &["workspace", "group", "index"]),
    // Screens.
    (
        "new-screen",
        &["workspace", "screen_name", "color", "icon", "pinned", "index", "cols", "rows"],
    ),
    ("rename-screen", &["screen", "name"]),
    ("move-screen", &["screen", "index", "workspace", "new_workspace"]),
    ("close-screen", &["screen", "end_terminals"]),
    ("select-screen", &["index", "delta"]),
    ("set-screen-pinned", &["screen", "pinned"]),
    ("create-screen-group", &["screens", "name", "color"]),
    ("update-screen-group", &["group", "name", "color", "icon", "collapsed"]),
    ("add-screens-to-screen-group", &["group", "screens", "index"]),
    ("remove-screens-from-screen-group", &["screens"]),
    ("move-screen-group", &["group", "index", "workspace", "new_workspace"]),
    ("ungroup-screen-group", &["group"]),
    ("close-screen-group", &["group", "end_terminals"]),
    // Panes and splits.
    ("split", &["pane", "dir", "before", "around", "sizing", "cols", "rows"]),
    ("new-pane", &["pane", "cols", "rows"]),
    ("new-pane-right", &["pane", "side", "width", "cols", "rows"]),
    ("new-row", &["pane", "height_permille", "cols", "rows"]),
    ("close-pane", &["pane", "end_terminals", "close_sizing"]),
    ("rename-pane", &["pane", "name"]),
    ("focus-pane", &["pane"]),
    ("focus-direction", &["pane", "dir"]),
    ("pane-neighbor", &["pane", "dir"]),
    ("swap-pane", &["pane", "dir", "target"]),
    ("zoom-pane", &["pane", "mode"]),
    ("float-pane", &["pane", "x", "y", "w", "h", "mode"]),
    ("move-column", &["pane", "direction"]),
    ("set-column-dock", &["pane", "dock", "edge", "mode", "pinned"]),
    ("set-ratio", &["pane", "dir", "ratio"]),
    ("set-split-ratio", &["split", "ratio", "transaction", "expected_layout_revision"]),
    ("set-layout-sizes", &["values", "transaction", "expected_layout_revision"]),
    ("set-row-heights", &["column", "heights", "fit", "transaction", "expected_layout_revision"]),
    ("set-viewport-pane-width", &["pane", "width", "transaction", "expected_layout_revision"]),
    ("set-divider-visible", &["split", "visible", "transaction"]),
    ("export-layout", &["screen"]),
    ("undo-layout", &["pane", "revision", "confirm_close"]),
    // Tabs.
    ("new-tab", &["pane", "place", "cols", "rows"]),
    ("rename-surface", &["surface", "name"]),
    ("select-tab", &["pane", "index", "delta"]),
    ("set-tab-pinned", &["surface", "pinned"]),
    ("move-tab", &["surface", "pane", "index"]),
    ("move-tab-to-split", &["surface", "pane", "edge", "ratio", "sizing", "keep_focus"]),
    ("move-tab-to-column", &["surface", "pane", "screen", "after_column", "width", "keep_focus"]),
    ("move-tab-to-workspace", &["surface", "workspace"]),
    ("move-tab-to-new-workspace", &["surface", "name", "group", "index"]),
    ("close-surface", &["surface", "close_sizing"]),
    ("close-tabs", &["surfaces", "end_terminals", "close_sizing"]),
    ("list-tab-groups", &[]),
    ("create-tab-group", &["surfaces", "name", "color"]),
    ("update-tab-group", &["group", "name", "color", "icon", "collapsed"]),
    ("add-tabs-to-tab-group", &["group", "surfaces", "index"]),
    ("remove-tabs-from-tab-group", &["surfaces"]),
    ("move-tab-group", &["group", "pane", "index"]),
    ("move-tab-group-to-split", &["group", "pane", "edge", "ratio", "sizing"]),
    ("move-tab-group-to-column", &["group", "pane", "screen", "after_column", "width"]),
    ("move-tab-group-to-new-workspace", &["group", "index", "workspace_group"]),
    ("ungroup-tab-group", &["group"]),
    ("close-tab-group", &["group", "end_terminals", "close_sizing"]),
    // Terminals.
    ("list-terminals", &[]),
    ("attach-surface", &["surface", "cols", "rows"]),
    ("resize-attached-view", &["surface", "lease", "cols", "rows"]),
    ("release-attached-view-size", &["surface", "lease"]),
    ("detach-attached-view", &["surface", "lease"]),
    ("set-attach-visibility", &["surface", "visible"]),
    ("resize-surface", &["surface", "cols", "rows"]),
    ("release-surface-size", &["surface"]),
    ("send", &["surface", "bytes", "text", "paste", "submit"]),
    ("send-key", &["surface", "keys"]),
    (
        "paste-image",
        &[
            "surface",
            "lease",
            "terminal_id",
            "upload_id",
            "op",
            "mime",
            "filename",
            "size",
            "offset",
            "data",
        ],
    ),
    ("read-screen", &["surface"]),
    ("read-scrollback", &["surface", "start", "count"]),
    ("scroll-surface", &["surface", "delta"]),
    (
        "terminal-find",
        &[
            "surface",
            "query",
            "regex",
            "case_sensitive",
            "whole_word",
            "before",
            "epoch",
            "max_matches",
            "page_rows",
        ],
    ),
    ("terminal-history", &["surface", "marker_epoch", "before", "max_bytes"]),
    ("terminal-read-range", &["surface", "marker_epoch", "from", "to", "format", "max_bytes"]),
    ("terminal-last-command", &["surface"]),
    ("copy", &["surface", "mode"]),
    ("clear-history", &["surface"]),
    ("restart-tab", &["surface"]),
    ("close-terminal", &["terminal_id"]),
    // The list of chats, and a chat with no open tab: its text.
    ("mobile-chat-sessions", &["limit"]),
    ("mobile-chat-history", &["session_id", "limit", "kinds", "before_seq", "after_seq"]),
    ("mobile-chat-send", &["session_id", "text", "prompt_id"]),
    // The chat of an open agent tab.
    ("agent-session-attach", PAGE),
    ("agent-session-events", PAGE),
    ("agent-session-detach", &["surface"]),
    ("agent-session-prompt", &["surface", "prompt_id", "text", "content", "steer"]),
    ("agent-session-cancel", &["surface"]),
    ("agent-session-permission", &["surface", "permission_id", "option_id"]),
    ("agent-session-queue-decline", &["surface", "prompt_id", "turn_id", "revision"]),
    ("agent-session-set-model", &["surface", "model_id"]),
    ("agent-session-set-mode", &["surface", "mode_id"]),
    ("agent-session-set-config", &["surface", "config_id", "value"]),
    ("agent-session-view", &["surface", "visible", "attending", "seen_seq"]),
    ("agent-session-typing", &["surface", "on"]),
    ("agent-session-children", &["surface"]),
    ("agent-session-btw", &["surface", "question"]),
    ("agent-session-fork", &["surface", "through_seq", "live", "name"]),
    ("agent-session-side", &["surface", "through_seq", "live", "prompt", "prompt_id"]),
    // A picture or video of the chat. acpmux reads those types only, from the chat's folder, its
    // uploads, /tmp and the home folder, and no dot name, key file or ~/Library (`media_read.rs`).
    ("agent-session-media", &["surface", "path", "offset", "length", "handle"]),
    // A new chat.
    ("agent-session-catalog", &[]),
    ("new-conversation-tab", &["workspace", "pane", "place", "agent_session"]),
    ("agent-session-start", &["surface", "app_host", "harness", "model"]),
    // Notifications.
    ("list-notifications", &["limit", "stats"]),
    ("ack-tab-notifications", &["surface"]),
];
const PAGE: &[&str] = &["surface", "after_seq", "before_seq", "limit", "kinds", "max_bytes"];

/// The fields of each param of [`COMMANDS`] that is an object or a list of them. Every other param
/// is a plain value or a list of plain values. `content` and `agent_session` have rules of their own.
const FIELDS: &[(&str, &[&str])] = &[
    ("close_sizing", &["even", "fit_columns"]),
    ("place", &["after", "before", "start", "joins"]),
    ("values", &["pane", "width", "split", "ratio"]),
    ("heights", &["row", "height"]),
    ("from", &["row_marker", "col"]),
    ("to", &["row_marker", "col"]),
];

/// Every `cmux.protocol/2` operation a browser may ask for, with its fields. The git ones read what
/// a workspace's own terminal stands in and name no `path`: a folder of the page's choice is refused.
const OPERATIONS: &[(&str, &[&str])] = &[
    ("git.status", &["github"]),
    ("git.branches", &["limit"]),
    ("git.fingerprint", &["scope"]),
    (
        "git.diff",
        &[
            "scope",
            "base",
            "head",
            "paths",
            "include_patch",
            "max_patch_bytes",
            "context_lines",
            "max_files",
            "after_path",
            "patch_offset",
            "patch_revision",
        ],
    ),
    ("git.files.list", &["limit"]),
    ("git.files.search", &["query", "limit"]),
    ("notification.list", &["limit"]),
    ("notification.ack", &["client_id", "notifications"]),
    ("notification.clear", &["terminal_id", "workspace_id", "notification_id"]),
    ("closed.list", &["limit"]),
    ("closed.reopen", &["closed", "members", "tab", "workspace", "fallback_pane"]),
    // A web page in a tab of this machine's cmux. The page never sees the picture of it.
    ("tab.create_browser", &["url", "name", "after"]),
    ("browser.navigate", &["url"]),
    ("browser.back", &[]),
    ("browser.forward", &[]),
    ("browser.reload", &[]),
];
/// The params that say which object an operation is about.
const SELECTORS: &[&str] = &["workspace", "screen", "pane", "tab", "terminal", "browser"];

/// What the page may declare: how it reads its own answers, never who it is.
const CAPABILITIES: &[&str] = &[
    VIEW_ATTACHMENT_LEASE_CAPABILITY,
    VIEW_ATTACHMENT_DETACH_CAPABILITY,
    crate::state::conversation_tabs_store::CONVERSATION_TABS_CAPABILITY,
    crate::state::conversation_tabs_store::AGENT_SESSION_TABS_CAPABILITY,
];

/// The options of a chat that choose how hard and how fast its model works, or that it plans first
/// (acpmux `web_modes::cli_config_id`): never what runs without asking.
const CONFIG_IDS: &[&str] = &[
    "model",
    "effort",
    "reasoning_effort",
    "thought_level",
    "thinking_level",
    "thinking",
    "reasoning",
    "ultracode",
    "fast-mode",
    "fast_mode",
    "service_tier",
    "collaboration_mode",
];

/// The modes a browser may put a chat in: each asks before it acts (acpmux `web_modes::ASKING_MODES`
/// and `BRIDGE_ASKING_MODES`). acpmux still holds each to its agent's own row, where the same word
/// may mean less (`hub/person.rs`).
const MODES: &[&str] = &["default", "plan", "ask"];

/// A trait, not `impl Mux`, so it can leave `Mux`'s crate (RFD 0174 step 5c).
pub(crate) trait MuxWebCarrierExt {
    /// A unix connection that declared the browser's capability. Every line of every connection
    /// asks, so with the input lane on this reads the registry's published facts, never its lock
    /// (R-DAEMON-STATE S1, as `incognito_remote::is_remote_device`).
    fn web_carrier_client(&self, client: u64) -> bool;
}

impl MuxWebCarrierExt for Mux {
    fn web_carrier_client(&self, client: u64) -> bool {
        if self.input_lane.on() {
            let facts = self.control_clients().state.load().recover_poison();
            return facts.clients.get(&client).is_some_and(|connection| connection.web_carrier);
        }
        self.control_clients().is_unix(client)
            && self.control_clients().supports_capability(client, WEB_BROWSER_LANE_CAPABILITY)
    }
}

/// `None` for an admitted line (the normal path serves it); otherwise the refusal was sent.
pub(super) fn refuse_line(
    mux: &Arc<Mux>,
    client: u64,
    message: &str,
    writer: &MessageWriter,
) -> Option<bool> {
    if !mux.web_carrier_client(client) || admits(message) {
        return None;
    }
    Some(writer.send_control(&remote_relay::refusal(message, remote_relay::REMOTE_DENIED)).is_ok())
}

fn admits(message: &str) -> bool {
    let Ok(Value::Object(fields)) = serde_json::from_str::<Value>(message) else { return false };
    if serde_json::from_str::<NamedOnce>(message).is_err() {
        return false;
    }
    if fields.contains_key("protocol") {
        return operation_admitted(&fields);
    }
    let Some(command) = fields.get("cmd").and_then(Value::as_str) else { return false };
    let Some((_, params)) = COMMANDS.iter().find(|(name, _)| *name == command) else {
        return false;
    };
    only(&fields, params, &["id", "cmd"])
        && fields.iter().all(|(name, value)| fields_named(name, value))
        && command_admitted(command, &fields)
}

/// What a command's params may say, beside which there may be ([`COMMANDS`]).
fn command_admitted(command: &str, fields: &serde_json::Map<String, Value>) -> bool {
    match command {
        "set-client-info" => {
            let browser =
                |key: &str| !fields.contains_key(key) || one_of(fields.get(key), &["browser"]);
            let declares = fields.get("capabilities").is_none_or(|list| {
                list.as_array()
                    .is_some_and(|list| list.iter().all(|one| one_of(Some(one), CAPABILITIES)))
            });
            browser("kind") && browser("device_kind") && declares
        }
        "agent-session-prompt" => fields.get("content").is_none_or(|content| {
            content.as_array().is_some_and(|blocks| blocks.iter().all(text_or_image))
        }),
        "agent-session-set-mode" => one_of(fields.get("mode_id"), MODES),
        "agent-session-set-config" => {
            one_of(fields.get("config_id"), CONFIG_IDS)
                || (one_of(fields.get("config_id"), &["mode"])
                    && one_of(fields.get("value"), MODES))
        }
        // An agent tab of the Mac app's own, never one of another owner, page or machine.
        "new-conversation-tab" => fields.get("agent_session").is_some_and(|agent| {
            agent.as_object().is_some_and(|agent| only(agent, &["host", "harness", "session"], &[]))
                && agent.get("host").and_then(Value::as_str).is_some_and(app_host_valid)
        }),
        // As the Mac's own first send. Without `app_host` it is another machine's start.
        "agent-session-start" => {
            fields.get("app_host").and_then(Value::as_str).is_some_and(app_host_valid)
        }
        _ => true,
    }
}

/// A `cmux.protocol/2` request of [`OPERATIONS`], about this machine's own session.
fn operation_admitted(fields: &serde_json::Map<String, Value>) -> bool {
    let envelope = ["protocol", "type", "id", "operation", "params", "idempotency_key"];
    if !only(fields, &envelope, &[]) || !one_of(fields.get("type"), &["request"]) {
        return false;
    }
    let Some(operation) = fields.get("operation").and_then(Value::as_str) else { return false };
    let Some((_, allowed)) = OPERATIONS.iter().find(|(name, _)| *name == operation) else {
        return false;
    };
    let Some(params) = fields.get("params").and_then(Value::as_object) else { return false };
    let mut selected = SELECTORS.iter().filter_map(|name| params.get(*name)).peekable();
    only(params, allowed, &[&["machine", "session"], SELECTORS].concat())
        && params.values().all(plain)
        && one_of(params.get("machine"), &["current"])
        && one_of(params.get("session"), &["current"])
        // With none, a git read would be of the folder a `path` names.
        && (!operation.starts_with("git.") || selected.peek().is_some())
        && selected.all(Value::is_string)
        // Never `file:` or `javascript:`, nor a sign-in in the address.
        && (!allowed.contains(&"url")
            || params
                .get("url")
                .and_then(Value::as_str)
                .is_some_and(crate::resource_router::is_web_url))
}

fn one_of(value: Option<&Value>, allowed: &[&str]) -> bool {
    value.and_then(Value::as_str).is_some_and(|value| allowed.contains(&value))
}

/// Whether `object` names nothing beside `allowed` and `also`.
fn only(object: &serde_json::Map<String, Value>, allowed: &[&str], also: &[&str]) -> bool {
    object.keys().all(|key| allowed.contains(&key.as_str()) || also.contains(&key.as_str()))
}

/// Whether param `name` holds no object field that [`FIELDS`] does not name.
fn fields_named(name: &str, value: &Value) -> bool {
    if matches!(name, "content" | "agent_session") {
        return true;
    }
    let Some((_, named)) = FIELDS.iter().find(|(param, _)| *param == name) else {
        return plain(value);
    };
    let object = |value: &Value| match value {
        Value::Object(fields) => only(fields, named, &[]) && fields.values().all(plain),
        value => plain(value),
    };
    value.as_array().map_or_else(|| object(value), |list| list.iter().all(object))
}

/// A plain value, or a list of them: no object.
fn plain(value: &Value) -> bool {
    let one = |value: &Value| !value.is_object() && !value.is_array();
    value.as_array().map_or_else(|| one(value), |list| list.iter().all(one))
}

/// JSON of which no object, at any depth, names one member twice.
struct NamedOnce;

impl<'de> serde::Deserialize<'de> for NamedOnce {
    fn deserialize<D: serde::Deserializer<'de>>(reader: D) -> Result<Self, D::Error> {
        reader.deserialize_any(NamedOnceVisitor)
    }
}

struct NamedOnceVisitor;

impl<'de> serde::de::Visitor<'de> for NamedOnceVisitor {
    type Value = NamedOnce;

    fn expecting(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("JSON that names each member once")
    }
    fn visit_unit<E>(self) -> Result<NamedOnce, E> {
        Ok(NamedOnce)
    }
    fn visit_bool<E>(self, _: bool) -> Result<NamedOnce, E> {
        Ok(NamedOnce)
    }
    fn visit_i64<E>(self, _: i64) -> Result<NamedOnce, E> {
        Ok(NamedOnce)
    }
    fn visit_u64<E>(self, _: u64) -> Result<NamedOnce, E> {
        Ok(NamedOnce)
    }
    fn visit_f64<E>(self, _: f64) -> Result<NamedOnce, E> {
        Ok(NamedOnce)
    }
    fn visit_str<E>(self, _: &str) -> Result<NamedOnce, E> {
        Ok(NamedOnce)
    }
    fn visit_seq<A: serde::de::SeqAccess<'de>>(self, mut list: A) -> Result<NamedOnce, A::Error> {
        while list.next_element::<NamedOnce>()?.is_some() {}
        Ok(NamedOnce)
    }
    fn visit_map<A: serde::de::MapAccess<'de>>(self, mut object: A) -> Result<NamedOnce, A::Error> {
        let mut names = std::collections::HashSet::new();
        while let Some((name, _)) = object.next_entry::<String, NamedOnce>()? {
            if !names.insert(name) {
                return Err(serde::de::Error::custom("a member is named twice"));
            }
        }
        Ok(NamedOnce)
    }
}

/// A prompt block that carries its own words or picture, and names no file or address.
fn text_or_image(block: &Value) -> bool {
    let Some(block) = block.as_object() else { return false };
    match block.get("type").and_then(Value::as_str) {
        Some("text") => only(block, &["type", "text"], &[]),
        Some("image") => only(block, &["type", "mimeType", "data"], &[]),
        _ => false,
    }
}

#[cfg(test)]
#[path = "web_carrier_tests.rs"]
mod tests;
