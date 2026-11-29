//! What a permission request asks the person, read off it (moved out of `hub/mod.rs`).

use super::questions;
use serde_json::Value;

/// True when a permission request is an agent's question (`questions.rs`): what tells the
/// person about it says the agent asks, never that it needs a permission.
pub(crate) fn is_question(request: &Value) -> bool {
    questions::needs_person(request)
}
