//! `usage_insights` tool (stubbed after acpmux usage_insights removal).

use serde_json::{Map, Value, json};

use super::{envelope, tool_error};

pub(super) const NAME: &str = "usage_insights";

pub(super) fn descriptor() -> Value {
    json!({
        "name": NAME,
        "title": "Analyze where agent tokens went",
        "description": "Efficiency insights (unavailable in this build).",
        "inputSchema": {"type": "object", "properties": {}},
        "annotations": {"readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false},
    })
}

pub(super) fn call(name: &str, _arguments: &Map<String, Value>) -> Option<Value> {
    if name != NAME {
        return None;
    }
    Some(tool_error(envelope(
        json!({"code": "usage_insights.unavailable", "message": "usage insights are not available in this build"}),
        "not_run",
        None,
    )))
}
