//! An order-preserving JSON value for editing agent config files.
//!
//! The workspace builds `serde_json` without `preserve_order`, so a
//! `serde_json::Value` round trip sorts every object's keys. Claude Code's
//! settings.json and Codex's hooks.json are hand-edited files whose key order
//! is the user's, so edits go through [`OJson`], which keeps each object's
//! members in file order and leaves every member it is not asked to change
//! exactly as parsed.

use std::collections::HashMap;
use std::fmt::{self, Write as _};

use indexmap::IndexMap;
use serde::de::{self, Deserialize, Deserializer, MapAccess, SeqAccess, Visitor};
use serde::ser::{Serialize, SerializeMap, SerializeSeq, Serializer};

use crate::ojson::{push_spaces, write_json_str};
use crate::ordered_json::Members;

/// One JSON value whose objects keep their members in file order.
#[derive(Clone, Debug, PartialEq)]
pub enum OJson {
    Null,
    Bool(bool),
    Number(serde_json::Number),
    String(String),
    Array(Vec<OJson>),
    Object(IndexMap<String, OJson>),
}

impl OJson {
    pub fn object() -> Self {
        Self::Object(IndexMap::new())
    }

    pub fn as_object(&self) -> Option<&IndexMap<String, OJson>> {
        match self {
            Self::Object(map) => Some(map),
            _ => None,
        }
    }

    pub fn as_object_mut(&mut self) -> Option<&mut IndexMap<String, OJson>> {
        match self {
            Self::Object(map) => Some(map),
            _ => None,
        }
    }

    pub fn as_array(&self) -> Option<&Vec<OJson>> {
        match self {
            Self::Array(items) => Some(items),
            _ => None,
        }
    }

    pub fn as_array_mut(&mut self) -> Option<&mut Vec<OJson>> {
        match self {
            Self::Array(items) => Some(items),
            _ => None,
        }
    }

    pub fn as_str(&self) -> Option<&str> {
        match self {
            Self::String(text) => Some(text),
            _ => None,
        }
    }

    pub fn as_bool(&self) -> Option<bool> {
        match self {
            Self::Bool(value) => Some(*value),
            _ => None,
        }
    }

    pub fn as_u64(&self) -> Option<u64> {
        match self {
            Self::Number(number) => number.as_u64(),
            _ => None,
        }
    }

    pub fn get(&self, key: &str) -> Option<&OJson> {
        self.as_object().and_then(|map| map.get(key))
    }

    pub fn get_mut(&mut self, key: &str) -> Option<&mut OJson> {
        self.as_object_mut().and_then(|map| map.get_mut(key))
    }

    /// Parses `text`; an empty or whitespace-only file is an empty object.
    pub fn parse(text: &str) -> serde_json::Result<Self> {
        if text.trim().is_empty() {
            return Ok(Self::object());
        }
        serde_json::from_str(text)
    }

    /// Two-space pretty JSON with a trailing newline, the shape Claude Code
    /// and Codex write themselves.
    pub fn to_pretty(&self) -> String {
        let mut out = String::with_capacity(256);
        write_ojson_pretty(&mut out, self, 0);
        out.push('\n');
        out
    }

    /// The text to write over `old`, a file this object was read from and then edited: each
    /// top-level member the edit left equal keeps its original text (a compact array, an odd
    /// spacing, a key cmux does not know), and only a changed member is written anew, two-space
    /// pretty. So an off-then-on edit leaves the file byte for byte as it was. Falls back to
    /// [`Self::to_pretty`] when `old` is not a JSON object or the edit reordered the members.
    pub fn render_over(&self, old: &str) -> String {
        self.splice_members(old).unwrap_or_else(|| self.to_pretty())
    }

    fn splice_members(&self, old: &str) -> Option<String> {
        let new = self.as_object()?;
        if old.trim().is_empty() {
            return None;
        }
        let members = Members::parse(old).ok()?;
        let mut old_map: HashMap<&str, &str> = HashMap::with_capacity(members.0.len());
        let mut retained_count = 0usize;
        // Retained keys from `old` stay in place and any new keys append in `new`'s order, so the
        // spliced order equals `new.keys()` iff retained old keys form an exact prefix of `new`.
        let mut new_keys = new.keys();
        for (key, raw) in &members.0 {
            if new.contains_key(key) {
                if new_keys.next() != Some(key) {
                    return None;
                }
                old_map.insert(key.as_str(), raw.get());
                retained_count = retained_count.saturating_add(1);
            }
        }
        if retained_count > new.len() {
            return None;
        }

        if new.is_empty() {
            let mut text = String::with_capacity(3);
            text.push_str("{}");
            if old.ends_with('\n') {
                text.push('\n');
            }
            return Some(text);
        }

        let mut out = String::with_capacity(old.len().saturating_add(64));
        out.push_str("{\n");
        for (idx, (key, value)) in new.iter().enumerate() {
            if idx > 0 {
                out.push_str(",\n");
            }
            out.push_str("  ");
            write_json_str(&mut out, key);
            out.push_str(": ");
            if let Some(&raw) = old_map.get(key.as_str())
                && raw_equals_ojson(raw, value)
            {
                out.push_str(raw);
            } else {
                write_ojson_pretty(&mut out, value, 1);
            }
        }
        out.push_str("\n}");
        if old.ends_with('\n') {
            out.push('\n');
        }
        Some(out)
    }
}

fn raw_equals_ojson(raw: &str, value: &OJson) -> bool {
    let trimmed = raw.trim();
    match value {
        OJson::Null => trimmed == "null",
        OJson::Bool(true) => trimmed == "true",
        OJson::Bool(false) => trimmed == "false",
        OJson::String(s)
            if trimmed.len() == s.len().saturating_add(2)
                && trimmed.starts_with('"')
                && trimmed.ends_with('"')
                && !trimmed.contains('\\') =>
        {
            trimmed.get(1..trimmed.len().saturating_sub(1)) == Some(s.as_str())
        }
        _ => OJson::parse(raw).ok().is_some_and(|before| before == *value),
    }
}

/// Writes `value` in two-space pretty JSON (matching `serde_json::to_string_pretty`) starting at
/// nesting depth `depth` (indents subsequent lines by `depth * 2` spaces).
fn write_ojson_pretty(out: &mut String, value: &OJson, depth: usize) {
    match value {
        OJson::Null => out.push_str("null"),
        OJson::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        OJson::Number(number) => {
            let _ = write!(out, "{number}");
        }
        OJson::String(text) => write_json_str(out, text),
        OJson::Array(items) if items.is_empty() => out.push_str("[]"),
        OJson::Object(members) if members.is_empty() => out.push_str("{}"),
        OJson::Array(items) => {
            out.push('[');
            let next = depth.saturating_add(1);
            for (idx, item) in items.iter().enumerate() {
                out.push_str(if idx == 0 { "\n" } else { ",\n" });
                push_spaces(out, next.saturating_mul(2));
                write_ojson_pretty(out, item, next);
            }
            out.push('\n');
            push_spaces(out, depth.saturating_mul(2));
            out.push(']');
        }
        OJson::Object(members) => {
            out.push('{');
            let next = depth.saturating_add(1);
            for (idx, (key, val)) in members.iter().enumerate() {
                out.push_str(if idx == 0 { "\n" } else { ",\n" });
                push_spaces(out, next.saturating_mul(2));
                write_json_str(out, key);
                out.push_str(": ");
                write_ojson_pretty(out, val, next);
            }
            out.push('\n');
            push_spaces(out, depth.saturating_mul(2));
            out.push('}');
        }
    }
}

impl From<&str> for OJson {
    fn from(value: &str) -> Self {
        Self::String(value.to_owned())
    }
}

impl From<u64> for OJson {
    fn from(value: u64) -> Self {
        Self::Number(value.into())
    }
}

impl Serialize for OJson {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            Self::Null => serializer.serialize_unit(),
            Self::Bool(value) => serializer.serialize_bool(*value),
            Self::Number(number) => number.serialize(serializer),
            Self::String(text) => serializer.serialize_str(text),
            Self::Array(items) => {
                let mut seq = serializer.serialize_seq(Some(items.len()))?;
                for item in items {
                    seq.serialize_element(item)?;
                }
                seq.end()
            }
            Self::Object(members) => {
                let mut map = serializer.serialize_map(Some(members.len()))?;
                for (key, value) in members {
                    map.serialize_entry(key, value)?;
                }
                map.end()
            }
        }
    }
}

impl<'de> Deserialize<'de> for OJson {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        deserializer.deserialize_any(OJsonVisitor)
    }
}

struct OJsonVisitor;

impl<'de> Visitor<'de> for OJsonVisitor {
    type Value = OJson;

    fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("any JSON value")
    }

    fn visit_bool<E>(self, value: bool) -> Result<OJson, E> {
        Ok(OJson::Bool(value))
    }

    fn visit_i64<E>(self, value: i64) -> Result<OJson, E> {
        Ok(OJson::Number(value.into()))
    }

    fn visit_u64<E>(self, value: u64) -> Result<OJson, E> {
        Ok(OJson::Number(value.into()))
    }

    fn visit_f64<E: de::Error>(self, value: f64) -> Result<OJson, E> {
        serde_json::Number::from_f64(value)
            .map(OJson::Number)
            .ok_or_else(|| E::custom("a non-finite number"))
    }

    fn visit_str<E>(self, value: &str) -> Result<OJson, E> {
        Ok(OJson::String(value.to_owned()))
    }

    fn visit_string<E>(self, value: String) -> Result<OJson, E> {
        Ok(OJson::String(value))
    }

    fn visit_unit<E>(self) -> Result<OJson, E> {
        Ok(OJson::Null)
    }

    fn visit_none<E>(self) -> Result<OJson, E> {
        Ok(OJson::Null)
    }

    fn visit_some<D: Deserializer<'de>>(self, deserializer: D) -> Result<OJson, D::Error> {
        Deserialize::deserialize(deserializer)
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut access: A) -> Result<OJson, A::Error> {
        let mut items = Vec::with_capacity(access.size_hint().unwrap_or(0));
        while let Some(item) = access.next_element()? {
            items.push(item);
        }
        Ok(OJson::Array(items))
    }

    fn visit_map<A: MapAccess<'de>>(self, mut access: A) -> Result<OJson, A::Error> {
        let mut members = IndexMap::with_capacity(access.size_hint().unwrap_or(0));
        while let Some((key, value)) = access.next_entry::<String, OJson>()? {
            members.insert(key, value);
        }
        Ok(OJson::Object(members))
    }
}

#[cfg(test)]
#[path = "hooks_ojson_tests.rs"]
mod tests;
