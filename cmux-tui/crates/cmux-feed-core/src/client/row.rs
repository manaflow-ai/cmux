//! Everything one Feed row says, as values (Swift `FeedRowContent` and
//! `FeedPlace`): what happened, one line of detail, who did it, where, its
//! icon and marks. The page renders these; it never re-derives them.

use cmux_json::JsonGet as _;
use serde::Serialize;
use serde_json::{Map, Value};

use super::item::{FeedItem, Priority, State};

/// Where an item happened, in the person's words: the agent, the
/// workspace and the tab, by name. Items carry only ids, so the daemon
/// resolves them against its own store; nil parts fall back to what the
/// poster declared.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Place {
    /// The agent or harness ("Claude Code", a named chat session).
    pub agent: Option<String>,
    pub workspace: Option<String>,
    pub tab: Option<String>,
}

impl Place {
    /// A place whose agent is a harness id (`claude`), named as products are named.
    pub fn with_harness(
        harness: Option<&str>,
        workspace: Option<String>,
        tab: Option<String>,
    ) -> Self {
        Self { agent: harness.map(agent_name), workspace, tab }
    }
}

/// Product names stay in English.
pub fn agent_name(harness: &str) -> String {
    match harness {
        "claude" => "Claude Code",
        "codex" => "Codex",
        "opencode" => "OpenCode",
        "gemini" => "Antigravity",
        "cursor" => "Cursor",
        "pi" => "Pi",
        other => other,
    }
    .to_owned()
}

/// `row` of a view item (feed-page.md section 2).
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Row {
    /// What happened: "Allow rm -rf build?", "Finished: updated FeedModel.swift".
    pub headline: String,
    /// One line of concrete detail: the command, the question, the first
    /// line of the body.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    /// The detail is code (a command): drawn monospaced.
    pub detail_is_code: bool,
    /// The agent or poster: "Claude Code".
    #[serde(skip_serializing_if = "Option::is_none")]
    pub who: Option<String>,
    /// "api-server › Fix login redirect".
    #[serde(rename = "where", skip_serializing_if = "Option::is_none")]
    pub place: Option<String>,
    /// The icon registry name the page draws (`terminal`, `agent.question`, ...).
    pub icon: &'static str,
    pub urgent: bool,
    pub dimmed: bool,
    pub local: bool,
}

fn non_empty(text: &str) -> Option<&str> {
    let trimmed = text.trim();
    (!trimmed.is_empty()).then_some(trimmed)
}

/// The first line with text.
fn first_line(text: &str) -> &str {
    text.lines().map(str::trim).find(|line| !line.is_empty()).unwrap_or_default()
}

/// Without Markdown's emphasis and code marks, so a one-line detail reads as text.
fn plain(text: &str) -> String {
    if !text.as_bytes().iter().any(|&b| matches!(b, b'*' | b'_' | b'`')) {
        return if text.starts_with('#') {
            text.trim_start_matches('#').trim().to_owned()
        } else {
            text.to_owned()
        };
    }
    let mut out = String::with_capacity(text.len());
    let mut chars = text.chars().peekable();
    while let Some(ch) = chars.next() {
        match ch {
            '`' => {}
            '*' if chars.peek() == Some(&'*') => {
                chars.next();
            }
            '_' if chars.peek() == Some(&'_') => {
                chars.next();
            }
            other => out.push(other),
        }
    }
    if out.starts_with('#') {
        return out.trim_start_matches('#').trim().to_owned();
    }
    out
}

fn strip_https(text: &str) -> String {
    if text.contains("https://") { text.replace("https://", "") } else { text.to_owned() }
}

fn contains_folded(haystack: &str, needle: &str) -> bool {
    if needle.is_empty() {
        return true;
    }
    if haystack.is_ascii() && needle.is_ascii() {
        let h = haystack.as_bytes();
        let n = needle.as_bytes();
        if n.len() > h.len() {
            return false;
        }
        return h.windows(n.len()).any(|window| window.eq_ignore_ascii_case(n));
    }
    haystack.to_lowercase().contains(&needle.to_lowercase())
}

impl Row {
    pub fn of(item: &FeedItem, place: Option<&Place>) -> Self {
        let (headline, detail, detail_is_code) = lines_raw(item);
        let who = who(item, place);
        let place = place_text(item, place, &who);
        Self {
            headline,
            detail: (!detail.is_empty()).then_some(detail),
            detail_is_code,
            who: (!who.is_empty()).then_some(who),
            place: (!place.is_empty()).then_some(place),
            icon: icon_raw(item),
            urgent: item.is_open_request() && item.priority >= Priority::High,
            dimmed: matches!(item.state, State::Expired | State::Cancelled),
            local: item.is_local(),
        }
    }

    /// Direct `serde_json::Value` construction matching [`Serialize`] without intermediate
    /// serializer overhead on the hot `feed.view.read` path.
    pub(crate) fn into_value(self) -> Value {
        let mut map = Map::new();
        map.insert("headline".to_owned(), Value::String(self.headline));
        if let Some(detail) = self.detail {
            map.insert("detail".to_owned(), Value::String(detail));
        }
        map.insert("detail_is_code".to_owned(), Value::Bool(self.detail_is_code));
        if let Some(who) = self.who {
            map.insert("who".to_owned(), Value::String(who));
        }
        if let Some(place) = self.place {
            map.insert("where".to_owned(), Value::String(place));
        }
        map.insert("icon".to_owned(), Value::String(self.icon.to_owned()));
        map.insert("urgent".to_owned(), Value::Bool(self.urgent));
        map.insert("dimmed".to_owned(), Value::Bool(self.dimmed));
        map.insert("local".to_owned(), Value::Bool(self.local));
        Value::Object(map)
    }
}

/// What happened and its one line of detail, from the item alone, borrowing directly from
/// `item.prompt` instead of materializing an owned [`Prompt`].
fn lines_raw(item: &FeedItem) -> (String, String, bool) {
    let (detail, is_code) = detail_raw(item);
    let title = item.title.trim();
    // A title that only names its poster ("GitHub", "Agent") says nothing: the detail leads.
    let generic = title.is_empty()
        || title == item.poster.label
        || item.poster.harness.as_deref() == Some(title);
    if generic && !detail.is_empty() {
        return (detail, String::new(), false);
    }
    let headline = title.to_owned();
    // A detail the headline already says ("Asked: Which branch…" over "Which branch…") is left out.
    let shown = if generic || detail.is_empty() || contains_folded(title, &detail) {
        String::new()
    } else {
        detail
    };
    (headline, shown, !generic && is_code)
}

fn detail_raw(item: &FeedItem) -> (String, bool) {
    let body = || plain(first_line(&item.body));
    let prompt = &item.prompt;
    match item.kind.as_str() {
        "approve" => {
            let action = prompt.get("action");
            if let Some(command) =
                action.and_then(|a| a.get_str("command")).and_then(|c| non_empty(first_line(c)))
            {
                return (command.to_owned(), true);
            }
            let summary = first_line(action.and_then(|a| a.get_str("summary")).unwrap_or_default());
            (if summary.is_empty() { body() } else { summary.to_owned() }, false)
        }
        "question" => (plain(first_line(prompt.get_str("question").unwrap_or_default())), false),
        "choice" => {
            let question = prompt
                .get_array("questions")
                .first()
                .and_then(|q| q.get_str("question"))
                .unwrap_or_default();
            (plain(first_line(question)), false)
        }
        "confirm" => (plain(first_line(prompt.get_str("statement").unwrap_or_default())), false),
        "sign-in" => (strip_https(prompt.get_str("origin").unwrap_or_default()), false),
        "passkey" => {
            let text =
                prompt.get_str("rp_id").or_else(|| prompt.get_str("origin")).unwrap_or_default();
            (strip_https(text), false)
        }
        "file" => (plain(first_line(prompt.get_str("purpose").unwrap_or_default())), false),
        "handoff" => {
            let text = prompt
                .get_str("resume_hint")
                .or_else(|| prompt.get_str("reason"))
                .unwrap_or_default();
            (plain(first_line(text)), false)
        }
        _ => (body(), false),
    }
}

fn icon_raw(item: &FeedItem) -> &'static str {
    match item.kind.as_str() {
        "notice" => match item.poster.kind.as_str() {
            "integration" => "integration",
            "server" | "vm" => "machine.remote",
            "automation" => "automation",
            "system" if item.context_str("terminal").is_some() => "terminal",
            _ => "notification",
        },
        "approve" => match item.prompt.get("action").and_then(|a| a.get_str("type")) {
            Some("command") => "terminal",
            Some("edit") => "action.edit",
            Some("network") => "network",
            Some("install") => "package",
            _ => "tools",
        },
        "question" => "agent.question",
        "choice" => "feed.choice",
        "confirm" => "action.confirm",
        "sign-in" => "account.signin",
        "passkey" => "account.passkey",
        "review" => "action.review",
        "input" => "feed.input",
        "file" => "file.new",
        "handoff" => "agent.handoff",
        _ => "feed.custom",
    }
}

fn who(item: &FeedItem, place: Option<&Place>) -> String {
    if let Some(agent) = place.and_then(|p| p.agent.as_deref()).and_then(non_empty) {
        return agent.to_owned();
    }
    if let Some(harness) = item.poster.harness.as_deref().and_then(non_empty) {
        return harness.to_owned();
    }
    // The permission bridge's placeholder label names nobody.
    let label = item.poster.label.trim();
    match item.poster.kind.as_str() {
        "agent" | "harness" if label.eq_ignore_ascii_case("agent") => String::new(),
        _ => label.to_owned(),
    }
}

/// The resolved workspace and tab; else what the poster declared (a hook
/// posts its folder as its label), never an opaque id.
fn place_text(item: &FeedItem, place: Option<&Place>, who: &str) -> String {
    if let Some(place) = place {
        match (
            place.workspace.as_deref().and_then(non_empty),
            place.tab.as_deref().and_then(non_empty),
        ) {
            (Some(ws), Some(tab)) => {
                let mut out = String::with_capacity(ws.len() + tab.len() + 5);
                out.push_str(ws);
                out.push_str(" › ");
                out.push_str(tab);
                return out;
            }
            (Some(only), None) | (None, Some(only)) => return only.to_owned(),
            (None, None) => {}
        }
    }
    let label = item.poster.label.trim();
    let harness = item.poster.harness.as_deref().and_then(non_empty);
    if label.is_empty() || label == who || harness.is_none() || label.eq_ignore_ascii_case("agent")
    {
        return String::new();
    }
    label.to_owned()
}
