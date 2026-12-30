//! Streaming JSON-RPC 2.0 envelope parser for [`Message::parse`].
//!
//! Avoids allocating an intermediate top-level `serde_json::Map<String, Value>`, top-level key
//! `String`s (both unescaped and `\uXXXX`-escaped keys are matched in-place via
//! `Visitor::visit_str`), and ignored field payloads (`"jsonrpc": "2.0"`, unknown extensions) on
//! every inbound wire line.
//!
//! # Deliberate `IgnoredAny` relaxation
//!
//! Values of unknown top-level keys (such as `"jsonrpc"`), elements of non-object top-level JSON
//! arrays, and nested containers inside a non-string `"method"` field are skipped via
//! [`serde::de::IgnoredAny`] so they allocate zero bytes. `serde_json`'s `deserialize_ignored_any`
//! validates JSON grammar and recursion depth without converting numbers to `f64` or decoding
//! UTF-16 surrogate pairs, so an out-of-range float (e.g. `1e500`) or lone UTF-16 surrogate
//! (e.g. `"\uD800"`) inside a discarded value is skipped instead of failing with `-32700`. Every
//! retained field (`id`, string `method`, `params`, `result`, `error`) and every top-level scalar
//! is parsed with full `serde_json` strictness.

use std::fmt;

use serde::de::{self, Deserialize, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde_json::Value;

use super::{Message, RpcError};

/// Moves an [`RpcError`] out of a `serde_json::Value` object without cloning `e`, falling back to
/// `RpcError::internal(e.to_string())` when `e` does not match `RpcError`'s schema.
pub(super) fn rpc_error_from_value(e: Value) -> RpcError {
    let valid = matches!(
        &e,
        Value::Object(map)
            if map.get("code").and_then(Value::as_i64).is_some()
                && map.get("message").and_then(Value::as_str).is_some()
    );
    if valid && let Value::Object(mut map) = e {
        let code = map.get("code").and_then(Value::as_i64).unwrap_or(-32603);
        let message = match map.remove("message") {
            Some(Value::String(s)) => s,
            _ => String::new(),
        };
        let data = map.remove("data").filter(|v| !v.is_null());
        return RpcError { code, message, data };
    }
    RpcError::internal(e.to_string())
}

/// Top-level JSON-RPC 2.0 envelope key matched without allocating a key `String` (including for
/// `\uXXXX`-escaped keys, which `serde_json` unescapes into its reusable scratch buffer before
/// calling `visit_str`).
#[derive(Copy, Clone)]
enum Field {
    Method,
    Id,
    Params,
    Result,
    Error,
    Other,
}

impl<'de> Deserialize<'de> for Field {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct FieldVisitor;
        impl Visitor<'_> for FieldVisitor {
            type Value = Field;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a JSON-RPC envelope field name")
            }
            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(match v {
                    "method" => Field::Method,
                    "id" => Field::Id,
                    "params" => Field::Params,
                    "result" => Field::Result,
                    "error" => Field::Error,
                    _ => Field::Other,
                })
            }
        }
        deserializer.deserialize_identifier(FieldVisitor)
    }
}

/// Captures a string `"method"` field without allocating when the field holds a non-string value.
struct MethodField(Option<String>);

impl<'de> Deserialize<'de> for MethodField {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct Visit;
        impl<'de> Visitor<'de> for Visit {
            type Value = MethodField;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(MethodField(Some(v.to_owned())))
            }
            fn visit_string<E: de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(MethodField(Some(v)))
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(MethodField(None))
            }
            fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
                Ok(MethodField(None))
            }
            fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
                Ok(MethodField(None))
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(MethodField(None))
            }
            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(MethodField(None))
            }
            fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(MethodField(None))
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(MethodField(None))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(MethodField(None))
            }
        }
        deserializer.deserialize_any(Visit)
    }
}

enum Parsed {
    NotObject,
    Object {
        method: Option<String>,
        id: Option<Value>,
        params: Option<Value>,
        result: Option<Value>,
        error: Option<Value>,
    },
}

impl<'de> Deserialize<'de> for Parsed {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct Visit;
        impl<'de> Visitor<'de> for Visit {
            type Value = Parsed;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a JSON value")
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(Parsed::NotObject)
            }
            fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
                Ok(Parsed::NotObject)
            }
            fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
                Ok(Parsed::NotObject)
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(Parsed::NotObject)
            }
            fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(Parsed::NotObject)
            }
            fn visit_string<E: de::Error>(self, _: String) -> Result<Self::Value, E> {
                Ok(Parsed::NotObject)
            }
            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(Parsed::NotObject)
            }
            fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(Parsed::NotObject)
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(Parsed::NotObject)
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut method = None;
                let mut id = None;
                let mut params = None;
                let mut result = None;
                let mut error = None;
                while let Some(field) = map.next_key::<Field>()? {
                    match field {
                        Field::Method => method = map.next_value::<MethodField>()?.0,
                        Field::Id => id = Some(map.next_value::<Value>()?).filter(|v| !v.is_null()),
                        Field::Params => params = Some(map.next_value::<Value>()?),
                        Field::Result => result = Some(map.next_value::<Value>()?),
                        Field::Error => error = Some(map.next_value::<Value>()?),
                        Field::Other => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(Parsed::Object { method, id, params, result, error })
            }
        }
        deserializer.deserialize_any(Visit)
    }
}

/// Parses one JSON-RPC 2.0 line into a [`Message`] without allocating an outer `Value::Object`.
///
/// See module docs for the deliberate [`IgnoredAny`] relaxation on discarded fields.
pub(super) fn parse_line(line: &str) -> Result<Message, RpcError> {
    let parsed: Parsed = serde_json::from_str(line)
        .map_err(|e| RpcError::new(-32700, format!("Parse error: {e}")))?;
    let Parsed::Object { method, id, params, result, error } = parsed else {
        return Err(RpcError::new(-32600, "Invalid request: not an object"));
    };
    match (method, id) {
        (Some(method), Some(id)) => Ok(Message::Request { id, method, params }),
        (Some(method), None) => Ok(Message::Notification { method, params }),
        (None, Some(id)) => {
            let error = match error {
                Some(e) if !e.is_null() => Some(rpc_error_from_value(e)),
                _ => None,
            };
            Ok(Message::Response { id, result, error })
        }
        (None, None) => Err(RpcError::new(-32600, "Invalid request: no method or id")),
    }
}
