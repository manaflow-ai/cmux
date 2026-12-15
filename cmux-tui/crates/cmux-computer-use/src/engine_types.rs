use std::fmt;

use serde_json::{Value, json};

use crate::desktop::DesktopError;
use crate::policy::{OriginKind, Refusal, TargetApp};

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
    pub(crate) fn refused(refusal: &Refusal, app: Option<&TargetApp>) -> Self {
        Self::error(refusal.code(), refusal.message(app))
    }
    pub(crate) fn desktop(e: &DesktopError) -> Self {
        Self::error(e.code(), e.to_string())
    }

    /// The MCP `tools/call` result. An outline (`tree`, or the state's
    /// `tree`) goes as its own text block after the JSON, as plain lines:
    /// quoted inside JSON every line break and quote would be escaped.
    pub fn to_mcp(&self) -> Value {
        let mut body = self.body.clone();
        let mut texts: Vec<(&str, String)> = Vec::new();
        // The outline replaces the JSON tree (kept for direct callers) in what
        // the model reads.
        let mut take = |o: Option<&mut serde_json::Map<String, Value>>, place: &'static str| {
            if let Some(o) = o
                && let Some(Value::String(t)) = o.remove("tree")
            {
                o.remove("root");
                o.remove("frames_in");
                texts.push((place, t));
            }
        };
        take(body.as_object_mut(), "tree");
        take(body.get_mut("state").and_then(Value::as_object_mut), "state.tree");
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

#[cfg(test)]
#[path = "engine_types_tests.rs"]
mod tests;
