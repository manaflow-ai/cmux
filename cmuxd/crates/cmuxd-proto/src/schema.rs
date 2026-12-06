use crate::wire::PROTOCOL_VERSION;
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Machine-readable descriptor for a single RPC method.
///
/// Exported dynamically via `methods.list` for runtime CLI help, shell completions,
/// and Swift/TypeScript bindings (eliminating fragile regex source scraping).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MethodSpec {
    pub name: String,
    pub group: String,
    pub summary: String,
    pub params_schema: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result_schema: Option<Value>,
}

impl MethodSpec {
    pub fn new(
        name: impl Into<String>,
        group: impl Into<String>,
        summary: impl Into<String>,
        params_schema: Value,
    ) -> Self {
        Self {
            name: name.into(),
            group: group.into(),
            summary: summary.into(),
            params_schema,
            result_schema: None,
        }
    }

    pub fn with_result_schema(mut self, schema: Value) -> Self {
        self.result_schema = Some(schema);
        self
    }
}

/// Complete sorted protocol catalog exported by `cmuxd`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ProtocolCatalog {
    pub protocol_version: u32,
    pub daemon: String,
    pub methods: Vec<MethodSpec>,
}

impl ProtocolCatalog {
    pub fn new(mut methods: Vec<MethodSpec>) -> Self {
        methods.sort_by(|a, b| a.name.cmp(&b.name));
        Self {
            protocol_version: PROTOCOL_VERSION,
            daemon: "cmuxd-v2".to_string(),
            methods,
        }
    }

    pub fn to_pretty_json(&self) -> Result<String, serde_json::Error> {
        serde_json::to_string_pretty(self)
    }
}
