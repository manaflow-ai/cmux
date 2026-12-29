use serde::{Deserialize, Serialize};

/// The session's state the rebuild rule reads and writes, kept on `SessionMeta`.
#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct CacheRebuildState {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last: Option<LastTurnCache>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub total_usd: Option<f64>,
}

impl CacheRebuildState {
    /// Nothing kept yet (the meta leaves the field out).
    pub fn is_empty(&self) -> bool {
        self.last.is_none() && self.total_usd.is_none()
    }
}

/// What the next turn's rebuild is measured against: the last turn's context and when it ended.
#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct LastTurnCache {
    pub context_tokens: u64,
    pub ended_ms: u64,
}
