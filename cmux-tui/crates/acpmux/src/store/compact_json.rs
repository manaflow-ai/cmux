//! Compact, immutable canonical JSON payloads backed by `Arc<RawValue>`.
//!
//! Replaces `serde_json::Value` trees for session metadata fields (`context_breakdown`,
//! `available_commands`, `usage`, `usage_limits`, `permission_rules`, `moved_to`, `last_turn`)
//! that are serialized back to disk and only parsed on demand. Storing canonical compact JSON
//! holds zero `BTreeMap` `LeafNode<String, Value>` allocations (640 bytes each), keeps one
//! contiguous heap allocation per payload, clones in O(1), and deserializes directly from compact
//! JSON without building temporary `Value` DOM trees.

#[cfg(test)]
use super::INTERN_SLOTS;
use super::{Interner, hash_of};
use crate::no_panic::LockExt;
use serde::de::{DeserializeSeed, IgnoredAny, MapAccess, Visitor};
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::Value;
use serde_json::value::RawValue;
use std::borrow::Cow;
use std::sync::{Arc, LazyLock, Mutex, Weak};

/// Dedicated pool for large slash-command catalogs (`SessionMeta::available_commands`), isolated
/// from both `CATALOGS` and `COMPACT_META` so small metadata snapshots never evict large catalogs.
static COMPACT_CATALOGS: LazyLock<Mutex<Interner<RawValue>>> = LazyLock::new(Mutex::default);
/// Dedicated pool for cross-session shared metadata (`usage_limits`, `permission_rules`),
/// bounded to `INTERN_SLOTS` and isolated from both `CATALOGS` and `COMPACT_CATALOGS`.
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

/// True when `text` has no ASCII whitespace outside JSON string literals (the compact output
/// `serde_json::to_string` produces).
fn is_compact_json(text: &str) -> bool {
    let mut in_string = false;
    let mut escaped = false;
    for &b in text.as_bytes() {
        if in_string {
            if escaped {
                escaped = false;
            } else if b == b'\\' {
                escaped = true;
            } else if b == b'"' {
                in_string = false;
            }
        } else if b == b'"' {
            in_string = true;
        } else if b.is_ascii_whitespace() {
            return false;
        }
    }
    true
}

fn value_to_raw(value: &Value) -> Box<RawValue> {
    let json = serde_json::to_string(value).unwrap_or_else(|_| "null".to_owned());
    RawValue::from_string(json).unwrap_or_else(|_| RawValue::NULL.to_owned())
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
    pub(crate) fn get_u64(&self, key: &str) -> Option<u64> {
        let mut de = serde_json::Deserializer::from_str(self.0.get());
        FieldU64(key).deserialize(&mut de).ok().flatten()
    }

    /// Checks whether a top-level string field equals `expected` without heap allocation.
    pub(crate) fn get_str_eq(&self, key: &str, expected: &str) -> bool {
        let mut de = serde_json::Deserializer::from_str(self.0.get());
        FieldStrEq { key, expected }.deserialize(&mut de).unwrap_or(false)
    }

    /// Reads a top-level string field without building a `serde_json::Value` tree.
    pub(crate) fn get_str(&self, key: &str) -> Option<String> {
        let mut de = serde_json::Deserializer::from_str(self.0.get());
        FieldStr(key).deserialize(&mut de).ok().flatten()
    }

    /// Whether both handles share the same underlying compact JSON buffer.
    pub(crate) fn shares(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.0, &other.0)
    }

    #[cfg(test)]
    pub(crate) fn downgrade(&self) -> Weak<RawValue> {
        Arc::downgrade(&self.0)
    }

    fn intern_in(pool: &LazyLock<Mutex<Interner<RawValue>>>, raw: Box<RawValue>) -> Self {
        let hash = hash_of(raw.get());
        Self(pool.lock_or_recover().intern_raw(raw, hash))
    }

    /// Serializes `value` to compact JSON and interns it in `COMPACT_CATALOGS` (isolated from
    /// `CATALOGS` and `COMPACT_META`) for slash-command catalogs.
    pub(crate) fn intern_value(value: &Value) -> Self {
        Self::intern_in(&COMPACT_CATALOGS, value_to_raw(value))
    }

    /// Serializes `value` to compact JSON and interns it in `COMPACT_META` (isolated from
    /// `CATALOGS` and `COMPACT_CATALOGS`) for cross-session shared metadata (`usage_limits`,
    /// `permission_rules`).
    pub(crate) fn intern_meta_value(value: &Value) -> Self {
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
        if is_compact_json(text) {
            return Ok(Some(wrap(raw)));
        }
        let value: Value = serde_json::from_str(text).map_err(serde::de::Error::custom)?;
        if value.is_null() {
            return Ok(None);
        }
        Ok(Some(from_val(&value)))
    }

    /// Deserializes an optional per-session compact JSON payload directly via `Box<RawValue>`,
    /// avoiding temporary `serde_json::Value` DOM trees on compact disk inputs while still
    /// canonicalizing pretty-printed legacy inputs.
    pub(crate) fn deserialize_opt<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Option<Self>, D::Error> {
        Self::deserialize_opt_with(deserializer, |raw| Self(Arc::from(raw)), Self::from_value)
    }

    /// Deserializes an optional compact catalog directly via `Box<RawValue>` and interns it in
    /// `COMPACT_CATALOGS`.
    pub(crate) fn deserialize_opt_interned<'de, D: Deserializer<'de>>(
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
    pub(crate) fn deserialize_opt_interned_meta<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Option<Self>, D::Error> {
        Self::deserialize_opt_with(
            deserializer,
            |raw| Self::intern_in(&COMPACT_META, raw),
            Self::intern_meta_value,
        )
    }

    /// Exposed for unit tests verifying pool isolation bounds.
    #[cfg(test)]
    pub(crate) const fn intern_slots() -> usize {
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
        if is_compact_json(raw.get()) {
            return Ok(Self(Arc::from(raw)));
        }
        let value: Value = serde_json::from_str(raw.get()).map_err(serde::de::Error::custom)?;
        Ok(Self::from_value(&value))
    }
}

struct FieldU64<'a>(&'a str);

impl<'de> DeserializeSeed<'de> for FieldU64<'_> {
    type Value = Option<u64>;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<Self::Value, D::Error> {
        struct MapVisit<'a>(&'a str);
        impl<'de> Visitor<'de> for MapVisit<'_> {
            type Value = Option<u64>;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a JSON object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut found = None;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    if found.is_none() && key.as_ref() == self.0 {
                        found = Some(map.next_value::<u64>()?);
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(found)
            }
        }
        deserializer.deserialize_map(MapVisit(self.0))
    }
}

struct FieldStrEq<'a> {
    key: &'a str,
    expected: &'a str,
}

impl<'de> DeserializeSeed<'de> for FieldStrEq<'_> {
    type Value = bool;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<Self::Value, D::Error> {
        struct StrEq<'a>(&'a str);
        impl<'de> DeserializeSeed<'de> for StrEq<'_> {
            type Value = bool;
            fn deserialize<D: Deserializer<'de>>(self, d: D) -> Result<bool, D::Error> {
                struct StrVisit<'a>(&'a str);
                impl<'de> Visitor<'de> for StrVisit<'_> {
                    type Value = bool;
                    fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                        f.write_str("a string")
                    }
                    fn visit_str<E>(self, v: &str) -> Result<bool, E> {
                        Ok(v == self.0)
                    }
                    fn visit_borrowed_str<E>(self, v: &'de str) -> Result<bool, E> {
                        Ok(v == self.0)
                    }
                }
                d.deserialize_str(StrVisit(self.0))
            }
        }

        struct MapVisit<'a>(&'a str, &'a str);
        impl<'de> Visitor<'de> for MapVisit<'_> {
            type Value = bool;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a JSON object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<bool, A::Error> {
                let mut matched = None;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    if matched.is_none() && key.as_ref() == self.0 {
                        matched = Some(map.next_value_seed(StrEq(self.1))?);
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(matched.unwrap_or(false))
            }
        }
        deserializer.deserialize_map(MapVisit(self.key, self.expected))
    }
}

struct FieldStr<'a>(&'a str);

impl<'de> DeserializeSeed<'de> for FieldStr<'_> {
    type Value = Option<String>;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<Self::Value, D::Error> {
        struct MapVisit<'a>(&'a str);
        impl<'de> Visitor<'de> for MapVisit<'_> {
            type Value = Option<String>;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a JSON object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut found = None;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    if found.is_none() && key.as_ref() == self.0 {
                        found = Some(map.next_value::<String>()?);
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(found)
            }
        }
        deserializer.deserialize_map(MapVisit(self.0))
    }
}
