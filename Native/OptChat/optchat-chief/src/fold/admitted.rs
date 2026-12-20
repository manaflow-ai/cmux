//! Prompt and task identities across Claude foreground handoffs.
use super::AcpmuxEvent;
use serde_json::Value;
use std::collections::BTreeMap;

#[derive(Clone, Debug, Default, PartialEq, serde::Serialize, serde::Deserialize)]
pub(crate) struct AgentTasks(BTreeMap<String, Option<(String, u64)>>);

impl AgentTasks {
    pub(crate) fn may_be_agent(event: &AcpmuxEvent) -> bool {
        event.dir == "in"
            && matches!(
                event.kind.as_str(),
                "claude.system.task_started" | "claude.system.task_updated"
            )
            && event.msg.get("owned_by_subagent").and_then(Value::as_bool) != Some(true)
            && event
                .msg
                .get("task_type")
                .and_then(Value::as_str)
                .is_none_or(|kind| kind == "local_agent")
    }

    pub(crate) fn moved(&mut self, event: &AcpmuxEvent) -> Option<(String, u64)> {
        if !Self::may_be_agent(event) {
            return None;
        }
        let text = |name: &str| {
            event
                .msg
                .get(name)
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
        };
        let tool = text("tool_use_id");
        let task = text("task_id");
        let moved = if event.kind == "claude.system.task_started" {
            event.msg.get("is_backgrounded")
        } else {
            event
                .msg
                .get("patch")
                .and_then(|patch| patch.get("is_backgrounded"))
        };
        if let (Some(id), Some(tool)) = (task, tool) {
            self.0
                .entry(id.to_owned())
                .and_modify(|binding| {
                    if binding.as_ref().is_some_and(|(old, _)| old != tool) {
                        *binding = None;
                    }
                })
                .or_insert_with(|| Some((tool.to_owned(), event.seq)));
        }
        if moved.and_then(Value::as_bool) != Some(true) {
            return None;
        }
        if let Some(binding) = task.and_then(|id| self.0.get(id)).and_then(Option::as_ref) {
            return Some(binding.clone());
        }
        tool.map(|t| (t.to_owned(), event.seq))
    }
}

/// The latest ordinary prompt owns only its own contiguous continuation.
/// A later turn may have the same text or an unrelated carried marker.
#[derive(Debug, Clone, Default, PartialEq, serde::Serialize, serde::Deserialize)]
pub(crate) struct PromptScope {
    pub root: Option<u64>,
    #[serde(default)]
    original: Option<String>,
    turn: Option<String>,
    #[serde(default)]
    pub prompt: Option<String>,
    /// The handoff can be durable before the successor starts.
    #[serde(default)]
    pub carrying_to: Option<String>,
    pub closed: bool,
}

/// A physical Claude carry can be another client's prompt. Bind Chief's
/// own corrections to the original optchat ID and stamped turn key.
pub(crate) fn carried_by(original: &str, target: &str) -> bool {
    let Some((stamp, id)) = target
        .strip_prefix("optchat-steer:turn:")
        .and_then(|tail| tail.strip_prefix(original))
        .and_then(|tail| tail.strip_prefix(':'))
        .and_then(|tail| tail.split_once(':'))
    else {
        return false;
    };
    !stamp.is_empty() && stamp.bytes().all(|b| b.is_ascii_digit()) && id.parse::<u64>().is_ok()
}

impl PromptScope {
    pub(crate) fn observe(&mut self, event: &AcpmuxEvent) -> bool {
        if !event.valid || event.dir != "mux" {
            return false;
        }
        match event.kind.as_str() {
            "turn_started" => {
                let from = event
                    .msg
                    .get("carried")
                    .and_then(|c| c.get("fromTurnId"))
                    .and_then(Value::as_str);
                let id = event.msg.get("promptId").and_then(Value::as_str);
                let carried = from.is_some()
                    && self.turn.as_deref() == from
                    && self
                        .original
                        .as_deref()
                        .zip(id)
                        .is_some_and(|(original, prompt)| carried_by(original, prompt));
                if !carried {
                    self.root = Some(event.seq);
                    self.original = id.map(str::to_owned);
                }
                self.prompt = event
                    .msg
                    .get("promptId")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned);
                self.turn = event
                    .msg
                    .get("turnId")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned);
                self.carrying_to = None;
                self.closed = false;
                !carried
            }
            "turn_result"
                if self.turn.is_some()
                    && self.turn.as_deref() == event.msg.get("turnId").and_then(Value::as_str) =>
            {
                self.carrying_to = event
                    .msg
                    .get("carriedTo")
                    .and_then(|c| c.get("promptId"))
                    .and_then(Value::as_str)
                    .filter(|p| !p.is_empty())
                    .map(str::to_owned);
                false
            }
            "turn_end" | "turn_error" => {
                self.closed = true;
                false
            }
            _ => false,
        }
    }
}
