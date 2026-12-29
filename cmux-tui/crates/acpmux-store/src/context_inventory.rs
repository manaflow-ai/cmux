use serde::{Deserialize, Serialize};

use crate::store::SharedText;

/// A token count plus its origin. `text` is absent when the harness did not expose
/// the underlying bytes (for example Claude's built-in system prompt).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ContextPart {
    pub id: String,
    pub source: String,
    pub label: String,
    pub tokens: u64,
    pub included: bool,
    pub editable: bool,
    /// `measured` comes from the harness, `estimated` is derived by cmux, and
    /// `unavailable` means the provider did not expose this part.
    pub measurement: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_bytes: Option<u64>,
    /// Delivery channel, when known. Describing a source never injects it again.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub channel: Option<String>,
    /// One copy for every chat that captured the same text (guidance, rules, a preset's prompt).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<SharedText>,
}
