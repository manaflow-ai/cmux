use std::fmt;

use cmux_json::strip_jsonc;
use serde::de::{
    self, Deserialize, DeserializeOwned, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor,
};

/// Parses JSON directly first (zero extra copy when the file has no comments
/// or trailing commas), falling back to `strip_jsonc` only on JSONC syntax.
pub(super) fn parse_jsonc<T: DeserializeOwned>(text: &str) -> Result<T, serde_json::Error> {
    serde_json::from_str(text).or_else(|_| serde_json::from_str(&strip_jsonc(text)))
}

/// Zero-copy JSON object key: borrows directly from the input `&str` when
/// unescaped, allocating only if the key contains JSON escape sequences.
pub(super) struct BorrowedKey<'de>(pub(super) std::borrow::Cow<'de, str>);

impl<'de> Deserialize<'de> for BorrowedKey<'de> {
    #[inline]
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = BorrowedKey<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a JSON object key")
            }
            #[inline]
            fn visit_borrowed_str<E: de::Error>(self, v: &'de str) -> Result<Self::Value, E> {
                Ok(BorrowedKey(std::borrow::Cow::Borrowed(v)))
            }
            #[inline]
            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(BorrowedKey(std::borrow::Cow::Owned(v.to_owned())))
            }
            #[inline]
            fn visit_string<E: de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(BorrowedKey(std::borrow::Cow::Owned(v)))
            }
        }
        deserializer.deserialize_str(V)
    }
}

/// Macro generating the non-map `Visitor` methods so a valid non-object JSON
/// value (array, scalar, null) drains cleanly and returns `Default::default()`,
/// matching `serde_json::from_str::<Value>(text).ok()` followed by `.get(...)`.
macro_rules! ignore_non_map {
    () => {
        fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
            Ok(Self::Value::default())
        }
        fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
            Ok(Self::Value::default())
        }
        fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
            Ok(Self::Value::default())
        }
        fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
            Ok(Self::Value::default())
        }
        fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
            Ok(Self::Value::default())
        }
        fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
            Ok(Self::Value::default())
        }
        fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
            Ok(Self::Value::default())
        }
        fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
            while seq.next_element::<IgnoredAny>()?.is_some() {}
            Ok(Self::Value::default())
        }
    };
}

/// A tri/quad-state JSON boolean field that distinguishes missing, null, bool,
/// and other valid JSON types without building a `Value` DOM.
#[derive(Clone, Copy, Default, PartialEq, Eq)]
pub(super) enum OptBool {
    #[default]
    Missing,
    Null,
    Bool(bool),
    Other,
}

impl<'de> Deserialize<'de> for OptBool {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = OptBool;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_bool<E: de::Error>(self, v: bool) -> Result<OptBool, E> {
                Ok(OptBool::Bool(v))
            }
            fn visit_unit<E: de::Error>(self) -> Result<OptBool, E> {
                Ok(OptBool::Null)
            }
            fn visit_none<E: de::Error>(self) -> Result<OptBool, E> {
                Ok(OptBool::Null)
            }
            fn visit_i64<E: de::Error>(self, _: i64) -> Result<OptBool, E> {
                Ok(OptBool::Other)
            }
            fn visit_u64<E: de::Error>(self, _: u64) -> Result<OptBool, E> {
                Ok(OptBool::Other)
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<OptBool, E> {
                Ok(OptBool::Other)
            }
            fn visit_str<E: de::Error>(self, _: &str) -> Result<OptBool, E> {
                Ok(OptBool::Other)
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<OptBool, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(OptBool::Other)
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<OptBool, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(OptBool::Other)
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
pub(super) struct OptU64(pub(super) Option<u64>);

impl<'de> Deserialize<'de> for OptU64 {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = OptU64;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_u64<E: de::Error>(self, v: u64) -> Result<OptU64, E> {
                Ok(OptU64(Some(v)))
            }
            fn visit_i64<E: de::Error>(self, v: i64) -> Result<OptU64, E> {
                Ok(OptU64(u64::try_from(v).ok()))
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<OptU64, E> {
                Ok(OptU64(None))
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<OptU64, E> {
                Ok(OptU64(None))
            }
            fn visit_str<E: de::Error>(self, _: &str) -> Result<OptU64, E> {
                Ok(OptU64(None))
            }
            fn visit_unit<E: de::Error>(self) -> Result<OptU64, E> {
                Ok(OptU64(None))
            }
            fn visit_none<E: de::Error>(self) -> Result<OptU64, E> {
                Ok(OptU64(None))
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<OptU64, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(OptU64(None))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<OptU64, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(OptU64(None))
            }
        }
        deserializer.deserialize_any(V)
    }
}
