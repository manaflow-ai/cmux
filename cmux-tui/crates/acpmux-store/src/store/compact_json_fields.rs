//! Zero-allocation streaming field extractors over canonical compact JSON.

use serde::Deserializer;
use serde::de::{Deserialize, DeserializeSeed, IgnoredAny, MapAccess, SeqAccess, Visitor};

/// Zero-allocation object-key matcher: calls `deserialize_str` so borrowed keys never allocate.
struct KeyMatches<'a>(&'a str);

impl<'de> DeserializeSeed<'de> for KeyMatches<'_> {
    type Value = bool;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<bool, D::Error> {
        struct Visit<'a>(&'a str);
        impl<'de> Visitor<'de> for Visit<'_> {
            type Value = bool;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a JSON object key")
            }
            fn visit_borrowed_str<E>(self, v: &'de str) -> Result<bool, E> {
                Ok(v == self.0)
            }
            fn visit_str<E>(self, v: &str) -> Result<bool, E> {
                Ok(v == self.0)
            }
        }
        deserializer.deserialize_str(Visit(self.0))
    }
}

fn drain_seq<'de, A: SeqAccess<'de>>(mut seq: A) -> Result<(), A::Error> {
    while seq.next_element::<IgnoredAny>()?.is_some() {}
    Ok(())
}

fn drain_map<'de, A: MapAccess<'de>>(mut map: A) -> Result<(), A::Error> {
    while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
    Ok(())
}

macro_rules! ignore_json_values {
    ($ret:ty, $default:expr; $($kind:ident),* $(,)?) => {
        $(ignore_json_values!(@arm $ret, $default, $kind);)*
    };
    (@arm $ret:ty, $default:expr, bool) => {
        fn visit_bool<E>(self, _: bool) -> Result<$ret, E> { Ok($default) }
    };
    (@arm $ret:ty, $default:expr, i64) => {
        fn visit_i64<E>(self, _: i64) -> Result<$ret, E> { Ok($default) }
    };
    (@arm $ret:ty, $default:expr, u64) => {
        fn visit_u64<E>(self, _: u64) -> Result<$ret, E> { Ok($default) }
    };
    (@arm $ret:ty, $default:expr, f64) => {
        fn visit_f64<E>(self, _: f64) -> Result<$ret, E> { Ok($default) }
    };
    (@arm $ret:ty, $default:expr, str) => {
        fn visit_str<E>(self, _: &str) -> Result<$ret, E> { Ok($default) }
    };
    (@arm $ret:ty, $default:expr, unit) => {
        fn visit_unit<E>(self) -> Result<$ret, E> { Ok($default) }
    };
    (@arm $ret:ty, $default:expr, none) => {
        fn visit_none<E>(self) -> Result<$ret, E> { Ok($default) }
    };
    (@arm $ret:ty, $default:expr, seq) => {
        fn visit_seq<A: SeqAccess<'de>>(self, seq: A) -> Result<$ret, A::Error> {
            drain_seq(seq)?;
            Ok($default)
        }
    };
    (@arm $ret:ty, $default:expr, map) => {
        fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<$ret, A::Error> {
            drain_map(map)?;
            Ok($default)
        }
    };
}

struct PermissiveU64(Option<u64>);

impl<'de> Deserialize<'de> for PermissiveU64 {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct Visit;
        impl<'de> Visitor<'de> for Visit {
            type Value = PermissiveU64;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_u64<E>(self, v: u64) -> Result<PermissiveU64, E> {
                Ok(PermissiveU64(Some(v)))
            }
            fn visit_i64<E>(self, v: i64) -> Result<PermissiveU64, E> {
                Ok(PermissiveU64(u64::try_from(v).ok()))
            }
            ignore_json_values!(PermissiveU64, PermissiveU64(None); f64, bool, str, unit, none, seq, map);
        }
        deserializer.deserialize_any(Visit)
    }
}

struct PermissiveStr(Option<String>);

impl<'de> Deserialize<'de> for PermissiveStr {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct Visit;
        impl<'de> Visitor<'de> for Visit {
            type Value = PermissiveStr;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_str<E>(self, v: &str) -> Result<PermissiveStr, E> {
                Ok(PermissiveStr(Some(v.to_owned())))
            }
            fn visit_string<E>(self, v: String) -> Result<PermissiveStr, E> {
                Ok(PermissiveStr(Some(v)))
            }
            ignore_json_values!(PermissiveStr, PermissiveStr(None); u64, i64, f64, bool, unit, none, seq, map);
        }
        deserializer.deserialize_any(Visit)
    }
}

struct PermissiveStrEq<'a>(&'a str);

impl<'de> DeserializeSeed<'de> for PermissiveStrEq<'_> {
    type Value = bool;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<bool, D::Error> {
        struct Visit<'a>(&'a str);
        impl<'de> Visitor<'de> for Visit<'_> {
            type Value = bool;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_borrowed_str<E>(self, v: &'de str) -> Result<bool, E> {
                Ok(v == self.0)
            }
            fn visit_str<E>(self, v: &str) -> Result<bool, E> {
                Ok(v == self.0)
            }
            ignore_json_values!(bool, false; u64, i64, f64, bool, unit, none, seq, map);
        }
        deserializer.deserialize_any(Visit(self.0))
    }
}

pub(super) struct FieldU64<'a>(pub(super) &'a str);

impl<'de> DeserializeSeed<'de> for FieldU64<'_> {
    type Value = Option<u64>;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<Self::Value, D::Error> {
        struct Visit<'a>(&'a str);
        impl<'de> Visitor<'de> for Visit<'_> {
            type Value = Option<u64>;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a JSON object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut found = None;
                while let Some(matches) = map.next_key_seed(KeyMatches(self.0))? {
                    if matches {
                        found = map.next_value::<PermissiveU64>()?.0;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(found)
            }
        }
        deserializer.deserialize_map(Visit(self.0))
    }
}

pub(super) struct FieldStrEq<'a> {
    pub(super) key: &'a str,
    pub(super) expected: &'a str,
}

impl<'de> DeserializeSeed<'de> for FieldStrEq<'_> {
    type Value = bool;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<bool, D::Error> {
        struct Visit<'a> {
            key: &'a str,
            expected: &'a str,
        }
        impl<'de> Visitor<'de> for Visit<'_> {
            type Value = bool;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a JSON object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<bool, A::Error> {
                let mut matched = false;
                while let Some(key_match) = map.next_key_seed(KeyMatches(self.key))? {
                    if key_match {
                        matched = map.next_value_seed(PermissiveStrEq(self.expected))?;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(matched)
            }
        }
        deserializer.deserialize_map(Visit { key: self.key, expected: self.expected })
    }
}

pub(super) struct FieldStr<'a>(pub(super) &'a str);

impl<'de> DeserializeSeed<'de> for FieldStr<'_> {
    type Value = Option<String>;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<Self::Value, D::Error> {
        struct Visit<'a>(&'a str);
        impl<'de> Visitor<'de> for Visit<'_> {
            type Value = Option<String>;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a JSON object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut found = None;
                while let Some(matches) = map.next_key_seed(KeyMatches(self.0))? {
                    if matches {
                        found = map.next_value::<PermissiveStr>()?.0;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(found)
            }
        }
        deserializer.deserialize_map(Visit(self.0))
    }
}
