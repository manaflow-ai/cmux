//! A space's default computer when it is not a session: `defaults.computer` of a profile
//! (Lawrence's decision D5 of plans/cmux-next/remote-spaces-DESIGN.md). Today the one kind is cmux Cloud
//! with an environment: each new workspace of the space gets a new machine booted from that
//! environment, so the space names no machine and no session. This Mac and an SSH host stay
//! `default_session_id`.
//!
//! Stored shape, one small tagged object:
//!
//! ```json
//! {"kind": "cloud", "environment": "<environment id>", "label": "<name when picked>"}
//! ```
//!
//! `label` is the environment's name when the person picked it, for the space's Computer row
//! with no Cloud read; the id decides. An unknown kind or field is refused, so a newer shape
//! never lands in a daemon that cannot read it.

use serde_json::Value;

/// Longest environment id, in bytes (a Cloud id is far shorter).
const MAX_ENVIRONMENT_BYTES: usize = 128;
/// Longest label, in bytes: an environment name (80 characters) with room for UTF-8.
const MAX_LABEL_BYTES: usize = 320;

/// Checks a profile's `defaults.computer`.
pub(crate) fn validate(value: &Value) -> anyhow::Result<()> {
    let object = value
        .as_object()
        .ok_or_else(|| anyhow::anyhow!("bad request: defaults.computer must be a JSON object"))?;
    for key in object.keys() {
        anyhow::ensure!(
            matches!(key.as_str(), "kind" | "environment" | "label"),
            "bad request: defaults.computer accepts only kind, environment and label"
        );
    }
    anyhow::ensure!(
        object.get("kind").and_then(Value::as_str) == Some("cloud"),
        "bad request: defaults.computer.kind must be \"cloud\""
    );
    let environment = object
        .get("environment")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow::anyhow!("bad request: defaults.computer.environment is required"))?;
    plain_text("environment", environment, MAX_ENVIRONMENT_BYTES)?;
    if let Some(label) = object.get("label").filter(|label| !label.is_null()) {
        let label = label.as_str().ok_or_else(|| {
            anyhow::anyhow!("bad request: defaults.computer.label must be a string")
        })?;
        plain_text("label", label, MAX_LABEL_BYTES)?;
    }
    Ok(())
}

fn plain_text(field: &str, text: &str, max: usize) -> anyhow::Result<()> {
    anyhow::ensure!(
        !text.is_empty() && text.len() <= max && !text.chars().any(char::is_control),
        "bad request: defaults.computer.{field} must be 1-{max} bytes without control characters"
    );
    Ok(())
}
