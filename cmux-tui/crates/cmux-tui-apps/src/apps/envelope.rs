//! The daemon-op envelope an app's catalog op (apps::routing) and a cloud-forwarded host op
//! (server::cloud_host_replica) both go through: the `cmux.protocol/2` request for an op and
//! the answer from its response. Pure JSON over the resource operation catalog, so it builds on
//! every platform; the routing itself (app supervisor, mirror) is unix-only.

use std::collections::HashMap;
use std::sync::OnceLock;

use serde::Serialize;
use serde_json::{Map, Value, json};

#[derive(Clone, Copy)]
struct OpMeta {
    is_mutation: bool,
    has_machine: bool,
    has_session: bool,
}

pub fn catalog() -> &'static Value {
    static CATALOG: OnceLock<Value> = OnceLock::new();
    CATALOG.get_or_init(|| {
        serde_json::from_str(crate::packed_catalogs::RESOURCE_OPERATIONS_V2).unwrap_or_default()
    })
}

fn op_table() -> &'static HashMap<String, OpMeta> {
    static TABLE: OnceLock<HashMap<String, OpMeta>> = OnceLock::new();
    TABLE.get_or_init(|| {
        let Some(ops) = catalog().get("operations").and_then(Value::as_object) else {
            return HashMap::new();
        };
        let mut table = HashMap::with_capacity(ops.len());
        for (name, descriptor) in ops {
            let is_mutation = descriptor.get("class").and_then(Value::as_str) == Some("mutation");
            let selectors = descriptor
                .get("params")
                .and_then(|p| p.get("selectors"))
                .and_then(Value::as_object);
            let has_machine = selectors.is_some_and(|s| s.contains_key("machine"));
            let has_session = selectors.is_some_and(|s| s.contains_key("session"));
            table.insert(name.clone(), OpMeta { is_mutation, has_machine, has_session });
        }
        table
    })
}

pub fn error(code: &str, message: impl Into<String>) -> Value {
    json!({ "code": code, "message": message.into(), "retryable": false })
}

/// True when this daemon's own dispatcher owns `op`.
#[cfg_attr(not(unix), allow(dead_code))] // only app routing (unix) asks
pub fn is_daemon_op(op: &str) -> bool {
    op_table().contains_key(op)
}

#[derive(Serialize)]
struct RequestEnvelope<'a> {
    id: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    idempotency_key: Option<&'a str>,
    operation: &'a str,
    params: &'a Map<String, Value>,
    protocol: &'static str,
    #[serde(rename = "type")]
    kind: &'static str,
}

/// Builds the protocol request: `machine`/`session` default to `current`
/// when the op takes them; everything else is the app's params as given.
pub fn request(op: &str, params: Value, idempotency_key: Option<String>) -> Result<String, Value> {
    let meta = op_table()
        .get(op)
        .copied()
        .ok_or_else(|| error("operation.unsupported", format!("{op} is not a daemon operation")))?;
    let mut fields: Map<String, Value> = match params {
        Value::Object(map) => map,
        Value::Null => Map::new(),
        _ => return Err(error("validation.invalid", "params must be an object")),
    };
    if meta.has_machine && !fields.contains_key("machine") {
        fields.insert("machine".to_string(), Value::String("current".to_string()));
    }
    if meta.has_session && !fields.contains_key("session") {
        fields.insert("session".to_string(), Value::String("current".to_string()));
    }
    let key = if meta.is_mutation {
        let k = idempotency_key
            .as_deref()
            .filter(|k| !k.is_empty())
            .ok_or_else(|| error("validation.invalid", "a mutation needs an idempotency key"))?;
        Some(k)
    } else {
        None
    };
    let envelope = RequestEnvelope {
        id: "app",
        idempotency_key: key,
        operation: op,
        params: &fields,
        protocol: crate::PROTOCOL,
        kind: "request",
    };
    serde_json::to_string(&envelope)
        .map_err(|err| error("operation.failed", format!("serialize request: {err}")))
}

/// Response envelope to the ABI body: reads answer `{value}`, mutations
/// already answer a `MutationResult` (`{value, revision, replayed, …}`).
pub fn answer(op: &str, mut response: Value) -> Result<Value, Value> {
    if response.get("ok").and_then(Value::as_bool) == Some(true) {
        let result =
            response.as_object_mut().and_then(|map| map.remove("result")).unwrap_or(Value::Null);
        let mutation = op_table().get(op).is_some_and(|meta| meta.is_mutation);
        return Ok(if mutation && result.get("value").is_some() {
            result
        } else {
            json!({ "value": result })
        });
    }
    let mut err_obj =
        response.as_object_mut().and_then(|map| map.remove("error")).unwrap_or(Value::Null);
    let err_map = err_obj.as_object_mut();
    let code = err_map
        .as_deref()
        .and_then(|m| m.get("code"))
        .and_then(Value::as_str)
        .unwrap_or("operation.failed")
        .to_string();
    let message = err_map
        .as_deref()
        .and_then(|m| m.get("message"))
        .and_then(Value::as_str)
        .unwrap_or("operation failed")
        .to_string();
    let retryable = err_map
        .as_deref()
        .and_then(|m| m.get("retryable"))
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let details = err_map.and_then(|m| m.remove("details")).unwrap_or(Value::Null);
    Err(json!({
        "code": code,
        "message": message,
        "details": details,
        "retryable": retryable,
    }))
}

#[cfg(test)]
mod envelope_and_helper_tests {
    use super::*;

    #[test]
    fn request_and_answer_preserve_wire_format_and_error_shape() {
        let ops = catalog().get("operations").and_then(Value::as_object).expect("operations");
        let (read_op, _) = ops
            .iter()
            .find(|(_, d)| d.get("class").and_then(Value::as_str) != Some("mutation"))
            .expect("at least one read op");
        let req_str = request(read_op, json!({"limit": 10}), None).expect("request");
        let parsed: Value = serde_json::from_str(&req_str).expect("valid json");
        assert_eq!(parsed.get("protocol").and_then(Value::as_str), Some(crate::PROTOCOL));
        assert_eq!(parsed.get("type").and_then(Value::as_str), Some("request"));
        assert_eq!(parsed.get("id").and_then(Value::as_str), Some("app"));
        assert_eq!(parsed.get("operation").and_then(Value::as_str), Some(read_op.as_str()));
        assert!(parsed.get("idempotency_key").is_none());

        let ok = answer(read_op, json!({"ok": true, "result": {"count": 3}})).expect("ok answer");
        assert_eq!(ok, json!({"value": {"count": 3}}));

        let err = answer(
            read_op,
            json!({"ok": false, "error": {"code": "bad", "message": "nope", "details": {"x": 1}, "retryable": true}}),
        )
        .expect_err("err answer");
        assert_eq!(
            err,
            json!({"code": "bad", "message": "nope", "details": {"x": 1}, "retryable": true})
        );

        let fallback = answer(read_op, json!({"ok": false})).expect_err("fallback err");
        assert_eq!(
            fallback,
            json!({"code": "operation.failed", "message": "operation failed", "details": null, "retryable": false})
        );
    }

    #[cfg(unix)]
    #[test]
    fn ascii_and_unicode_case_helpers_match_to_lowercase() {
        use crate::apps::{cmp_ignore_case, contains_ignore_case_lower, eq_ignore_case_lower};

        assert!(!contains_ignore_case_lower("GitHub Pull Requests", "review"));
        assert!(contains_ignore_case_lower("GitHub Pull Requests", "pull"));
        assert!(contains_ignore_case_lower("Café Menu", "café"));
        assert!(contains_ignore_case_lower("anything", ""));
        let repeated_haystack = "A".repeat(64 * 1024);
        let mut long_needle = "a".repeat(32 * 1024);
        long_needle.push('b');
        assert!(!contains_ignore_case_lower(&repeated_haystack, &long_needle));
        assert!(contains_ignore_case_lower(&repeated_haystack, &"a".repeat(32 * 1024)));

        assert!(eq_ignore_case_lower("Owner/Repo", "owner/repo"));
        assert!(!eq_ignore_case_lower("Owner/Repo", "owner/other"));
        assert!(eq_ignore_case_lower("ÜBER", "über"));

        assert_eq!(cmp_ignore_case("Alpha", "beta"), std::cmp::Ordering::Less);
        assert_eq!(cmp_ignore_case("Beta", "beta"), std::cmp::Ordering::Equal);
        assert_eq!(cmp_ignore_case("Äpfel", "äpfel"), std::cmp::Ordering::Equal);
    }
}
