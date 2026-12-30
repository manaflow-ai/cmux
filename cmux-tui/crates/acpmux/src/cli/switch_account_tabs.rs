//! Conversation tab discovery and `--replace-tab` operations for `acpmux switch-account`.

use std::collections::HashSet;

use anyhow::{Context as _, Result, anyhow, bail};
use serde_json::Value;

use super::non_empty;

/// One open conversation tab discovered in the cmux app snapshot/topology.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConversationTab {
    pub tab_id: String,
    pub pane_id: Option<String>,
    pub workspace_id: Option<String>,
    pub session_id: String,
}

impl ConversationTab {
    /// Whether this tab shows `routed_session_id` (matching bare IDs, `acp:` prefixes, or `peer/id`).
    pub fn matches_session(&self, routed_session_id: &str) -> bool {
        let tab_sid = strip_acp_prefix(&self.session_id);
        let want = strip_acp_prefix(routed_session_id);
        if tab_sid == want {
            return true;
        }
        if let Some((_, bare)) = want.split_once('/')
            && tab_sid == bare
        {
            return true;
        }
        if let Some((_, bare)) = tab_sid.split_once('/')
            && bare == want
        {
            return true;
        }
        false
    }
}

/// App tab operations needed by `--pane` and `--replace-tab`.
pub trait TabOps {
    fn conversation_tabs(&self) -> Result<Vec<ConversationTab>>;
    fn open_session_tab(
        &self,
        session: &str,
        pane: &str,
        host: Option<&str>,
    ) -> Result<Option<String>>;
    fn close_tab(&self, tab_id: &str) -> Result<()>;
}

/// Default `TabOps` for `acpmux` CLI: delegates to the installed `cmux` CLI.
pub struct CmuxCliTabOps;

const TAB_OP_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(30);

impl CmuxCliTabOps {
    fn run_cmux_json(args: &[&str]) -> Result<Value> {
        let binary = crate::login_env::cmux_cli();
        let out = cmux_process::Command::new(&binary)
            .arg("--json")
            .args(args)
            .stdin(cmux_process::Stdio::null())
            .stdout(cmux_process::Stdio::piped())
            .stderr(cmux_process::Stdio::piped())
            .output_within(TAB_OP_TIMEOUT)
            .with_context(|| format!("cannot run {} {}", binary.display(), args.join(" ")))?;
        let stdout = String::from_utf8_lossy(&out.stdout);
        let stderr = String::from_utf8_lossy(&out.stderr);
        if !out.status.success() {
            let msg = stderr.trim();
            let msg = if msg.is_empty() { stdout.trim() } else { msg };
            bail!("cmux {} failed: {msg}", args.join(" "));
        }
        stdout
            .lines()
            .rev()
            .find_map(|line| serde_json::from_str::<Value>(line.trim()).ok())
            .ok_or_else(|| anyhow!("cmux {} returned non-JSON output", args.join(" ")))
    }
}

impl TabOps for CmuxCliTabOps {
    fn conversation_tabs(&self) -> Result<Vec<ConversationTab>> {
        let snapshot = Self::run_cmux_json(&["agents", "snapshot"])?;
        Ok(parse_conversation_tabs(&snapshot))
    }

    fn open_session_tab(
        &self,
        session: &str,
        pane: &str,
        host: Option<&str>,
    ) -> Result<Option<String>> {
        let mut args = vec!["agent", "open-tab", session, "--target", pane];
        if let Some(host) = host {
            args.extend(["--host", host]);
        }
        let reply = Self::run_cmux_json(&args)?;
        Ok(extract_opened_tab_id(&reply))
    }

    fn close_tab(&self, tab_id: &str) -> Result<()> {
        Self::run_cmux_json(&["tab", tab_id, "close"])?;
        Ok(())
    }
}

/// Extract open conversation tabs from either a composed `agents snapshot` or raw `snapshot.get`.
pub fn parse_conversation_tabs(snapshot: &Value) -> Vec<ConversationTab> {
    let mut tabs = Vec::new();
    let mut seen = HashSet::new();

    // 1. Flat `tabs[]` array produced by `cmux agents snapshot`.
    for tab in snapshot.get("tabs").and_then(Value::as_array).into_iter().flatten() {
        let Some(tab_id) = non_empty(tab, "id") else { continue };
        let Some(session_id) = non_empty(tab, "agent_session") else { continue };
        if seen.insert(tab_id.to_owned()) {
            tabs.push(ConversationTab {
                tab_id: tab_id.to_owned(),
                pane_id: non_empty(tab, "pane_id").map(str::to_owned),
                workspace_id: non_empty(tab, "workspace_id").map(str::to_owned),
                session_id: strip_acp_prefix(session_id).to_owned(),
            });
        }
    }

    // 2. Nested `topology` produced by `snapshot.get` (`workspaces -> panes -> tabs`).
    let topology = snapshot.get("topology").unwrap_or(snapshot);
    visit_topology_tabs(topology, None, None, &mut seen, &mut tabs);
    tabs
}

fn visit_topology_tabs(
    value: &Value,
    workspace_id: Option<&str>,
    pane_id: Option<&str>,
    seen: &mut HashSet<String>,
    out: &mut Vec<ConversationTab>,
) {
    match value {
        Value::Object(obj) => {
            let ws = obj
                .get("workspace_id")
                .and_then(Value::as_str)
                .or_else(|| {
                    obj.get("id").and_then(Value::as_str).filter(|id| id.starts_with("ws_"))
                })
                .or(workspace_id);
            let pane = obj
                .get("pane_id")
                .and_then(Value::as_str)
                .or_else(|| {
                    obj.get("id").and_then(Value::as_str).filter(|id| id.starts_with("pane_"))
                })
                .or(pane_id);
            if let (Some(tab_id), Some(session_id)) = (
                obj.get("id").and_then(Value::as_str).filter(|s| !s.is_empty()),
                obj.get("agent_session").and_then(Value::as_str).filter(|s| !s.is_empty()),
            ) && seen.insert(tab_id.to_owned())
            {
                out.push(ConversationTab {
                    tab_id: tab_id.to_owned(),
                    pane_id: pane.map(str::to_owned),
                    workspace_id: ws.map(str::to_owned),
                    session_id: strip_acp_prefix(session_id).to_owned(),
                });
            }
            for child in obj.values() {
                visit_topology_tabs(child, ws, pane, seen, out);
            }
        }
        Value::Array(items) => {
            for item in items {
                visit_topology_tabs(item, workspace_id, pane_id, seen, out);
            }
        }
        _ => {}
    }
}

/// Extract the opened tab id from `agent.openSessionTab` / `cmux agent open-tab --json`.
pub fn extract_opened_tab_id(reply: &Value) -> Option<String> {
    for ptr in [
        "/tab_id",
        "/tabId",
        "/tab",
        "/value/tab_id",
        "/value/tabId",
        "/result/tab_id",
        "/result/tabId",
    ] {
        if let Some(id) = reply.pointer(ptr).and_then(Value::as_str).filter(|s| !s.is_empty()) {
            return Some(id.to_owned());
        }
    }
    None
}

fn strip_acp_prefix(s: &str) -> &str {
    s.strip_prefix("acp:").unwrap_or(s)
}
