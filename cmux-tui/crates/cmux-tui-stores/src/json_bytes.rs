//! Exact serialized JSON byte-length helpers for store size budgets.

use serde::Serialize;
use serde_json::{Map, Value};

/// Serialized UTF-8 byte length of a JSON `Value`, matching `serde_json::to_vec`.
pub fn json_bytes(value: &Value) -> usize {
    serde_json::to_vec(value).map_or(usize::MAX, |bytes| bytes.len())
}

/// Serialized UTF-8 byte length of a JSON object map.
pub fn object_bytes(map: &Map<String, Value>) -> usize {
    serde_json::to_vec(map).map_or(usize::MAX, |bytes| bytes.len())
}

/// Serialized UTF-8 byte length of any `Serialize` value.
pub fn serialized_bytes<T: Serialize + ?Sized>(value: &T) -> serde_json::Result<usize> {
    serde_json::to_vec(value).map(|bytes| bytes.len())
}
