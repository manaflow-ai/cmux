use std::fmt;

use serde_json::{Value, json};

#[cfg(feature = "engine")]
use crate::desktop::DesktopError;
use crate::policy::OriginKind;
#[cfg(feature = "engine")]
use crate::policy::{Refusal, TargetApp};

/// Who is calling.
#[derive(Clone)]
pub struct CallContext {
    /// The agent session key (stable across reconnects and worker restarts).
    pub session: String,
    /// Shown to the person: "Claude in cmux-tui", "Codex".
    pub label: String,
    /// Set by the bridge per MCP request; a retry reuses it.
    pub call_id: Option<String>,
    pub origin: OriginKind,
    /// The agent cursor's tag: the agent's `cursor_tag`, else its cmux workspace name; None
    /// shows none (`computerUse.cursorTag` decides when it shows).
    pub tag: Option<String>,
    pub scope: Option<crate::wire::TargetScope>,
}

// Caller-provided strings and target identifiers belong to the request,
// not to routine diagnostic logs.
impl fmt::Debug for CallContext {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let origin = match &self.origin {
            OriginKind::Local => "local",
            OriginKind::Remote { .. } => "remote",
        };
        f.debug_struct("CallContext")
            .field("origin", &origin)
            .field("has_call_id", &self.call_id.is_some())
            .field("scoped", &self.scope.is_some())
            .finish_non_exhaustive()
    }
}

/// The `_meta` key of an MCP text block that holds a look's outline, and
/// where in the result's JSON it was (`tree` or `state.tree`).
pub const OUTLINE_META: &str = "cmux/outline";

/// A tool's result.
#[derive(Clone, PartialEq)]
pub struct ToolOutput {
    pub is_error: bool,
    /// A refusal or failure code (`app_denied`, `person_in_control`, ...).
    pub code: Option<String>,
    pub body: Value,
    pub png_base64: Option<String>,
}

// The result may contain screenshots, accessibility text, or recording
// data. Debug is intentionally independent of the full result encodings.
impl fmt::Debug for ToolOutput {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ToolOutput")
            .field("is_error", &self.is_error)
            .field("has_code", &self.code.is_some())
            .field("has_image", &self.png_base64.is_some())
            .finish_non_exhaustive()
    }
}

impl ToolOutput {
    pub fn ok(body: Value) -> Self {
        Self { is_error: false, code: None, body, png_base64: None }
    }
    pub fn error(code: &str, message: impl Into<String>) -> Self {
        let message = message.into();
        Self {
            is_error: true,
            code: Some(code.to_string()),
            body: json!({"error": message, "code": code}),
            png_base64: None,
        }
    }
    #[cfg(feature = "engine")]
    pub(crate) fn refused(refusal: &Refusal, app: Option<&TargetApp>) -> Self {
        Self::error(refusal.code(), refusal.message(app))
    }
    #[cfg(feature = "engine")]
    pub(crate) fn desktop(e: &DesktopError) -> Self {
        Self::error(e.code(), e.to_string())
    }

    /// The MCP `tools/call` result. An outline (`tree`, or the state's
    /// `tree`) goes as its own text block after the JSON, as plain lines:
    /// quoted inside JSON every line break and quote would be escaped.
    pub fn to_mcp(&self) -> Value {
        let mut texts = Vec::new();
        let body = project_mcp_body(&self.body, "tree", &mut texts);
        let mut content = vec![json!({"type": "text", "text": body.to_string()})];
        // `_meta` says where the text came from, so a script gets it back in place.
        for (from, t) in texts {
            content.push(json!({"type": "text", "text": t, "_meta": {OUTLINE_META: from}}));
        }
        if let Some(png) = &self.png_base64 {
            content.push(json!({"type": "image", "data": png, "mimeType": "image/png"}));
        }
        json!({"content": content, "isError": self.is_error})
    }

    pub fn to_json(&self) -> Value {
        json!({"is_error": self.is_error, "code": self.code, "body": self.body, "png": self.png_base64})
    }

    pub fn from_json(v: &Value) -> Option<Self> {
        Some(Self {
            is_error: v.get("is_error")?.as_bool()?,
            code: v.get("code").and_then(Value::as_str).map(str::to_string),
            body: v.get("body")?.clone(),
            png_base64: v.get("png").and_then(Value::as_str).map(str::to_string),
        })
    }
}

/// Clone only the JSON fields that reach the MCP client. In particular,
/// a potentially wide accessibility root is kept for direct callers but
/// never copied when its outline replaces it. Preserve the two outline
/// positions, their ordering, and the behavior for non-string tree fields.
fn project_mcp_body<'a>(
    body: &'a Value,
    place: &'static str,
    texts: &mut Vec<(&'static str, &'a str)>,
) -> Value {
    let Some(fields) = body.as_object() else { return body.clone() };
    let outline = fields.get("tree").and_then(Value::as_str);
    if let Some(text) = outline {
        texts.push((place, text));
    }
    Value::Object(
        fields
            .iter()
            .filter_map(|(key, value)| {
                if key == "tree"
                    || (outline.is_some() && matches!(key.as_str(), "root" | "frames_in"))
                {
                    return None;
                }
                let value = if place == "tree" && key == "state" {
                    project_mcp_body(value, "state.tree", texts)
                } else {
                    value.clone()
                };
                Some((key.clone(), value))
            })
            .collect(),
    )
}

#[cfg(test)]
#[path = "engine_types_tests.rs"]
mod tests;

/// The tools a `batch` may run (and `wait_for`, which only a batch has).
pub(crate) const BATCHABLE: &[&str] =
    &["click", "type_text", "press_key", "scroll", "drag", "set_value", "perform_action", "wait"];

/// Most characters of an agent label shown to the person.
pub const LABEL_MAX_CHARS: usize = 60;

/// An agent label fit to show the person: no control characters, one line,
/// at most [`LABEL_MAX_CHARS`] characters, never empty.
pub fn safe_label(label: &str) -> String {
    let mut out = String::new();
    let mut space = false;
    for c in label.chars() {
        if c.is_control() || c.is_whitespace() {
            space = !out.is_empty();
            continue;
        }
        if space {
            out.push(' ');
            space = false;
        }
        out.push(c);
    }
    let mut out: String = out.chars().take(LABEL_MAX_CHARS).collect();
    if label.chars().filter(|c| !c.is_control()).count() > LABEL_MAX_CHARS {
        out.pop();
        out.push('\u{2026}');
    }
    if out.is_empty() { "Agent".into() } else { out }
}

/// Inserts `key = value` into a JSON object (a `Null` target becomes an empty object first),
/// without panicking on any other value: a non-object is left as it is.
pub(crate) fn set_key(target: &mut Value, key: &str, value: Value) {
    if target.is_null() {
        *target = Value::Object(serde_json::Map::new());
    }
    if let Value::Object(map) = target {
        map.insert(key.to_string(), value);
    }
}
