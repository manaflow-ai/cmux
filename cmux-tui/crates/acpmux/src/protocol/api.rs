//! The versioned `cmux.api/1` registry served by acpmux.
//!
//! The protocol IR is the source of truth for this surface. These replies
//! only add the common envelope and stable surface metadata, so a daemon
//! cannot advertise a method that its dispatcher and committed IR do not
//! already know.

use std::fmt::Write as _;
use std::sync::OnceLock;

use serde_json::{Value, json};

/// The envelope shared by every daemon's registry response.
pub(crate) const API_ENVELOPE: &str = "cmux.api/1";
/// Capability advertised by the list and text operations.
pub(crate) const API_LIST_CAPABILITY: &str = "api-list-v1";
/// Capability advertised by the surface metadata operation.
pub(crate) const API_DESCRIBE_CAPABILITY: &str = "api-describe-v1";

const API_REGISTRY: &str = include_str!("../../../../spec/api-registry.json");
const SURFACE_ID: &str = "acpmux";
const SURFACE_PROTOCOL: &str = "ACP JSON-RPC";

fn registry() -> Value {
    serde_json::from_str(API_REGISTRY).unwrap_or(Value::Null)
}

fn registry_row() -> (Value, Value) {
    let registry = registry();
    registry
        .get("surfaces")
        .and_then(Value::as_array)
        .and_then(|rows| {
            rows.iter().find(|row| row.get("id").and_then(Value::as_str) == Some(SURFACE_ID))
        })
        .map_or((Value::Null, Value::Null), |row| {
            (
                row.get("digest").cloned().unwrap_or(Value::Null),
                row.get("counts").cloned().unwrap_or(Value::Null),
            )
        })
}

fn method_rows(ir: &Value) -> Vec<Value> {
    let mut methods: Vec<Value> = ir
        .get("methods")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .map(|method| {
            let mut row = serde_json::Map::new();
            for key in ["name", "kind", "acp"] {
                if let Some(value) = method.get(key) {
                    row.insert(key.to_owned(), value.clone());
                }
            }
            Value::Object(row)
        })
        .collect();
    methods.sort_by(|left, right| left["name"].as_str().cmp(&right["name"].as_str()));
    methods
}

fn surface(methods: Option<Vec<Value>>) -> Value {
    let (digest, counts) = registry_row();
    let capabilities = json!([API_DESCRIBE_CAPABILITY, API_LIST_CAPABILITY]);
    let mut surface = json!({
        "id": SURFACE_ID,
        "protocol": SURFACE_PROTOCOL,
        "version": crate::protocol::IR_VERSION,
        "min_version": crate::protocol::IR_VERSION,
        "capabilities": capabilities,
        "digest": digest,
        "counts": counts,
    });
    if let Some(methods) = methods {
        surface["methods"] = Value::Array(methods);
    }
    surface
}

fn describe_value() -> Value {
    let registry = registry();
    json!({
        "registry": registry.get("registry").cloned().unwrap_or(Value::Null),
        "surfaces": [surface(None)],
    })
}

/// Surface versions, capabilities, digest, and counts. The answer is built
/// once because the protocol IR and registry are immutable for a process.
pub(crate) fn describe() -> Value {
    static REPLY: OnceLock<Value> = OnceLock::new();
    REPLY.get_or_init(describe_value).clone()
}

/// Every method name and kind, plus the metadata from `describe-api`.
pub(crate) fn list() -> Value {
    static REPLY: OnceLock<Value> = OnceLock::new();
    REPLY
        .get_or_init(|| {
            let mut reply = describe_value();
            reply["envelope"] = json!(API_ENVELOPE);
            reply["surfaces"][0] = surface(Some(method_rows(&crate::protocol::ir())));
            reply
        })
        .clone()
}

fn llms_text(list: &Value) -> String {
    let mut text = String::new();
    let _ = writeln!(
        text,
        "# acpmux API ({API_ENVELOPE})\n\n\
         This daemon serves ACP JSON-RPC methods listed below. `api-list` returns the same names\n\
         as JSON and `describe-api` returns the version, capabilities, digest, and counts."
    );
    let surface = &list["surfaces"][0];
    let _ = writeln!(
        text,
        "\n## {} (version {}, digest {})\n",
        surface["id"].as_str().unwrap_or(SURFACE_ID),
        surface["version"],
        surface["digest"].as_str().unwrap_or("unknown")
    );
    for method in surface["methods"].as_array().into_iter().flatten() {
        let name = method["name"].as_str().unwrap_or_default();
        let kind = method["kind"].as_str().unwrap_or_default();
        let acp = method.get("acp").and_then(Value::as_bool).unwrap_or(false);
        let suffix = if acp { ", ACP" } else { "" };
        let _ = writeln!(text, "- `{name}` ({kind}{suffix})");
    }
    text
}

/// Markdown discovery text for agents and humans.
pub(crate) fn llms() -> Value {
    static REPLY: OnceLock<Value> = OnceLock::new();
    REPLY
        .get_or_init(|| {
            let list = list();
            json!({
                "envelope": API_ENVELOPE,
                "format": "text/markdown",
                "text": llms_text(&list),
            })
        })
        .clone()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn list_is_the_ir_with_a_common_envelope() {
        let list = list();
        assert_eq!(list["envelope"], API_ENVELOPE);
        let surface = &list["surfaces"][0];
        let names: Vec<&str> = surface["methods"]
            .as_array()
            .unwrap()
            .iter()
            .map(|method| method["name"].as_str().unwrap())
            .collect();
        assert!(names.is_sorted());
        assert_eq!(names.len(), crate::protocol::registry().len());
        for name in ["api-list", "api-llms", "describe-api", "_acpmux/protocol"] {
            assert!(names.contains(&name), "missing {name}");
        }
    }

    #[test]
    fn describe_and_llms_share_the_list_metadata() {
        let describe = describe();
        let list = list();
        assert_eq!(describe["registry"], list["registry"]);
        assert_eq!(describe["surfaces"][0]["digest"], list["surfaces"][0]["digest"]);
        let llms = llms();
        assert_eq!(llms["envelope"], API_ENVELOPE);
        assert_eq!(llms["format"], "text/markdown");
        let text = llms["text"].as_str().unwrap();
        assert!(text.contains("# acpmux API"));
        assert!(text.contains("- `api-list`"));
    }
}
