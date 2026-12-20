//! `acpmux who` and the workspace_roster tool share the app read and the daemon request.
//! A scoped tab list cannot show that a session left this workspace. The session snapshot
//! has the same tabs plus the panes and screens that locate each one, in a single read.

use std::collections::HashMap;
use std::process::Stdio;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use serde::Deserialize;
use serde_json::{Map, Value, json};

use crate::errors::AppError;
use crate::rpc::method;
use crate::workspace_roster::{agent_session, tab_id, workspace_id};

#[derive(clap::Args, Debug, Clone)]
pub struct WhoArgs {
    /// Workspace id, workspace link, or current for this shell's CMUX_WORKSPACE_ID (default).
    #[arg(long, conflicts_with = "tab")]
    pub workspace: Option<String>,
    /// Find the agent in a single tab by its id or cmux link.
    #[arg(long)]
    pub tab: Option<String>,
    /// Only chats running this harness (exact name, case insensitive).
    #[arg(long)]
    pub harness: Option<String>,
    /// Only chats whose model starts with this text (case insensitive).
    #[arg(long)]
    pub model: Option<String>,
    /// Only chats with a failed turn, even if the agent is ready again.
    /// For a local agent, use acp_session (or session if absent) with `cmux chat read <id>`
    /// to see its messages or `cmux retry <id>` to retry a failed turn.
    #[arg(long)]
    pub failed: bool,
}

impl WhoArgs {
    /// Filter after matching tabs to sessions so that text and JSON use the same identities.
    fn filter(&self, answer: &mut Value) {
        if self.harness.is_none() && self.model.is_none() && !self.failed {
            return;
        }
        let Some(rows) = answer.get_mut("sessions").and_then(Value::as_array_mut) else {
            return;
        };
        let prefix = self.model.as_deref().map(str::to_ascii_lowercase);
        let mut missing = 0usize;
        rows.retain(|row| {
            if field(row, "session").is_none() {
                return false;
            }
            let mut incomplete = false;
            if let Some(h) = &self.harness {
                match field(row, "harness") {
                    Some(v) if !v.eq_ignore_ascii_case(h) => return false,
                    None => incomplete = true,
                    _ => {}
                }
            }
            if let Some(p) = prefix.as_deref() {
                match field(row, "model") {
                    Some(v) if !v.to_ascii_lowercase().starts_with(p) => return false,
                    None => incomplete = true,
                    _ => {}
                }
            }
            if self.failed && !row["failed_turn_at"].is_u64() {
                match field(row, "lane_state") {
                    Some("failed") => {}
                    Some(_) => return false,
                    None => incomplete = true,
                }
            }
            if incomplete {
                missing += 1;
            }
            !incomplete
        });
        if missing > 0 {
            answer["skipped_missing_details"] = json!(missing);
            let noun = if missing == 1 { "chat" } else { "chats" };
            answer["message"] = json!(format!(
                "Skipped {missing} {noun} without enough details to check these filters."
            ));
        } else if rows.is_empty() && answer.get("message").is_none() {
            answer["message"] = json!("No agents match these filters.");
        }
    }
}

const NO_WORKSPACE: &str =
    "CMUX_WORKSPACE_ID is unset. Pass a workspace id or link with --workspace.";

#[derive(Deserialize)]
struct Snapshot {
    workspaces: Vec<Value>,
    screens: Vec<Value>,
    panes: Vec<Value>,
    tabs: Vec<Value>,
    #[serde(default)]
    agents: Vec<Value>,
}

async fn snapshot() -> Result<Snapshot> {
    let binary = crate::login_env::cmux_cli_or(crate::tool_env::var("CMUX_BIN"));
    let mut command = tokio::process::Command::new(binary);
    crate::tool_env::child(&mut command);
    command
        .args(["--json", "session", "current", "snapshot"])
        .stdin(Stdio::null())
        .kill_on_drop(true);
    // A bound on a hung app, not on a busy one: a loaded host answers a full snapshot in seconds.
    let output = tokio::time::timeout(Duration::from_secs(30), command.output())
        .await
        .map_err(|_| AppError::timeout("cmux session current snapshot took over 30 seconds"))?
        .context("cannot run cmux session current snapshot")?;
    if !output.status.success() {
        let error = serde_json::from_slice::<Value>(&output.stdout).ok();
        let stderr = String::from_utf8_lossy(&output.stderr);
        let reason = error
            .as_ref()
            .and_then(|v| v.pointer("/error/message").or_else(|| v.get("message")))
            .and_then(Value::as_str)
            .unwrap_or_else(|| stderr.trim());
        bail!("cmux session current snapshot failed ({}): {reason}", output.status);
    }
    serde_json::from_slice(&output.stdout).context("invalid cmux session current snapshot")
}

fn field<'a>(row: &'a Value, key: &str) -> Option<&'a str> {
    row.get(key)?.as_str().filter(|s| !s.is_empty())
}

/// Only send identity and placement to acpmux. A snapshot can also contain unrelated
/// workspace state, terminal commands and the rest of each conversation's metadata.
fn project(row: &Value, keys: &[&str]) -> Map<String, Value> {
    keys.iter().filter_map(|&k| Some((k.to_owned(), row.get(k)?.clone()))).collect()
}

fn parents<'a>(rows: &'a [Value], key: &str) -> HashMap<&'a str, &'a str> {
    rows.iter().filter_map(|row| Some((field(row, "id")?, field(row, key)?))).collect()
}

impl Snapshot {
    /// Terminal hooks know the native session before the daemon has adopted it.
    /// Keep only the latest active binding per terminal, never a last reply or prompt.
    fn terminal_agents(&self) -> HashMap<&str, (u64, Value)> {
        let mut active = HashMap::new();
        for hook in &self.agents {
            let (Some(terminal), Some(session)) =
                (field(hook, "terminal_id"), field(&hook["extra"], "agent_session_id"))
            else {
                continue;
            };
            if matches!(field(hook, "state"), Some("done" | "ended" | "closed")) {
                continue;
            }
            let time =
                field(hook, "updated_at_ms").and_then(|s| s.parse::<u64>().ok()).unwrap_or(0);
            if active.get(terminal).is_some_and(|(seen, _)| *seen > time) {
                continue;
            }
            active.insert(
                terminal,
                (
                    time,
                    json!({
                        "session": session, "harness": field(&hook["extra"], "agent"),
                        "state": field(hook, "state"),
                    }),
                ),
            );
        }
        active
    }

    fn request(
        &self,
        workspace: Option<&str>,
        tab: Option<&str>,
        session: &str,
        current: Option<&str>,
    ) -> Result<Value> {
        let screen_of = parents(&self.panes, "screen_id");
        let workspace_of = parents(&self.screens, "workspace_id");
        let keys: HashMap<_, _> = self
            .workspaces
            .iter()
            .filter_map(|w| Some((field(w, "id")?, w.pointer("/extra/key")?.as_str()?)))
            .collect();
        let terminal_agents = self.terminal_agents();
        let mut tabs = Vec::with_capacity(self.tabs.len());
        let mut resident = None;
        for row in &self.tabs {
            // A tab mid-move can name a pane the snapshot has not placed yet: leave it out
            // rather than fail the whole roster.
            let Some(ws) = field(row, "pane_id")
                .and_then(|pane| screen_of.get(pane))
                .and_then(|screen| workspace_of.get(screen))
                .copied()
            else {
                continue;
            };
            let mut view = project(row, &["id", "pane_id", "name", "content_kind", "content_id"]);
            if let Some(id) = field(row, "agent_session") {
                view.insert("agent_session".into(), json!(id));
            }
            view.insert("workspace_id".into(), json!(ws));
            if let Some(key) = keys.get(ws) {
                view.insert("workspace_key".into(), json!(key));
            }
            let agent = |v| project(v, &["session", "harness", "host", "host_name", "bound"]);
            if let Some(value) = row.get("agent").filter(|v| v.is_object()) {
                view.insert("agent".into(), Value::Object(agent(value)));
            }
            let mut extra = Map::new();
            if let Some(value) = row.pointer("/extra/agent").filter(|v| v.is_object()) {
                extra.insert("agent".into(), Value::Object(agent(value)));
            }
            if let Some(value) = row.pointer("/extra/conversation/agent_session") {
                extra.insert("conversation".into(), json!({"agent_session": agent(value)}));
            }
            if !extra.is_empty() {
                view.insert("extra".into(), Value::Object(extra));
            }
            if field(row, "content_kind") == Some("terminal")
                && agent_session(row).is_none()
                && let Some((_, binding)) =
                    field(row, "content_id").and_then(|id| terminal_agents.get(id))
            {
                view.insert("agent".into(), binding.clone());
            }
            let view = Value::Object(view);
            if !session.is_empty() && agent_session(&view) == Some(session) {
                resident = Some(ws);
            }
            tabs.push(view);
        }
        let mut params = Map::new();
        params.insert("tabs".into(), Value::Array(tabs));
        if let Some(link) = tab {
            params.insert("link".into(), json!(link));
        } else {
            // Chats can move while their shell still has the original workspace key.
            let named =
                workspace.or(resident).or(current).ok_or_else(|| AppError::usage(NO_WORKSPACE))?;
            let id = workspace_id(named).map_err(AppError::usage)?;
            // App workspace links can name the model key as ws_<hex>, while
            // the session daemon has its own public workspace ID for that key.
            let bare = id.strip_prefix("ws_").unwrap_or(id).replace('-', "");
            let ws = self
                .workspaces
                .iter()
                .filter_map(|w| field(w, "id"))
                .find(|&public| public == id)
                .or_else(|| {
                    keys.iter().find_map(|(&public, &key)| {
                        key.replace('-', "").eq_ignore_ascii_case(&bare).then_some(public)
                    })
                })
                .unwrap_or(id);
            params.insert("workspace".into(), json!(ws));
            if let Some(key) = keys.get(ws) {
                params.insert("workspace_key".into(), json!(key));
            }
        }
        Ok(Value::Object(params))
    }
}

/// The CLI uses its environment for `current`. A tool call also knows its own chat id.
pub(crate) async fn params_for_session(
    workspace: Option<&str>,
    tab: Option<&str>,
    session: &str,
) -> Result<Value> {
    if tab.is_some() && workspace.is_some() {
        return Err(AppError::usage("choose either workspace or tab").into());
    }
    let tab = tab.map(tab_id).transpose().map_err(AppError::usage)?;
    let workspace = workspace
        .filter(|w| *w != "current")
        .map(workspace_id)
        .transpose()
        .map_err(AppError::usage)?;
    let current = crate::tool_env::var("CMUX_WORKSPACE_ID").filter(|id| !id.is_empty());
    if workspace.is_none() && tab.is_none() && session.is_empty() && current.is_none() {
        return Err(AppError::usage(NO_WORKSPACE).into());
    }
    snapshot().await?.request(workspace, tab, session, current.as_deref())
}

/// Keep the links on the same line as their agent even when a title spans several lines.
pub(crate) fn text(answer: &Value) -> String {
    let mut out = String::new();
    for row in answer.get("sessions").and_then(Value::as_array).into_iter().flatten() {
        let name = match (field(row, "session"), field(row, "name")) {
            (Some(session), name) => name.unwrap_or(session).to_owned(),
            (None, Some(name)) => format!("{name} (empty tab)"),
            (None, None) => "(empty tab)".to_owned(),
        };
        let host = field(row, "host_name").or_else(|| field(row, "host")).unwrap_or("-");
        let value = |key| field(row, key).unwrap_or("-");
        let mut line = vec![name, value("harness").into()];
        for (key, label) in [("model", "model"), ("lane_state", "lane"), ("failure", "failure")] {
            if let Some(v) = field(row, key) {
                line.push(format!("{label}={v}"));
            }
        }
        if row["failed_turn_at"].is_u64() && field(row, "lane_state") != Some("failed") {
            line.push("last_turn=failed".into());
        }
        if let Some(reset) = row
            .get("resets_at")
            .and_then(Value::as_i64)
            .and_then(chrono::DateTime::from_timestamp_millis)
        {
            line.push(format!(
                "resets_at={}",
                reset.to_rfc3339_opts(chrono::SecondsFormat::Secs, true)
            ));
        }
        if let Some(status) = field(row, "status") {
            line.push(format!("agent={status}"));
        }
        line.extend(
            [host, value("state"), value("title"), value("agent_link"), value("tab_link")]
                .map(str::to_owned),
        );
        if let Some(session) = field(row, "session").filter(|_| field(row, "name").is_some()) {
            line.push(format!("session={session}"));
        }
        if let Some(id) = field(row, "acp_session") {
            line.push(format!("acp_session={id}"));
        }
        out.push_str(&line.join("  ").replace(char::is_control, " "));
        out.push('\n');
    }
    if out.is_empty() || answer.get("skipped_missing_details").is_some() {
        out.push_str(field(answer, "message").unwrap_or("No agents in this workspace."));
        out.push('\n');
    }
    out
}

pub async fn run(args: WhoArgs, json_out: bool) -> Result<()> {
    let params = params_for_session(args.workspace.as_deref(), args.tab.as_deref(), "").await?;
    let client = crate::daemon::connect(true).await?;
    let mut answer = client.request(method::MUX_WORKSPACE_ROSTER, params).await?;
    args.filter(&mut answer);
    if json_out {
        crate::output::print_json(&answer);
    } else {
        print!("{}", text(&answer));
    }
    Ok(())
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "who_tests.rs"]
mod workspace_roster_tests;
