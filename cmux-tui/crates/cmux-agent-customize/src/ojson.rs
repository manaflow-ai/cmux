//! JSON that keeps its key order, for editing files another program owns (`~/.claude.json`,
//! `.mcp.json`) without reordering them. The workspace's serde_json is built without
//! `preserve_order` (turning it on would change every map in the binary), so this is its own
//! small value: objects are ordered pairs, numbers keep serde_json's [`Number`].
//!
//! [`Json::pretty`] writes what JavaScript's `JSON.stringify(value, null, 2)` writes, which is how
//! Claude Code writes `~/.claude.json`: a file it wrote reads and writes back byte for byte.

use std::fmt::{self, Write as _};

use serde::de::{self, Deserialize, Deserializer, MapAccess, SeqAccess, Visitor};
use serde_json::Number;

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";
const SPACES: &str = "                                ";

#[derive(Debug, Clone, PartialEq)]
pub enum Json {
    Null,
    Bool(bool),
    Number(Number),
    String(String),
    Array(Vec<Json>),
    Object(Vec<(String, Json)>),
}

impl Json {
    pub fn parse(text: &str) -> Result<Json, String> {
        serde_json::from_str(text).map_err(|error| error.to_string())
    }

    pub fn object() -> Json {
        Json::Object(Vec::new())
    }

    pub fn get(&self, key: &str) -> Option<&Json> {
        match self {
            Json::Object(pairs) => pairs.iter().rev().find(|(k, _)| k == key).map(|(_, v)| v),
            _ => None,
        }
    }

    pub fn get_mut(&mut self, key: &str) -> Option<&mut Json> {
        match self {
            Json::Object(pairs) => pairs.iter_mut().rev().find(|(k, _)| k == key).map(|(_, v)| v),
            _ => None,
        }
    }

    pub fn as_str(&self) -> Option<&str> {
        match self {
            Json::String(text) => Some(text),
            _ => None,
        }
    }

    pub fn as_bool(&self) -> Option<bool> {
        match self {
            Json::Bool(value) => Some(*value),
            _ => None,
        }
    }

    pub fn as_array(&self) -> Option<&[Json]> {
        match self {
            Json::Array(items) => Some(items),
            _ => None,
        }
    }

    pub fn as_object(&self) -> Option<&[(String, Json)]> {
        match self {
            Json::Object(pairs) => Some(pairs),
            _ => None,
        }
    }

    /// The strings of an array member (`args`, `disabledMcpServers`); non-strings are skipped.
    pub fn strings(&self) -> Vec<String> {
        self.as_array()
            .unwrap_or_default()
            .iter()
            .filter_map(|item| item.as_str().map(str::to_owned))
            .collect()
    }

    /// Sets `key` in place when it is there (keeping its position), else appends it. A non-object
    /// is left unchanged and false returned.
    pub fn set(&mut self, key: &str, value: Json) -> bool {
        let Json::Object(pairs) = self else { return false };
        if let Some(slot) = pairs.iter_mut().rev().find(|(k, _)| k == key) {
            slot.1 = value;
        } else {
            pairs.push((key.to_owned(), value));
        }
        true
    }

    /// Removes every `key`; the removed value (the last one) when there was one.
    pub fn remove(&mut self, key: &str) -> Option<Json> {
        let Json::Object(pairs) = self else { return None };
        let mut removed = None;
        pairs.retain_mut(|(k, v)| {
            if k == key {
                removed = Some(std::mem::replace(v, Json::Null));
                false
            } else {
                true
            }
        });
        removed
    }

    /// The object at `key`, made (appended) when absent or null. None when `self` or that member
    /// is some other kind of value: nothing is replaced.
    pub fn object_at(&mut self, key: &str) -> Option<&mut Json> {
        let Json::Object(pairs) = self else { return None };
        let pos = pairs.iter().rposition(|(k, _)| k == key);
        match pos {
            Some(idx) => {
                let entry = pairs.get_mut(idx)?;
                match entry.1 {
                    Json::Null => {
                        entry.1 = Json::object();
                        Some(&mut entry.1)
                    }
                    Json::Object(_) => Some(&mut entry.1),
                    _ => None,
                }
            }
            None => {
                pairs.push((key.to_owned(), Json::object()));
                pairs.last_mut().map(|(_, v)| v)
            }
        }
    }

    /// Converts from serde_json (whose maps are sorted); for values cmux makes itself.
    pub fn from_value(value: &serde_json::Value) -> Json {
        match value {
            serde_json::Value::Null => Json::Null,
            serde_json::Value::Bool(b) => Json::Bool(*b),
            serde_json::Value::Number(n) => Json::Number(n.clone()),
            serde_json::Value::String(s) => Json::String(s.clone()),
            serde_json::Value::Array(items) => {
                Json::Array(items.iter().map(Json::from_value).collect())
            }
            serde_json::Value::Object(map) => {
                Json::Object(map.iter().map(|(k, v)| (k.clone(), Json::from_value(v))).collect())
            }
        }
    }

    /// `JSON.stringify(self, null, 2)`.
    pub fn pretty(&self) -> String {
        let mut out = String::with_capacity(self.estimated_pretty_len());
        self.write(&mut out, 0);
        out
    }

    fn estimated_pretty_len(&self) -> usize {
        match self {
            Json::Null => 4,
            Json::Bool(_) => 5,
            Json::Number(_) => 8,
            Json::String(s) => s.len().saturating_add(2),
            Json::Array(items) => items.len().saturating_mul(16).saturating_add(4),
            Json::Object(pairs) => pairs.len().saturating_mul(48).saturating_add(4),
        }
    }

    fn write(&self, out: &mut String, depth: usize) {
        match self {
            Json::Null => out.push_str("null"),
            Json::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
            Json::Number(n) => write_number(out, n),
            Json::String(s) => write_json_str(out, s),
            Json::Array(items) if items.is_empty() => out.push_str("[]"),
            Json::Object(pairs) if pairs.is_empty() => out.push_str("{}"),
            Json::Array(items) => {
                out.push('[');
                let next_depth = depth.saturating_add(1);
                for (index, item) in items.iter().enumerate() {
                    out.push_str(if index == 0 { "\n" } else { ",\n" });
                    push_spaces(out, next_depth.saturating_mul(2));
                    item.write(out, next_depth);
                }
                out.push('\n');
                push_spaces(out, depth.saturating_mul(2));
                out.push(']');
            }
            Json::Object(pairs) => {
                out.push('{');
                let next_depth = depth.saturating_add(1);
                for (index, (key, value)) in pairs.iter().enumerate() {
                    out.push_str(if index == 0 { "\n" } else { ",\n" });
                    push_spaces(out, next_depth.saturating_mul(2));
                    write_json_str(out, key);
                    out.push_str(": ");
                    value.write(out, next_depth);
                }
                out.push('\n');
                push_spaces(out, depth.saturating_mul(2));
                out.push('}');
            }
        }
    }
}

pub(crate) fn push_spaces(out: &mut String, mut count: usize) {
    while count >= SPACES.len() {
        out.push_str(SPACES);
        count = count.saturating_sub(SPACES.len());
    }
    if count > 0
        && let Some(slice) = SPACES.get(..count)
    {
        out.push_str(slice);
    }
}

/// Appends `text` as a JSON string literal directly into `out`, matching `serde_json::to_string`.
pub(crate) fn write_json_str(out: &mut String, text: &str) {
    out.push('"');
    let bytes = text.as_bytes();
    let mut start = 0usize;
    for (i, &b) in bytes.iter().enumerate() {
        let esc = match b {
            b'"' => Some("\\\""),
            b'\\' => Some("\\\\"),
            0x08 => Some("\\b"),
            0x0c => Some("\\f"),
            b'\n' => Some("\\n"),
            b'\r' => Some("\\r"),
            b'\t' => Some("\\t"),
            0x00..=0x1f => None,
            _ => continue,
        };
        if start < i
            && let Some(clean) = text.get(start..i)
        {
            out.push_str(clean);
        }
        if let Some(esc) = esc {
            out.push_str(esc);
        } else {
            out.push_str("\\u00");
            let hi = HEX_LOWER.get(usize::from(b >> 4)).copied().unwrap_or(b'0') as char;
            let lo = HEX_LOWER.get(usize::from(b & 0x0f)).copied().unwrap_or(b'0') as char;
            out.push(hi);
            out.push(lo);
        }
        start = i.saturating_add(1);
    }
    if start < bytes.len()
        && let Some(tail) = text.get(start..)
    {
        out.push_str(tail);
    }
    out.push('"');
}

/// Writes a number as JavaScript prints it: integers plainly, an integral float without `.0`, and
/// exponents with a sign (`1e+21`).
fn write_number(out: &mut String, number: &Number) {
    if let Some(i) = number.as_i64() {
        let _ = write!(out, "{i}");
        return;
    }
    if let Some(u) = number.as_u64() {
        let _ = write!(out, "{u}");
        return;
    }
    let Some(float) = number.as_f64() else {
        let _ = write!(out, "{number}");
        return;
    };
    if float.fract() == 0.0 && float.abs() < 1e21 {
        let _ = write!(out, "{float:.0}");
        return;
    }
    let text = number.to_string();
    match text.split_once('e') {
        Some((mantissa, exponent)) if !exponent.starts_with('-') && !exponent.starts_with('+') => {
            out.push_str(mantissa);
            out.push_str("e+");
            out.push_str(exponent);
        }
        _ => out.push_str(&text),
    }
}

impl<'de> Deserialize<'de> for Json {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        deserializer.deserialize_any(JsonVisitor)
    }
}

struct JsonVisitor;

impl<'de> Visitor<'de> for JsonVisitor {
    type Value = Json;

    fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str("any JSON value")
    }

    fn visit_bool<E>(self, value: bool) -> Result<Json, E> {
        Ok(Json::Bool(value))
    }

    fn visit_i64<E>(self, value: i64) -> Result<Json, E> {
        Ok(Json::Number(value.into()))
    }

    fn visit_u64<E>(self, value: u64) -> Result<Json, E> {
        Ok(Json::Number(value.into()))
    }

    fn visit_f64<E: de::Error>(self, value: f64) -> Result<Json, E> {
        Number::from_f64(value)
            .map(Json::Number)
            .ok_or_else(|| E::custom("a number JSON cannot hold"))
    }

    fn visit_str<E>(self, value: &str) -> Result<Json, E> {
        Ok(Json::String(value.to_owned()))
    }

    fn visit_string<E>(self, value: String) -> Result<Json, E> {
        Ok(Json::String(value))
    }

    fn visit_unit<E>(self) -> Result<Json, E> {
        Ok(Json::Null)
    }

    fn visit_none<E>(self) -> Result<Json, E> {
        Ok(Json::Null)
    }

    fn visit_some<D: Deserializer<'de>>(self, deserializer: D) -> Result<Json, D::Error> {
        Deserialize::deserialize(deserializer)
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Json, A::Error> {
        let mut items = Vec::with_capacity(seq.size_hint().unwrap_or(0));
        while let Some(item) = seq.next_element()? {
            items.push(item);
        }
        Ok(Json::Array(items))
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Json, A::Error> {
        let mut pairs = Vec::with_capacity(map.size_hint().unwrap_or(0));
        while let Some((key, value)) = map.next_entry::<String, Json>()? {
            pairs.push((key, value));
        }
        Ok(Json::Object(pairs))
    }
}

#[cfg(test)]
#[path = "ojson_tests.rs"]
mod tests;
