//! An app tab says where a chat is now. A session's environment says where it
//! started. Index the whole snapshot before filtering, so moving a tab never
//! leaves a second copy in its old workspace.

use serde::Serialize;
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use uuid::Uuid;

/// Only the facts needed from local and cached peer sessions. No other env
/// values or private details of an app tab belong in a roster response.
#[derive(Debug, Default)]
pub(crate) struct Session {
    pub session: String,
    pub agent_session_id: Option<String>,
    pub name: Option<String>,
    pub title: Option<String>,
    pub harness: Option<String>,
    pub family: Option<String>,
    pub host: Option<String>,
    pub host_name: Option<String>,
    pub state: String,
    pub details: Details,
    pub workspace_id: Option<String>,
    pub tab_id: Option<String>,
}

/// Only daemon summaries may supply these fields. Never copy an error, prompt,
/// or arbitrary metadata from an app tab into a roster.
#[derive(Clone, Debug, Default, Serialize)]
pub(crate) struct Details {
    /// Resolve local summaries only after the workspace and tab filters.
    #[serde(skip)]
    pub local_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub status: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lane_state: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lane_since: Option<u64>,
    /// End of the failed chat turn, independent of work in a child session.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub failed_turn_at: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub failure: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub resets_at: Option<u64>,
}

#[derive(Debug, Serialize)]
pub(crate) struct Row {
    pub session: Option<String>,
    /// A terminal hook or an older app can bind the harness-native ID.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub acp_session: Option<String>,
    pub name: Option<String>,
    pub title: Option<String>,
    pub harness: Option<String>,
    pub host: Option<String>,
    pub host_name: Option<String>,
    pub state: &'static str,
    #[serde(flatten)]
    pub details: Details,
    pub tab_id: Option<String>,
    pub pane_id: Option<String>,
    pub agent_link: Option<String>,
    pub tab_link: Option<String>,
    pub source: &'static str,
}

/// Native links use the release scheme in every build. Check the round trip
/// so an arbitrary title or a session containing a query never becomes a link.
pub(crate) fn agent_link(harness: &str, session: &str) -> Option<String> {
    let link = format!("cmux://agent/{harness}/{session}");
    let parsed = crate::agent_link::find(&link)?.ok()?;
    (parsed.harness == harness && parsed.session == session).then_some(link)
}

/// List rows use the native ID when available and can come from an older peer.
pub(crate) fn summary_agent_link(row: &Value) -> Option<String> {
    let family = text(row, "family").or_else(|| text(row, "harness"))?;
    let session = text(row, "agentSessionId").or_else(|| text(row, "agent_session_id"))?;
    agent_link(family, session)
}

fn resource(id: &str, prefix: &str) -> Option<Uuid> {
    let hex = match id.strip_prefix(prefix) {
        Some(hex) if hex.len() == 32 => hex,
        None if matches!(id.len(), 32 | 36) => id,
        _ => return None,
    };
    Uuid::try_parse(hex).ok()
}

pub(crate) fn tab_link(id: &str) -> Option<String> {
    Some(format!("cmux://tab/tab_{}", resource(id, "tab_")?.simple()))
}

fn target<'a>(value: &'a str, kind: &str, prefix: &str) -> Result<&'a str, String> {
    let value = value.trim();
    let invalid = || format!("expected a {kind} id or cmux://{kind}/{prefix}… link");
    let id = if let Some((scheme, path)) = value.split_once("://") {
        let valid = is_build_scheme(scheme);
        let (route, id) = path.split_once('/').ok_or_else(invalid)?;
        if !valid || route != kind || !id.starts_with(prefix) {
            return Err(invalid());
        }
        id.split_once('?').map_or(id, |(id, _)| id)
    } else {
        value
    };
    resource(id, prefix).map(|_| id).ok_or_else(invalid)
}

pub(crate) fn tab_id(value: &str) -> Result<&str, String> {
    target(value, "tab", "tab_")
}

pub(crate) fn workspace_id(value: &str) -> Result<&str, String> {
    target(value, "workspace", "ws_")
}

fn text<'a>(value: &'a Value, key: &str) -> Option<&'a str> {
    value.get(key)?.as_str().filter(|s| !s.is_empty())
}

/// The app's `extra.agent` (cmux-tui-core `state/values/tab_agent.rs`) first, then a top-level
/// `agent` (a terminal hook's binding this CLI adds), then an older app's
/// `extra.conversation.agent_session`.
fn agent(tab: &Value) -> &Value {
    let extra = &tab["extra"]["agent"];
    if extra.is_object() {
        return extra;
    }
    let nested = &tab["extra"]["conversation"]["agent_session"];
    if text(&tab["agent"], "session").is_some() || !nested.is_object() {
        &tab["agent"]
    } else {
        nested
    }
}

/// A cmux build's URL scheme: `cmux`, then `-` or `.` separated lowercase segments
/// (`cmux-nightly`, `cmux-rc`, `cmux-dev-<tag>`, `cmux.<name>`), as cmux-action-catalog's
/// `is_build_scheme` and the webview's `CMUX_SCHEME`. A link any build minted names the same tab.
pub(crate) fn is_build_scheme(scheme: &str) -> bool {
    let Some(rest) = scheme.strip_prefix("cmux") else { return false };
    let Some(tail) = rest.strip_prefix('-').or_else(|| rest.strip_prefix('.')) else {
        return rest.is_empty();
    };
    tail.split(['-', '.']).all(|segment| {
        !segment.is_empty() && segment.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
    })
}

/// Older snapshots carry an acp: prefix and no top-level agent object.
pub(crate) fn agent_session(tab: &Value) -> Option<&str> {
    let agent = agent(tab);
    if agent["bound"] == false {
        return None;
    }
    let id = text(agent, "session").or_else(|| text(tab, "agent_session"))?;
    Some(id.strip_prefix("acp:").unwrap_or(id)).filter(|id| !id.is_empty())
}

fn state(status: &str) -> &'static str {
    match status {
        "live" | "running" | "waiting" | "stopping" | "working" | "blocked" => "live",
        "idle" | "ready" => "idle",
        "ended" | "closed" => "ended",
        _ => "unknown",
    }
}

fn row(tab: Option<&Value>, known: Option<&Session>, source: &'static str) -> Row {
    let binding = tab.map(agent);
    let field = |key| binding.and_then(|a| text(a, key)).map(str::to_owned);
    let session =
        tab.and_then(agent_session).map(str::to_owned).or_else(|| known.map(|s| s.session.clone()));
    let harness = known.and_then(|s| s.harness.clone()).or_else(|| field("harness"));
    let link_id = known.and_then(|s| s.agent_session_id.as_deref()).or(session.as_deref());
    let family = known.and_then(|s| s.family.as_deref()).or(harness.as_deref());
    let tab_id = tab.and_then(|t| text(t, "id")).map(str::to_owned);
    Row {
        name: known
            .and_then(|s| s.name.clone())
            .or_else(|| tab.and_then(|t| text(t, "name")).map(str::to_owned)),
        title: known.and_then(|s| s.title.clone()),
        agent_link: family.zip(link_id).and_then(|(h, id)| agent_link(h, id)),
        acp_session: known
            .filter(|s| Some(s.session.as_str()) != session.as_deref())
            .map(|s| s.session.clone()),
        session,
        harness,
        host: field("host").or_else(|| known.and_then(|s| s.host.clone())),
        host_name: field("host_name").or_else(|| known.and_then(|s| s.host_name.clone())),
        details: known.map(|s| s.details.clone()).unwrap_or_default(),
        state: state(
            known
                .map(|s| s.state.as_str())
                .or_else(|| binding.and_then(|a| text(a, "state")))
                .unwrap_or_default(),
        ),
        tab_link: tab_id.as_deref().and_then(tab_link),
        tab_id,
        pane_id: tab.and_then(|t| text(t, "pane_id")).map(str::to_owned),
        source,
    }
}

fn same_workspace(a: &str, b: &str) -> bool {
    a == b || resource(a, "ws_").is_some_and(|id| resource(b, "ws_") == Some(id))
}

pub(crate) fn join(
    workspace: &str,
    workspace_key: Option<&str>,
    tabs: &[Value],
    sessions: &[Session],
) -> Vec<Row> {
    let matches = |id: &str| {
        same_workspace(workspace, id) || workspace_key.is_some_and(|key| same_workspace(key, id))
    };
    rows(
        tabs,
        sessions,
        |tab| {
            text(tab, "workspace_id").or_else(|| text(tab, "workspace")).is_none_or(matches)
                || text(tab, "workspace_key").is_some_and(matches)
        },
        |s| s.workspace_id.as_deref().is_some_and(matches),
    )
}

/// A tab lookup uses the same precedence as a workspace. A stale environment
/// cannot identify the occupant of an empty or repurposed tab.
pub(crate) fn resolve_tab(
    link: &str,
    tabs: &[Value],
    sessions: &[Session],
) -> Result<Option<Row>, String> {
    let id = resource(tab_id(link)?, "tab_");
    let matches = rows(
        tabs,
        sessions,
        |tab| text(tab, "id").and_then(|s| resource(s, "tab_")) == id,
        |_| false,
    );
    Ok(matches.into_iter().find(|r| r.session.is_some()))
}

fn rows(
    tabs: &[Value],
    sessions: &[Session],
    include_tab: impl Fn(&Value) -> bool,
    include_env: impl Fn(&Session) -> bool,
) -> Vec<Row> {
    // A move keeps the same ID on both hosts. Keep all candidates until
    // the tab tells us which host it follows, including for native IDs.
    let mut known: HashMap<&str, Vec<&Session>> = HashMap::new();
    for session in sessions {
        known.entry(&session.session).or_default().push(session);
        if let Some(id) = session.agent_session_id.as_deref() {
            known.entry(id).or_default().push(session);
        }
    }

    let mut out = Vec::new();
    let mut bound = HashSet::new();
    let mut terminals = HashMap::new();
    for tab in tabs {
        let Some(id) = text(tab, "id") else { continue };
        let session = agent_session(tab);
        let kind = text(tab, "content_kind");
        if session.is_some() || kind == Some("conversation") {
            if let Some(id) = session {
                bound.insert(id);
            }
            if include_tab(tab) {
                let binding = agent(tab);
                let host_matches = |s: &Session, key| {
                    text(binding, key).is_some_and(|host| {
                        s.host_name.as_deref() == Some(host) || s.host.as_deref() == Some(host)
                    })
                };
                let matched = session.and_then(|id| {
                    known.get(id)?.iter().copied().min_by_key(|s| {
                        (
                            !host_matches(s, "host_name"),
                            !host_matches(s, "host"),
                            matches!(state(&s.state), "ended" | "unknown"),
                            s.session != id,
                        )
                    })
                });
                out.push(row(Some(tab), matched, "tab"));
            }
        } else if kind == Some("terminal") {
            // The shell's surface may name the terminal rather than its tab.
            if let Some(key) = resource(id, "tab_") {
                terminals.insert(key, tab);
            }
            if let Some(key) = text(tab, "content_id").and_then(|s| resource(s, "term_")) {
                terminals.insert(key, tab);
            }
        }
    }

    for s in sessions {
        if bound.contains(s.session.as_str())
            || s.agent_session_id.as_deref().is_some_and(|id| bound.contains(id))
        {
            continue;
        }
        let terminal = s
            .tab_id
            .as_deref()
            .and_then(|id| resource(id, "tab_").or_else(|| resource(id, "term_")))
            .and_then(|key| terminals.get(&key).copied())
            .filter(|_| state(&s.state) != "ended" && s.state != "disconnected");
        if terminal.map_or_else(|| include_env(s), &include_tab) {
            out.push(row(terminal, Some(s), "env"));
        }
    }
    out.sort_by(|a, b| {
        (a.state != "live", &a.name, &a.session, &a.tab_id).cmp(&(
            b.state != "live",
            &b.name,
            &b.session,
            &b.tab_id,
        ))
    });
    out
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "workspace_roster_tests.rs"]
mod tests;
