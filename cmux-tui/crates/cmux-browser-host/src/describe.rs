//! `browser.describe`: what this browser host serves, in the shape of the
//! mux daemon's `describe-api` section (hq RFD versioned-method-registry):
//! its catalog version range, the methods it answers, and the registry's
//! digest and counts for `spec/browser-host-operations.json`. A peer of
//! another build reads it before calling; an older host answers
//! `unsupported_method`. Built once per process.

use std::sync::OnceLock;

use serde_json::{Value, json};

/// This surface's `id` in cmux-tui/spec/api-registry.json.
pub const SURFACE: &str = "browser-host";

/// Every method [`crate::host::Host::dispatch`] answers. The catalog lists the
/// agent-facing ones (MCP tools); the rest are the app's and the CLI's.
pub const METHODS: &[&str] = &[
    "browser.cookieBackups.list",
    "browser.cookieBackups.purge",
    "browser.describe",
    "browser.repl.close",
    "browser.repl.eval",
    "browser.repl.guide",
    "browser.repl.leases",
    "browser.repl.list",
    "browser.repl.open",
    "browser.repl.reset",
];

static API_REGISTRY: &str = include_str!("../../../spec/api-registry.json");
static CATALOG: &str = include_str!("../../../spec/browser-host-operations.json");

fn build() -> Value {
    let registry: Value = serde_json::from_str(API_REGISTRY).unwrap_or(Value::Null);
    let catalog: Value = serde_json::from_str(CATALOG).unwrap_or(Value::Null);
    let row = registry["surfaces"]
        .as_array()
        .and_then(|rows| rows.iter().find(|row| row["id"] == SURFACE))
        .cloned()
        .unwrap_or(Value::Null);
    let version = catalog["schema_version"].clone();
    json!({
        "registry": registry["registry"],
        "surfaces": [{
            "id": SURFACE,
            "protocol": "browser-host",
            "version": version,
            "min_version": version,
            "crate_version": env!("CARGO_PKG_VERSION"),
            "capabilities": METHODS,
            "digest": row["digest"],
            "counts": row["counts"],
        }],
    })
}

/// The `browser.describe` reply.
pub fn describe() -> Value {
    static REPLY: OnceLock<Value> = OnceLock::new();
    REPLY.get_or_init(build).clone()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn describe_answers_the_registry_row_and_every_catalog_operation() {
        let reply = describe();
        assert_eq!(reply["registry"], "cmux.api-registry/1");
        let surface = &reply["surfaces"][0];
        assert_eq!(surface["id"], SURFACE);
        assert!(surface["digest"].as_str().is_some_and(|d| d.starts_with("fnv1a64:")), "{reply}");
        assert_eq!(surface["version"], 1);
        assert_eq!(surface["min_version"], 1);
        let catalog: Value = serde_json::from_str(CATALOG).unwrap();
        for op in catalog["operations"].as_object().unwrap().keys() {
            assert!(METHODS.contains(&op.as_str()), "{op} is in the catalog but not in METHODS");
        }
        let mut sorted = METHODS.to_vec();
        sorted.sort_unstable();
        assert_eq!(sorted, METHODS, "keep METHODS sorted");
    }
}
