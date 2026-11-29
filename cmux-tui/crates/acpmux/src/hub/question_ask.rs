//! What a permission request asks the person, read off it (moved out of `hub/mod.rs`).

use super::questions;
use serde_json::Value;

/// True when a permission request is an agent's question (`questions.rs`): what tells the
/// person about it says the agent asks, never that it needs a permission.
pub(crate) fn is_question(request: &Value) -> bool {
    questions::needs_person(request)
}

/// The first prompt of an agent's question: the normalized copy, else Claude Code's own input.
pub(crate) fn question_prompt(request: &Value) -> Option<&str> {
    questions::question(request)
        .and_then(|q| q.pointer("/items/0/prompt"))
        .or_else(|| request.pointer("/toolCall/rawInput/questions/0/question"))
        .and_then(Value::as_str)
        .filter(|p| !p.is_empty())
}
