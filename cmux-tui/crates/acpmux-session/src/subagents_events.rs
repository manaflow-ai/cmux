//! Turn an ACP update into the events recorded on the subagent tree.

use super::{RESULT_CHARS, SubagentTree, truncate_last_message};
use serde_json::{Value, json};

impl SubagentTree {
    pub(super) fn events(&mut self, update: &Value, owner: Option<&str>) -> Vec<Value> {
        let s = |v: &Value, k: &str| v.get(k).and_then(Value::as_str).map(str::to_owned);
        match update.get("sessionUpdate").and_then(Value::as_str) {
            Some("subagent_spawned") => {
                let Some(id) = s(update, "subagentSessionId") else { return vec![] };
                let Some(mut event) = self.spawn(&id, owner) else { return vec![] };
                for key in ["name", "task", "prompt"] {
                    if let Some(v) = s(update, key) {
                        event.insert(key.into(), json!(v));
                    }
                }
                for key in [
                    "model",
                    "effort",
                    "reasoningEffort",
                    "permissionMode",
                    "lastMessage",
                    "last_message",
                ] {
                    if let Some(v) = s(update, key) {
                        let key = if key == "reasoningEffort" {
                            "effort"
                        } else if key == "last_message" {
                            "lastMessage"
                        } else {
                            key
                        };
                        event.insert(
                            key.into(),
                            json!(if key == "lastMessage" { truncate_last_message(&v) } else { v }),
                        );
                    }
                }
                // The tool call that started it (Claude's Agent call), which a
                // client drawing the subagent can leave out.
                if let Some(call) = update.pointer("/_meta/claude/toolUseId") {
                    event.insert("toolCallId".into(), call.clone());
                }
                // The kind of agent it is (Claude's subagent_type: Explore,
                // general-purpose, a user agent), drawn beside its name.
                if let Some(kind) =
                    update.pointer("/_meta/claude/subagentType").and_then(Value::as_str)
                {
                    event.insert("kind".into(), json!(kind));
                }
                if update.get("background") == Some(&Value::Bool(true)) {
                    event.insert("background".into(), json!(true));
                }
                event.insert("state".into(), json!("running"));
                self.remember_label(&id, &event);
                self.note_spawned(&id);
                vec![Value::Object(event)]
            }
            Some("subagent_state_update") => {
                let Some(id) = s(update, "subagentSessionId") else { return vec![] };
                let state = s(update, "state").unwrap_or_else(|| "completed".into());
                let Some(mut event) = self.spawn(&id, owner) else { return vec![] };
                event.insert("state".into(), json!(state));
                if let Some(reason) = s(update, "reason") {
                    event.insert("reason".into(), json!(reason));
                }
                for key in ["agentId", "error", "model", "effort", "lastMessage"] {
                    if let Some(v) = s(update, key) {
                        event.insert(
                            key.into(),
                            json!(if key == "lastMessage" { truncate_last_message(&v) } else { v }),
                        );
                    }
                }
                if state == "completed"
                    && let Some(r) = s(update, "result")
                        .filter(|r| !r.is_empty() && r.chars().count() <= RESULT_CHARS)
                {
                    event.insert("result".into(), json!(r));
                }
                if let Some(tokens) = update.get("tokens").and_then(Value::as_u64) {
                    event.insert("tokens".into(), json!(tokens));
                }
                if let Some(msgs) = update.get("parentMessages").filter(|v| v.is_array()) {
                    event.insert("parentMessages".into(), msgs.clone());
                }
                for key in ["endedAt", "startedAt"] {
                    if let Some(at) = update.get(key).and_then(Value::as_u64) {
                        event.insert(key.into(), json!(at));
                    }
                }
                if update.get("recovered") == Some(&Value::Bool(true)) {
                    event.insert("recovered".into(), json!(true));
                }
                // A resumed agent runs in the background again (`claude_stdio`'s `running_again`).
                if update.get("background") == Some(&Value::Bool(true)) {
                    event.insert("background".into(), json!(true));
                }
                self.remember_label(&id, &event);
                self.label(&id, &mut event);
                vec![Value::Object(event)]
            }
            // A running subagent's or workflow's live numbers (claude_stdio/workflows.rs).
            Some("subagent_progress") => {
                let Some(id) = s(update, "subagentSessionId") else { return vec![] };
                let Some(mut event) = self.spawn(&id, owner) else { return vec![] };
                event.insert("state".into(), json!("running"));
                for key in [
                    "name",
                    "task",
                    "tokens",
                    "toolUses",
                    "elapsedMs",
                    "action",
                    "agents",
                    "runId",
                    "scriptPath",
                    "argsDigest",
                    "phases",
                    "workflowAgents",
                    "workflowAgentsFull",
                    "background",
                    "model",
                    "effort",
                    "reasoningEffort",
                    "lastMessage",
                    "last_message",
                    "agentId",
                    "parentMessages",
                ] {
                    if let Some(v) = update.get(key).filter(|v| !v.is_null()) {
                        let key = if key == "reasoningEffort" {
                            "effort"
                        } else if key == "last_message" {
                            "lastMessage"
                        } else {
                            key
                        };
                        let value = if key == "lastMessage" {
                            v.as_str()
                                .map(truncate_last_message)
                                .map(Value::String)
                                .unwrap_or_else(|| v.clone())
                        } else {
                            v.clone()
                        };
                        event.insert(key.into(), value);
                    }
                }
                self.remember_label(&id, &event);
                self.label(&id, &mut event);
                vec![Value::Object(event)]
            }
            Some("tool_call" | "tool_call_update") => match self
                .antigravity_subagent(update, owner)
                .or_else(|| self.antigravity_workflow(update, owner))
                .or_else(|| self.gemini_subagent(update, owner))
                .or_else(|| self.opencode_task(update, owner))
            {
                Some(events) => events,
                None => self.codex_legacy(update, owner),
            },
            _ => vec![],
        }
    }

    /// Codex without native subagent sessions: `spawnAgent` collaboration
    /// calls list their children and states; activity items name one child.
    /// Each child runs in its own thread and outlives the turn that spawned it
    /// (the model may end its turn without a `wait`), so every one is
    /// `background`: a client never ends it at its turn's end.
    fn codex_legacy(&mut self, update: &Value, owner: Option<&str>) -> Vec<Value> {
        let codex = update.pointer("/_meta/codex");
        if let Some(collab) = codex.and_then(|c| c.get("collaboration"))
            && collab.get("tool").and_then(Value::as_str) == Some("spawnAgent")
        {
            let sender = collab.get("senderThreadId").and_then(Value::as_str);
            let input = update.get("rawInput");
            let states = input.and_then(|i| i.get("agentsStates"));
            let task = input.and_then(|i| i.get("prompt")).and_then(Value::as_str);
            let ids = collab
                .get("receiverThreadIds")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            return ids
                .iter()
                .filter_map(Value::as_str)
                .filter_map(|id| {
                    let status = states
                        .and_then(|s| s.get(id))
                        .and_then(|s| s.get("status"))
                        .and_then(Value::as_str);
                    // A sender this tree knows (the root or a child) decides the parent. An unseen
                    // one decides nothing yet: the child keeps any parent it has, and moves under the
                    // sender once that sender's own spawn arrives (`resolve_pending`).
                    let resolved = sender.is_some_and(|sender| {
                        self.is_root(sender) || self.parents.contains_key(sender)
                    });
                    let (parent, authoritative) = match sender {
                        Some(sender) if resolved => (self.authoritative_parent(sender), true),
                        Some(_) => (None, false),
                        None => (owner.map(str::to_owned), false),
                    };
                    if let Some(sender) = sender {
                        self.remember_pending(sender, id);
                    }
                    let mut event = if authoritative {
                        self.spawn_authoritative(id, parent.as_deref())?
                    } else {
                        self.spawn_with_parent(id, parent.as_deref())?
                    };
                    self.note_spawned(id);
                    if let Some(task) = task {
                        event.insert("task".into(), json!(task));
                    }
                    for key in ["model", "effort", "reasoningEffort", "lastMessage", "last_message"]
                    {
                        if let Some(v) = update
                            .get(key)
                            .or_else(|| input.and_then(|i| i.get(key)))
                            .and_then(Value::as_str)
                        {
                            let key = if key == "reasoningEffort" {
                                "effort"
                            } else if key == "last_message" {
                                "lastMessage"
                            } else {
                                key
                            };
                            event.insert(
                                key.into(),
                                json!(if key == "lastMessage" {
                                    truncate_last_message(v)
                                } else {
                                    v.to_owned()
                                }),
                            );
                        }
                    }
                    if let Some(v) =
                        update.pointer("/_meta/codex/subagent/model").and_then(Value::as_str)
                    {
                        event.insert("model".into(), json!(v));
                    }
                    if let Some(v) =
                        update.pointer("/_meta/codex/subagent/effort").and_then(Value::as_str)
                    {
                        event.insert("effort".into(), json!(v));
                    }
                    if let Some(v) =
                        update.pointer("/_meta/codex/subagent/lastMessage").and_then(Value::as_str)
                    {
                        event.insert("lastMessage".into(), json!(truncate_last_message(v)));
                    }
                    if let Some(v) =
                        update.pointer("/_meta/codex/subagent/tokens").and_then(Value::as_u64)
                    {
                        event.insert("tokens".into(), json!(v));
                    }
                    event.insert("state".into(), json!(codex_state(status)));
                    event.insert("background".into(), json!(true));
                    if let Some(call) = update.get("toolCallId") {
                        event.insert("toolCallId".into(), call.clone());
                    }
                    Some(Value::Object(event))
                })
                .collect();
        }
        let Some(activity) = codex.and_then(|c| c.get("subagent")) else { return vec![] };
        let Some(id) = activity.get("threadId").and_then(Value::as_str) else { return vec![] };
        // The root's own id is occasionally echoed as a legacy activity item
        // while a direct child is active. Do not manufacture a root child.
        if self.is_root(id) {
            return vec![];
        }
        let name = activity
            .get("path")
            .and_then(Value::as_str)
            .and_then(|p| p.split('/').rfind(|part| !part.is_empty()))
            .map(str::to_owned);
        let state = match activity.get("activity").and_then(Value::as_str) {
            Some("completed") => "completed",
            Some("interrupted") => "cancelled",
            _ => "running",
        };
        let Some(mut event) = self.spawn(id, owner) else { return vec![] };
        if let Some(name) = name {
            event.insert("name".into(), json!(name));
        }
        for (from, to) in [
            ("model", "model"),
            ("effort", "effort"),
            ("reasoningEffort", "effort"),
            ("lastMessage", "lastMessage"),
            ("last_message", "lastMessage"),
        ] {
            if let Some(value) = activity.get(from).and_then(Value::as_str) {
                event.insert(
                    to.into(),
                    json!(if to == "lastMessage" {
                        truncate_last_message(value)
                    } else {
                        value.to_owned()
                    }),
                );
            }
        }
        if let Some(tokens) = activity.get("tokens").and_then(Value::as_u64) {
            event.insert("tokens".into(), json!(tokens));
        }
        event.insert("state".into(), json!(state));
        event.insert("background".into(), json!(true));
        vec![Value::Object(event)]
    }
}

/// A Codex agent status as a subagent state (codex-acp's `terminalStateOf`).
fn codex_state(status: Option<&str>) -> &'static str {
    match status {
        Some("completed") => "completed",
        Some("interrupted") => "cancelled",
        Some("errored" | "shutdown" | "notFound") => "failed",
        _ => "running",
    }
}
