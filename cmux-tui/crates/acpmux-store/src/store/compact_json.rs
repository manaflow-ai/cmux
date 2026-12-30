//! Compact, immutable canonical JSON payloads backed by `Arc<RawValue>`.
//!
//! Replaces `serde_json::Value` trees for session metadata fields (`context_breakdown`,
//! `available_commands`, `usage`, `usage_limits`, `permission_rules`, `moved_to`, `last_turn`)
//! that are serialized back to disk and only parsed on demand. Storing canonical compact JSON
//! holds zero `BTreeMap` `LeafNode<String, Value>` allocations (640 bytes each), keeps one
//! contiguous heap allocation per payload, clones in O(1), and deserializes directly from compact
//! canonical JSON without building temporary `Value` DOM trees.

#[cfg(any(test, feature = "test-support"))]
use super::INTERN_SLOTS;
use super::{Interner, hash_of};
use crate::no_panic::LockExt;
use serde::de::DeserializeSeed;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::Value;
use serde_json::value::RawValue;
use std::sync::{Arc, LazyLock, Mutex, Weak};

/// Dedicated pool for large slash-command catalogs (`SessionMeta::available_commands`), isolated
/// from both `CATALOGS` and `COMPACT_META` so small metadata snapshots never evict large catalogs.
// test-hook-allow: Interner stores only interned Arc<RawValue> JSON buffers, never a test hook
static COMPACT_CATALOGS: LazyLock<Mutex<Interner<RawValue>>> = LazyLock::new(Mutex::default);
/// Dedicated pool for cross-session shared metadata (`usage_limits`, `permission_rules`),
/// bounded to `INTERN_SLOTS` and isolated from both `CATALOGS` and `COMPACT_CATALOGS`.
// test-hook-allow: Interner stores only interned Arc<RawValue> JSON buffers, never a test hook
static COMPACT_META: LazyLock<Mutex<Interner<RawValue>>> = LazyLock::new(Mutex::default);

impl Interner<RawValue> {
    fn existing_raw(&self, text: &str, hash: u64) -> Option<Arc<RawValue>> {
        self.0.get(&hash).and_then(Weak::upgrade).filter(|existing| existing.get() == text)
    }

    fn intern_raw(&mut self, raw: Box<RawValue>, hash: u64) -> Arc<RawValue> {
        match self.existing_raw(raw.get(), hash) {
            Some(existing) => existing,
            None => self.insert(Arc::from(raw), hash),
        }
    }
}

/// True when `text` is already canonical compact JSON: zero ASCII whitespace outside strings,
/// no escaped object keys, and strictly ascending keys in every object (which guarantees both
/// `BTreeMap` key order and zero duplicate keys). Any other valid JSON falls back to `Value`
/// canonicalization.
pub(crate) fn is_canonical_compact_json(text: &str) -> bool {
    const MAX_DEPTH: usize = 32;
    #[derive(Clone, Copy)]
    enum Frame<'a> {
        Array,
        Object { expecting_key: bool, prev_key: Option<&'a [u8]> },
    }
    let bytes = text.as_bytes();
    let mut stack: [Option<Frame<'_>>; MAX_DEPTH] = [None; MAX_DEPTH];
    let mut depth: usize = 0;
    let mut i = 0;
    while let Some(&b) = bytes.get(i) {
        if b.is_ascii_whitespace() {
            return false;
        }
        match b {
            b'"' => {
                let start = i.saturating_add(1);
                i = start;
                let mut has_escape = false;
                loop {
                    let Some(rest) = bytes.get(i..) else {
                        return false;
                    };
                    let Some(off) = memchr::memchr2(b'"', b'\\', rest) else {
                        return false;
                    };
                    i = i.saturating_add(off);
                    if bytes.get(i) == Some(&b'"') {
                        break;
                    }
                    let Some(&esc) = bytes.get(i.saturating_add(1)) else {
                        return false;
                    };
                    if matches!(esc, b'/' | b'u') {
                        return false;
                    }
                    has_escape = true;
                    i = i.saturating_add(2);
                }
                let end = i;
                if let Some(Some(Frame::Object { expecting_key, prev_key })) =
                    depth.checked_sub(1).and_then(|d| stack.get_mut(d))
                    && *expecting_key
                {
                    if has_escape {
                        return false;
                    }
                    let Some(key) = bytes.get(start..end) else {
                        return false;
                    };
                    if prev_key.is_some_and(|prev| prev >= key) {
                        return false;
                    }
                    *prev_key = Some(key);
                    *expecting_key = false;
                }
                i = i.saturating_add(1);
            }
            b'{' | b'[' => {
                let Some(slot) = stack.get_mut(depth) else {
                    return false;
                };
                *slot = Some(if b == b'{' {
                    Frame::Object { expecting_key: true, prev_key: None }
                } else {
                    Frame::Array
                });
                depth = depth.saturating_add(1);
                i = i.saturating_add(1);
            }
            b'}' | b']' => {
                let Some(next) = depth.checked_sub(1) else {
                    return false;
                };
                depth = next;
                if let Some(slot) = stack.get_mut(depth) {
                    *slot = None;
                }
                if let Some(Some(Frame::Object { expecting_key, .. })) =
                    depth.checked_sub(1).and_then(|d| stack.get_mut(d))
                {
                    *expecting_key = false;
                }
                i = i.saturating_add(1);
            }
            b',' | b':' => {
                if let Some(Some(Frame::Object { expecting_key, .. })) =
                    depth.checked_sub(1).and_then(|d| stack.get_mut(d))
                {
                    *expecting_key = b == b',';
                }
                i = i.saturating_add(1);
            }
            b'-' | b'0'..=b'9' => {
                let start = i;
                let mut is_float = false;
                let mut pure_digits = b != b'-';
                i = i.saturating_add(1);
                while let Some(&c) = bytes.get(i) {
                    match c {
                        b'0'..=b'9' => i = i.saturating_add(1),
                        b'-' | b'+' => {
                            pure_digits = false;
                            i = i.saturating_add(1);
                        }
                        b'.' | b'e' | b'E' => {
                            is_float = true;
                            pure_digits = false;
                            i = i.saturating_add(1);
                        }
                        _ => break,
                    }
                }
                let len = i.saturating_sub(start);
                if pure_digits && len <= 19 && (len == 1 || b != b'0') {
                    continue;
                }
                let Some(num_raw) = text.get(start..i) else {
                    return false;
                };
                if !is_canonical_number(num_raw, is_float) {
                    return false;
                }
            }
            _ => {
                i = i.saturating_add(1);
            }
        }
    }
    depth == 0
}

fn is_canonical_number(raw: &str, is_float: bool) -> bool {
    let bytes = raw.as_bytes();
    if is_float {
        let Ok(v) = raw.parse::<f64>() else {
            return false;
        };
        if !v.is_finite() {
            return false;
        }
        let mut buf = [0u8; 32];
        let mut cur = std::io::Cursor::new(buf.as_mut_slice());
        if serde_json::to_writer(&mut cur, &v).is_err() {
            return false;
        }
        let pos = cur.position();
        return usize::try_from(pos).ok().and_then(|len| buf.get(..len)) == Some(bytes);
    }
    // Integer `-0` canonicalizes to `-0.0` in serde_json; reject `-0`, leading zeros, and overflow.
    match bytes {
        [b'-', b'0', ..] => false,
        [b'-', ..] => raw.parse::<i64>().is_ok(),
        [b'0', _, ..] => false,
        [_, ..] => raw.parse::<u64>().is_ok(),
        [] => false,
    }
}

fn value_to_raw(value: &Value) -> Box<RawValue> {
    let json = serde_json::to_string(value).unwrap_or_else(|_| "null".to_owned());
    RawValue::from_string(json).unwrap_or_else(|_| RawValue::NULL.to_owned())
}

/// Short serde helper aliases for `SessionMeta` attributes.
pub(crate) fn cj_opt<'de, D: Deserializer<'de>>(d: D) -> Result<Option<CompactJson>, D::Error> {
    CompactJson::deserialize_opt(d)
}

pub(crate) fn cj_meta<'de, D: Deserializer<'de>>(d: D) -> Result<Option<CompactJson>, D::Error> {
    CompactJson::deserialize_opt_interned_meta(d)
}

/// Canonical compact JSON text shared via `Arc<RawValue>`.
#[derive(Clone)]
pub struct CompactJson(Arc<RawValue>);

impl CompactJson {
    /// Serializes `value` into a compact JSON buffer without cloning `value`.
    pub fn from_value(value: &Value) -> Self {
        Self(Arc::from(value_to_raw(value)))
    }

    /// Parses the stored canonical JSON into a `serde_json::Value` on demand.
    pub fn to_value(&self) -> Value {
        serde_json::from_str(self.0.get()).unwrap_or(Value::Null)
    }

    /// Parses an optional payload into a `Value`, returning `Value::Null` when absent.
    pub fn opt(value: Option<&Self>) -> Value {
        value.map_or(Value::Null, Self::to_value)
    }

    /// The canonical compact JSON text.
    pub fn as_str(&self) -> &str {
        self.0.get()
    }

    /// Reads a top-level unsigned integer field without allocating a `serde_json::Value` tree.
    pub fn get_u64(&self, key: &str) -> Option<u64> {
        let mut de = serde_json::Deserializer::from_str(self.0.get());
        fields::FieldU64(key).deserialize(&mut de).ok().flatten()
    }

    /// Checks whether a top-level string field equals `expected` without heap allocation.
    pub fn get_str_eq(&self, key: &str, expected: &str) -> bool {
        let mut de = serde_json::Deserializer::from_str(self.0.get());
        fields::FieldStrEq { key, expected }.deserialize(&mut de).unwrap_or(false)
    }

    /// Reads a top-level string field without building a `serde_json::Value` tree.
    pub fn get_str(&self, key: &str) -> Option<String> {
        let mut de = serde_json::Deserializer::from_str(self.0.get());
        fields::FieldStr(key).deserialize(&mut de).ok().flatten()
    }

    /// Whether both handles share the same underlying compact JSON buffer.
    pub fn shares(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.0, &other.0)
    }

    #[cfg(any(test, feature = "test-support"))]
    pub fn downgrade(&self) -> Weak<RawValue> {
        Arc::downgrade(&self.0)
    }

    #[cfg(any(test, feature = "test-support"))]
    pub fn from_raw_for_test(raw: &str) -> Self {
        let raw =
            RawValue::from_string(raw.to_owned()).unwrap_or_else(|_| RawValue::NULL.to_owned());
        Self(Arc::from(raw))
    }

    fn intern_in(pool: &LazyLock<Mutex<Interner<RawValue>>>, raw: Box<RawValue>) -> Self {
        let hash = hash_of(raw.get());
        Self(pool.lock_or_recover().intern_raw(raw, hash))
    }

    /// Serializes `value` to compact JSON and interns it in `COMPACT_CATALOGS` (isolated from
    /// `CATALOGS` and `COMPACT_META`) for slash-command catalogs.
    pub fn intern_value(value: &Value) -> Self {
        Self::intern_in(&COMPACT_CATALOGS, value_to_raw(value))
    }

    /// Serializes `value` to compact JSON and interns it in `COMPACT_META` (isolated from
    /// `CATALOGS` and `COMPACT_CATALOGS`) for cross-session shared metadata (`usage_limits`,
    /// `permission_rules`).
    pub fn intern_meta_value(value: &Value) -> Self {
        Self::intern_in(&COMPACT_META, value_to_raw(value))
    }

    fn deserialize_opt_with<'de, D: Deserializer<'de>>(
        deserializer: D,
        wrap: impl FnOnce(Box<RawValue>) -> Self,
        from_val: impl FnOnce(&Value) -> Self,
    ) -> Result<Option<Self>, D::Error> {
        let Some(raw) = Option::<Box<RawValue>>::deserialize(deserializer)? else {
            return Ok(None);
        };
        let text = raw.get();
        if text == "null" {
            return Ok(None);
        }
        if is_canonical_compact_json(text) {
            return Ok(Some(wrap(raw)));
        }
        let value: Value = serde_json::from_str(text).map_err(serde::de::Error::custom)?;
        if value.is_null() {
            return Ok(None);
        }
        Ok(Some(from_val(&value)))
    }

    /// Deserializes an optional per-session compact JSON payload directly via `Box<RawValue>`,
    /// avoiding temporary `serde_json::Value` DOM trees on canonical compact inputs while
    /// canonicalizing pretty-printed, unsorted, or duplicate-key inputs.
    pub fn deserialize_opt<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Option<Self>, D::Error> {
        Self::deserialize_opt_with(deserializer, |raw| Self(Arc::from(raw)), Self::from_value)
    }

    /// Deserializes an optional compact catalog directly via `Box<RawValue>` and interns it in
    /// `COMPACT_CATALOGS`.
    pub fn deserialize_opt_interned<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Option<Self>, D::Error> {
        Self::deserialize_opt_with(
            deserializer,
            |raw| Self::intern_in(&COMPACT_CATALOGS, raw),
            Self::intern_value,
        )
    }

    /// Deserializes an optional shared metadata payload directly via `Box<RawValue>` and interns
    /// it in `COMPACT_META`.
    pub fn deserialize_opt_interned_meta<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Option<Self>, D::Error> {
        Self::deserialize_opt_with(
            deserializer,
            |raw| Self::intern_in(&COMPACT_META, raw),
            Self::intern_meta_value,
        )
    }

    /// Exposed for unit tests verifying pool isolation bounds.
    #[cfg(any(test, feature = "test-support"))]
    pub const fn intern_slots() -> usize {
        INTERN_SLOTS
    }
}

impl std::fmt::Debug for CompactJson {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_tuple("CompactJson").field(&self.0.get()).finish()
    }
}

impl PartialEq for CompactJson {
    fn eq(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.0, &other.0) || self.0.get() == other.0.get()
    }
}

impl Eq for CompactJson {}

impl From<Value> for CompactJson {
    fn from(value: Value) -> Self {
        Self::from_value(&value)
    }
}

impl From<&Value> for CompactJson {
    fn from(value: &Value) -> Self {
        Self::from_value(value)
    }
}

impl Serialize for CompactJson {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        self.0.serialize(serializer)
    }
}

impl<'de> Deserialize<'de> for CompactJson {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = Box::<RawValue>::deserialize(deserializer)?;
        if is_canonical_compact_json(raw.get()) {
            return Ok(Self(Arc::from(raw)));
        }
        let value: Value = serde_json::from_str(raw.get()).map_err(serde::de::Error::custom)?;
        Ok(Self::from_value(&value))
    }
}

#[path = "compact_json_fields.rs"]
mod fields;
