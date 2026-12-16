//! An adopted or replayed Claude Code chat keeps its subagents (Leo, 2026-12-14: "still cant see
//! subagent transcripts.............").
//!
//! A live chat turns each Agent call into a subagent (`claude_stdio`'s `spawn_subagent`): a
//! `subagent_spawned` before the call, then a `subagent_state_update` when it ends, which the
//! pane draws as the subagent line, tray and card. Adopting reads the chat's past from its
//! transcript (`adopt_replay.rs`), which held the Agent calls as plain tool calls only: the chat
//! showed "Worked for 17s" and no subagent at all.
//!
//! Here each past Agent call gets the same records. Whether it ended comes from its result (a
//! foreground agent's result is its end; a background one's is only its launch) and from the
//! `agent-<agentId>.meta.json` Claude Code writes beside each subagent's transcript under
//! `<session>/subagents/`, whose `toolUseId` names its Agent call and `finished` says it ended.
//! That file's `<agentId>` is the id `_acpmux/subagent_transcript` opens the subagent's own
//! transcript by (the `agentId` in the launch's `toolUseResult` is another id), so the end carries
//! it as its `agentId`.

use std::collections::HashMap;
use std::io::Read as _;
use std::path::Path;

use cmux_json::JsonSet as _;
use serde_json::{Value, json};

use crate::adopt_tools::PastTool;

/// At most this many entries of a `subagents` folder are looked at, and this much of one
/// `meta.json` read: a folder of a long chat stays cheap to list.
const MAX_ENTRIES: usize = 20_000;
const MAX_META_BYTES: u64 = 64 << 10;
/// As much of a failed agent's error as a live end keeps (`claude_stdio`'s `MAX_FAILURE_CHARS`).
const MAX_ERROR_CHARS: usize = 600;

/// What one subagent's `agent-<agentId>.meta.json` says.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AgentFile {
    /// The `<agentId>` of its file name: what its transcript is read by.
    pub agent_id: String,
    pub finished: Option<bool>,
    pub agent_type: Option<String>,
    pub description: Option<String>,
}

/// A chat's subagent files, by the Agent call (`toolUseId`) that started each.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AgentFiles(HashMap<String, AgentFile>);

impl AgentFiles {
    /// The subagent files beside the Claude Code transcript `file` (`<dir>/<session>.jsonl` keeps
    /// them under `<dir>/<session>/subagents`); none when there are none or they are unreadable.
    pub fn beside(file: &Path) -> Self {
        let Some(stem) = file.file_stem() else { return Self::default() };
        let dir = file.with_file_name(stem).join("subagents");
        let Ok(entries) = std::fs::read_dir(&dir) else { return Self::default() };
        let mut files = HashMap::new();
        for entry in entries.take(MAX_ENTRIES).flatten() {
            let name = entry.file_name();
            let Some(agent) = name
                .to_str()
                .and_then(|n| n.strip_prefix("agent-"))
                .and_then(|n| n.strip_suffix(".meta.json"))
                .filter(|id| crate::adopt::is_bare_id(id))
            else {
                continue;
            };
            if let Some((tool, file)) = read_meta(&entry.path(), agent) {
                files.insert(tool, file);
            }
        }
        Self(files)
    }

    /// The file of the subagent Agent call `tool` started.
    pub fn get(&self, tool: &str) -> Option<&AgentFile> {
        self.0.get(tool)
    }

    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    #[cfg(test)]
    #[allow(dead_code)]
    pub(crate) fn of(files: impl IntoIterator<Item = (String, AgentFile)>) -> Self {
        Self(files.into_iter().collect())
    }
}

fn read_meta(path: &Path, agent: &str) -> Option<(String, AgentFile)> {
    let mut text = Vec::new();
    std::fs::File::open(path).ok()?.take(MAX_META_BYTES).read_to_end(&mut text).ok()?;
    let meta: Value = serde_json::from_slice(&text).ok()?;
    let s = |k: &str| meta.get(k).and_then(Value::as_str).filter(|v| !v.is_empty());
    let tool = s("toolUseId")?.to_owned();
    Some((
        tool,
        AgentFile {
            agent_id: agent.to_owned(),
            finished: meta.get("finished").and_then(Value::as_bool),
            agent_type: s("agentType").map(str::to_owned),
            description: s("description").map(str::to_owned),
        },
    ))
}

/// The subagent records a past Agent call shows as, as a live turn sends them: the
/// `subagent_spawned` that goes before its `tool_call`, and what goes after its settling
/// `tool_call_update` (its end, or, for a background agent still running, its `agentId`). None
/// for any other call. `chat` is the acpmux session the subagent is under: a subagent is
/// `<chat>/<toolUseId>`, as live (`claude_stdio`'s `line_session`).
pub fn records(tool: &PastTool, chat: &str, files: &AgentFiles) -> Option<(Value, Option<Value>)> {
    let name = tool.call.pointer("/_meta/claude/tool").and_then(Value::as_str)?;
    if !matches!(name, "Agent" | "Task") {
        return None;
    }
    let input = tool.call.get("rawInput").unwrap_or(&Value::Null);
    let file = files.get(&tool.id);
    let child = format!("{chat}/{}", tool.id);
    let s = |k: &str| input.get(k).and_then(Value::as_str).filter(|v| !v.is_empty());
    let task = s("description")
        .or(file.and_then(|f| f.description.as_deref()))
        .or(s("name"))
        .or(s("subagent_type"))
        .unwrap_or("Agent");
    let kind = s("subagent_type").or(file.and_then(|f| f.agent_type.as_deref()));
    let background = input.get("run_in_background") == Some(&Value::Bool(true));
    let mut spawned = json!({
        "sessionUpdate": "subagent_spawned",
        "subagentSessionId": child,
        "name": s("name").unwrap_or(task),
        "task": task,
        "prompt": input.get("prompt"),
        "capabilities": {},
        "_meta": {"claude": {"subagentType": kind, "toolUseId": tool.id}},
    });
    if let Some(model) = s("model").filter(|m| *m != "inherit") {
        spawned.set("model", json!(model));
    }
    if background {
        spawned.set("background", json!(true));
    }
    // A call whose result came: a result's content always comes with it (`claude_tool_results`).
    let settled = tool.done.get("content").is_some();
    let failed = settled && tool.done.get("status").and_then(Value::as_str) == Some("failed");
    let finished = file.and_then(|f| f.finished) == Some(true);
    let state = if failed {
        Some("failed")
    } else if finished || (settled && !background) {
        Some("completed")
    } else if background && settled {
        // Launched, and its file does not say it ended: it may run on.
        None
    } else {
        // A foreground agent with no result: its turn was cut off, which stops it.
        Some("cancelled")
    };
    let agent = file.map(|f| f.agent_id.as_str());
    let after = match state {
        Some(state) => {
            let mut end = json!({
                "sessionUpdate": "subagent_state_update",
                "subagentSessionId": child,
                "state": state,
            });
            if let Some(agent) = agent {
                end.set("agentId", json!(agent));
            }
            if state == "failed" {
                let error = tool.done.pointer("/content/0/content/text").and_then(Value::as_str);
                if let Some(error) = error.filter(|e| !e.is_empty()) {
                    end.set(
                        "error",
                        json!(error.chars().take(MAX_ERROR_CHARS).collect::<String>()),
                    );
                }
            }
            Some(end)
        }
        None => agent.map(|agent| {
            json!({
                "sessionUpdate": "subagent_progress",
                "subagentSessionId": child,
                "background": true,
                "agentId": agent,
            })
        }),
    };
    Some((spawned, after))
}

#[cfg(test)]
#[path = "adopt_subagents_fixture.rs"]
pub(crate) mod fixture;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "adopt_subagents_tests.rs"]
mod tests;
