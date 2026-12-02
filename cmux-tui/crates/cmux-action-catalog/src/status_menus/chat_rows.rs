//! The menu bar's chat rows (Leo, 2026-12-01: "we need to be able to actually surface the names of
//! the chats and/or workspaces"): each row leads with the chat's name and its workspace
//! (`fix-login · acme-web`), and a second line says which agent runs it, its state and where
//! (`Claude Code · Waiting on you · This Mac`). A chat with no name of its own falls back to its
//! workspace, then its folder, then "Untitled Chat": never to the agent's name alone.
//!
//! A chat as the app sends it: `{"id", "title", "harness"?, "harnessName"?, "workspace"?,
//! "project"?, "state"?, "machine"?, "cloud"?, "at"?}`. `state` is acpmux's lane state
//! (`working`, `input`, `idle`, `failed`, `lost`); `machine` names another machine (nil: this
//! Mac); `cloud` marks a chat that runs in cmux Cloud; `at` is when it last changed (seconds since
//! 1970). A row as the app reads it: `{"chat": {"id", "title", "name", "harness"?, "detail"?,
//! "at"?}}`: `title` the first line (name and workspace), `name` the chat's own name in full (the
//! tooltip), `detail` the second line.

use serde_json::{Map, Value, json};

use super::{CHAT_LIMIT, Strings, action, int_field, present, str_field};

/// The most characters of a chat's name a row shows; a longer one loses its middle.
pub const NAME_LIMIT: usize = 40;
/// The most characters of a workspace's name a row shows.
pub const WORKSPACE_LIMIT: usize = 28;

/// `text` cut to `limit` characters by taking out its middle (`fix-login-…-retry`), so both the
/// start and the end that tell two chats apart stay. Whitespace at either end is dropped first.
pub fn truncate_middle(text: &str, limit: usize) -> String {
    let text = text.trim();
    let chars: Vec<char> = text.chars().collect();
    if chars.len() <= limit || limit == 0 {
        return text.to_owned();
    }
    let keep = limit.saturating_sub(1);
    let head = keep.div_ceil(2);
    let tail = keep.saturating_sub(head);
    let mut out: String = chars.iter().take(head).collect::<String>().trim_end().to_owned();
    out.push('…');
    let end: String = chars.iter().skip(chars.len().saturating_sub(tail)).collect();
    out.push_str(end.trim_start());
    out
}

/// A name that only says which agent runs the chat ("Claude Code", "codex", "Agent"): not a name.
fn is_generic(name: &str, chat: &Value) -> bool {
    let name = name.trim();
    name.is_empty()
        || ["harness", "harnessName"]
            .iter()
            .filter_map(|key| str_field(chat, key))
            .any(|agent| agent.trim().eq_ignore_ascii_case(name))
        || ["agent", "claude", "claude code", "codex", "chat", "new chat"]
            .iter()
            .any(|generic| generic.eq_ignore_ascii_case(name))
}

fn non_empty<'a>(chat: &'a Value, key: &str) -> Option<&'a str> {
    str_field(chat, key).map(str::trim).filter(|value| !value.is_empty())
}

/// The row's first line: the chat's name and its workspace, or what stands in for the name.
pub fn label(chat: &Value, strings: &Strings) -> String {
    let workspace = non_empty(chat, "workspace");
    let title = str_field(chat, "title").unwrap_or_default();
    if is_generic(title, chat) {
        return match workspace.or_else(|| non_empty(chat, "project")) {
            Some(place) => truncate_middle(place, NAME_LIMIT),
            None => strings.format("menu.menuBar.chat.untitled", "Untitled Chat"),
        };
    }
    let name = truncate_middle(title, NAME_LIMIT);
    match workspace.filter(|workspace| !workspace.eq_ignore_ascii_case(title.trim())) {
        Some(workspace) => strings.filled(
            "menu.menuBar.chat.nameInWorkspace",
            "%1$@ · %2$@",
            &[&name, &truncate_middle(workspace, WORKSPACE_LIMIT)],
        ),
        None => name,
    }
}

/// The row's second line: the agent, the chat's state and where it runs; None when it knows none.
pub fn detail(chat: &Value, strings: &Strings) -> Option<String> {
    let mut parts: Vec<String> = Vec::new();
    if let Some(agent) = non_empty(chat, "harnessName").or_else(|| non_empty(chat, "harness")) {
        parts.push(agent.to_owned());
    }
    let state = match str_field(chat, "state") {
        Some("input") => Some(strings.format("menu.menuBar.chat.waiting", "Waiting on you")),
        Some("working") => Some(strings.format("menu.menuBar.chat.working", "Working")),
        Some("idle") => Some(strings.format("menu.menuBar.chat.done", "Done")),
        Some("failed" | "lost") => Some(strings.format("menu.menuBar.chat.errored", "Errored")),
        _ => None,
    };
    parts.extend(state);
    if chat.get("state").is_some() || chat.get("cloud").is_some() || chat.get("machine").is_some() {
        let place = if chat.get("cloud").and_then(Value::as_bool).unwrap_or(false) {
            strings.format("menu.menuBar.chat.cloud", "Cloud")
        } else if let Some(machine) = non_empty(chat, "machine") {
            truncate_middle(machine, WORKSPACE_LIMIT)
        } else {
            strings.format("menu.menuBar.chat.thisMac", "This Mac")
        };
        parts.push(place);
    }
    (!parts.is_empty()).then(|| parts.join(" · "))
}

/// One chat's row.
pub fn row(chat: &Value, strings: &Strings) -> Value {
    let mut row = Map::new();
    row.insert("id".into(), json!(str_field(chat, "id").unwrap_or_default()));
    row.insert("title".into(), json!(label(chat, strings)));
    row.insert("name".into(), json!(str_field(chat, "title").unwrap_or_default().trim()));
    if let Some(harness) = str_field(chat, "harness") {
        row.insert("harness".into(), json!(harness));
    }
    if let Some(detail) = detail(chat, strings) {
        row.insert("detail".into(), json!(detail));
    }
    if let Some(at) = chat.get("at").filter(|at| at.is_number()) {
        row.insert("at".into(), at.clone());
    }
    json!({ "chat": row })
}

fn at(chat: &Value) -> f64 {
    chat.get("at").and_then(Value::as_f64).unwrap_or(f64::NEG_INFINITY)
}

/// A chat list under its header, newest first and capped at [`CHAT_LIMIT`], ending with More…
/// (Search Everything) past the cap and with `end` (New Chat) after it; empty for none.
pub fn section(
    list: Option<&Value>,
    header: String,
    end: Option<Value>,
    strings: &Strings,
) -> Vec<Value> {
    let Some(list) = present(list) else { return Vec::new() };
    let mut shown = list.get("shown").and_then(Value::as_array).cloned().unwrap_or_default();
    if shown.is_empty() {
        return Vec::new();
    }
    // Newest first; a chat that does not say when it changed keeps its place after the dated ones.
    shown.sort_by(|a, b| at(b).total_cmp(&at(a)));
    let more = int_field(list, "more").max(0) as usize + shown.len().saturating_sub(CHAT_LIMIT);
    shown.truncate(CHAT_LIMIT);
    let mut rows = vec![json!({ "header": header })];
    rows.extend(shown.iter().map(|chat| row(chat, strings)));
    if more > 0 {
        rows.push(action(
            "search.chats",
            Some(strings.format("menu.menuBar.more", "More…")),
            "ellipsis",
        ));
    }
    rows.extend(end);
    rows
}
