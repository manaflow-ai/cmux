//! The versioned `cmux.api/1` registry served by acpmux.
//!
//! The existing protocol IR is the source of truth. This module adds the
//! common envelope and discovery operations without maintaining a second
//! method list that could drift from the dispatcher.

use cmux_tui_util::sort::SliceSortErased as _;
use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::sync::OnceLock;

use serde_json::{Value, json};

use crate::rpc::RpcError;

/// The envelope shared by every daemon's registry response.
pub const API_ENVELOPE: &str = "cmux.api/1";

static API_REGISTRY: cmux_embed::PackedStr =
    cmux_embed::packed_str!(include_str!("../../../spec/api-registry.json"));
const SURFACE_ID: &str = "acpmux";
const SURFACE_PROTOCOL: &str = "ACP JSON-RPC";

pub const API_LIST: &str = "api.list";
pub const API_DESCRIBE: &str = "api.describe";
pub const API_LLMS: &str = "api.llms";

fn registry_name() -> Value {
    serde_json::from_str::<Value>(&API_REGISTRY.inflate())
        .ok()
        .and_then(|registry| registry.get("registry").cloned())
        .unwrap_or_else(|| json!("cmux.api-registry/1"))
}

fn method_rows(ir: &Value) -> Vec<Value> {
    let mut methods: Vec<Value> =
        ir.get("methods").and_then(Value::as_array).into_iter().flatten().cloned().collect();
    methods.sort_by_erased(|left, right| {
        left.get("name").and_then(Value::as_str).cmp(&right.get("name").and_then(Value::as_str))
    });
    methods
}

fn digest(methods: &[Value]) -> String {
    let mut hash = 0xcbf2_9ce4_8422_2325_u64;
    let mut names: Vec<&str> =
        methods.iter().filter_map(|method| method.get("name").and_then(Value::as_str)).collect();
    names.sort_unstable();
    for byte in b"methods:\n" {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    for name in names {
        for byte in name.bytes().chain(std::iter::once(b'\n')) {
            hash ^= u64::from(byte);
            hash = hash.wrapping_mul(0x0100_0000_01b3);
        }
    }
    format!("fnv1a64:{hash:016x}")
}

fn surface(methods: Vec<Value>, include_methods: bool) -> Value {
    let mut counts = BTreeMap::new();
    counts.insert("methods", methods.len());
    let mut value = json!({
        "id": SURFACE_ID,
        "protocol": SURFACE_PROTOCOL,
        "version": crate::protocol::IR_VERSION,
        "min_version": crate::protocol::IR_VERSION,
        "capabilities": ["api.list", "api.describe", "api.llms"],
        "digest": digest(&methods),
        "counts": counts,
        "events": [],
    });
    if include_methods {
        if let Some(object) = value.as_object_mut() {
            object.insert("methods".to_owned(), Value::Array(methods));
        }
    }
    value
}

fn describe_value(methods: &[Value]) -> Value {
    json!({
        "envelope": API_ENVELOPE,
        "registry": registry_name(),
        "surfaces": [surface(methods.to_vec(), false)],
    })
}

/// The complete method registry, cached for the daemon process.
pub fn list() -> Value {
    static REPLY: OnceLock<Value> = OnceLock::new();
    REPLY
        .get_or_init(|| {
            let methods = method_rows(crate::protocol::served());
            let mut reply = describe_value(&methods);
            if let Some(first) = reply
                .get_mut("surfaces")
                .and_then(Value::as_array_mut)
                .and_then(|surfaces| surfaces.first_mut())
            {
                *first = surface(methods, true);
            }
            reply
        })
        .clone()
}

/// Dispatch the versioned discovery operations without adding their handlers to the
/// monolithic request matcher.
pub fn dispatch(name: &str, params: &Value) -> Result<Value, RpcError> {
    match name {
        API_LIST => Ok(list()),
        API_DESCRIBE => describe(params),
        API_LLMS => Ok(llms()),
        other => Err(RpcError::method_not_found(other)),
    }
}

fn method_with_aliases(method: &Value) -> Value {
    let mut method = method.clone();
    if let Some(params) = method.get("params").cloned() {
        if let Some(object) = method.as_object_mut() {
            object.insert("input".to_owned(), params);
        }
    }
    if let Some(result) = method.get("result").cloned() {
        if let Some(object) = method.as_object_mut() {
            object.insert("output".to_owned(), result);
        }
    }
    method
}

/// Describe the registry or one method. The optional `method` parameter keeps
/// the operation useful for clients that first need surface metadata.
pub fn describe(params: &Value) -> Result<Value, RpcError> {
    let methods = method_rows(crate::protocol::served());
    let Some(name) = params.get("method").and_then(Value::as_str) else {
        return Ok(describe_value(&methods));
    };
    let method = methods
        .iter()
        .find(|method| method.get("name").and_then(Value::as_str) == Some(name))
        .ok_or_else(|| RpcError::invalid_params(format!("unknown API method: {name}")))?;
    let types = crate::protocol::served().get("types").cloned().unwrap_or_else(|| json!({}));
    Ok(json!({
        "envelope": API_ENVELOPE,
        "registry": registry_name(),
        "surface": SURFACE_ID,
        "method": method_with_aliases(method),
        "types": types,
    }))
}

fn llms_text(list: &Value) -> String {
    let mut text = String::new();
    let _ = writeln!(
        text,
        "# acpmux API ({API_ENVELOPE})\n\nThis daemon serves ACP JSON-RPC methods listed below."
    );
    let Some(surface) =
        list.get("surfaces").and_then(Value::as_array).and_then(|surfaces| surfaces.first())
    else {
        return text;
    };
    let _ = writeln!(
        text,
        "\n## {} (version {}, digest {})\n",
        surface["id"].as_str().unwrap_or(SURFACE_ID),
        surface["version"],
        surface["digest"].as_str().unwrap_or("unknown")
    );
    for method in surface.get("methods").and_then(Value::as_array).into_iter().flatten() {
        let name = method.get("name").and_then(Value::as_str).unwrap_or_default();
        let kind = method.get("kind").and_then(Value::as_str).unwrap_or_default();
        let _ = writeln!(text, "- `{name}` ({kind})");
    }
    text
}

/// Markdown discovery text for agents and humans.
pub fn llms() -> Value {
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

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;

    #[test]
    fn list_is_sorted_and_contains_all_protocol_methods() {
        let list = list();
        assert_eq!(list["envelope"], API_ENVELOPE);
        let methods = list["surfaces"][0]["methods"].as_array().map_or(&[][..], |v| v.as_slice());
        assert!(!methods.is_empty());
        assert!(
            methods.windows(2).all(|pair| { pair[0]["name"].as_str() <= pair[1]["name"].as_str() })
        );
        assert_eq!(methods.len(), crate::protocol::registry().len());
        for name in ["api.list", "api.describe", "api.llms", "_acpmux/protocol"] {
            assert!(methods.iter().any(|method| method["name"] == name), "missing {name}");
        }
    }

    #[test]
    fn describe_resolves_types_and_llms_names_every_method() {
        let described = describe(&json!({"method": "session/prompt"}));
        assert!(described.is_ok());
        let described = described.unwrap_or_default();
        assert_eq!(described["method"]["name"], "session/prompt");
        assert!(described["types"].is_object());
        let llms = llms();
        let text = llms["text"].as_str().unwrap_or_default();
        let list = list();
        let methods = list["surfaces"][0]["methods"].as_array().map_or(&[][..], |v| v.as_slice());
        for method in methods {
            let name = method["name"].as_str().unwrap_or_default();
            assert!(text.contains(&format!("`{name}`")), "missing {name}");
        }
    }
}
