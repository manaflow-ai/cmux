//! Zero-allocation streaming `usage_limit_reached` check over [`CompactJson`].

use serde::Deserializer;
use serde::de::{Deserialize, DeserializeSeed, IgnoredAny, MapAccess, SeqAccess, Visitor};

use crate::store::CompactJson;

fn drain_seq<'de, A: SeqAccess<'de>>(mut s: A) -> Result<(), A::Error> {
    while s.next_element::<IgnoredAny>()?.is_some() {}
    Ok(())
}

fn drain_map<'de, A: MapAccess<'de>>(mut m: A) -> Result<(), A::Error> {
    while m.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
    Ok(())
}

macro_rules! ignore_other_json {
    ($ret:ty, $default:expr; $($kind:ident),* $(,)?) => {
        $(ignore_other_json!(@arm $ret, $default, $kind);)*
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
        fn visit_seq<A: SeqAccess<'de>>(self, s: A) -> Result<$ret, A::Error> {
            drain_seq(s)?;
            Ok($default)
        }
    };
    (@arm $ret:ty, $default:expr, map) => {
        fn visit_map<A: MapAccess<'de>>(self, m: A) -> Result<$ret, A::Error> {
            drain_map(m)?;
            Ok($default)
        }
    };
}

/// Permissive `f64` extractor matching `serde_json::Value::as_f64`.
struct PermissiveF64(Option<f64>);

impl<'de> Deserialize<'de> for PermissiveF64 {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = PermissiveF64;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_f64<E>(self, v: f64) -> Result<PermissiveF64, E> {
                Ok(PermissiveF64(Some(v)))
            }
            fn visit_i64<E>(self, v: i64) -> Result<PermissiveF64, E> {
                Ok(PermissiveF64(Some(v as f64)))
            }
            fn visit_u64<E>(self, v: u64) -> Result<PermissiveF64, E> {
                Ok(PermissiveF64(Some(v as f64)))
            }
            ignore_other_json!(PermissiveF64, PermissiveF64(None); bool, str, unit, none, seq, map);
        }
        d.deserialize_any(V)
    }
}

/// Permissive `i64` extractor matching `serde_json::Value::as_i64` (rejects floats & strings).
struct PermissiveI64(Option<i64>);

impl<'de> Deserialize<'de> for PermissiveI64 {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = PermissiveI64;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_i64<E>(self, v: i64) -> Result<PermissiveI64, E> {
                Ok(PermissiveI64(Some(v)))
            }
            fn visit_u64<E>(self, v: u64) -> Result<PermissiveI64, E> {
                Ok(PermissiveI64(i64::try_from(v).ok()))
            }
            ignore_other_json!(PermissiveI64, PermissiveI64(None); f64, bool, str, unit, none, seq, map);
        }
        d.deserialize_any(V)
    }
}

enum WindowKey {
    UsedPercent,
    ResetsAt,
    Other,
}

struct WindowKeySeed;
impl<'de> DeserializeSeed<'de> for WindowKeySeed {
    type Value = WindowKey;
    fn deserialize<D: Deserializer<'de>>(self, d: D) -> Result<WindowKey, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = WindowKey;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a window field key")
            }
            fn visit_borrowed_str<E>(self, v: &'de str) -> Result<WindowKey, E> {
                Ok(classify_window_key(v))
            }
            fn visit_str<E>(self, v: &str) -> Result<WindowKey, E> {
                Ok(classify_window_key(v))
            }
        }
        d.deserialize_str(V)
    }
}

fn classify_window_key(v: &str) -> WindowKey {
    match v {
        "usedPercent" => WindowKey::UsedPercent,
        "resetsAt" => WindowKey::ResetsAt,
        _ => WindowKey::Other,
    }
}

struct WindowSeed(i64);
impl<'de> DeserializeSeed<'de> for WindowSeed {
    type Value = bool;
    fn deserialize<D: Deserializer<'de>>(self, d: D) -> Result<bool, D::Error> {
        struct V(i64);
        impl<'de> Visitor<'de> for V {
            type Value = bool;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a window entry")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<bool, A::Error> {
                let (mut used_percent, mut resets_at) = (None, None);
                while let Some(key) = map.next_key_seed(WindowKeySeed)? {
                    match key {
                        WindowKey::UsedPercent => {
                            used_percent = map.next_value::<PermissiveF64>()?.0;
                        }
                        WindowKey::ResetsAt => {
                            resets_at = map.next_value::<PermissiveI64>()?.0;
                        }
                        WindowKey::Other => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(used_percent.is_some_and(|u| u >= 100.0)
                    && resets_at.is_none_or(|at| at > self.0))
            }
            ignore_other_json!(bool, false; bool, i64, u64, f64, str, unit, none, seq);
        }
        d.deserialize_any(V(self.0))
    }
}

struct WindowsSeed(i64);
impl<'de> DeserializeSeed<'de> for WindowsSeed {
    type Value = bool;
    fn deserialize<D: Deserializer<'de>>(self, d: D) -> Result<bool, D::Error> {
        struct V(i64);
        impl<'de> Visitor<'de> for V {
            type Value = bool;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a windows array")
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<bool, A::Error> {
                let mut reached = false;
                while let Some(elem) = seq.next_element_seed(WindowSeed(self.0))? {
                    reached |= elem;
                }
                Ok(reached)
            }
            ignore_other_json!(bool, false; bool, i64, u64, f64, str, unit, none, map);
        }
        d.deserialize_any(V(self.0))
    }
}

struct IsWindowsKey;
impl<'de> DeserializeSeed<'de> for IsWindowsKey {
    type Value = bool;
    fn deserialize<D: Deserializer<'de>>(self, d: D) -> Result<bool, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = bool;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a top-level key")
            }
            fn visit_borrowed_str<E>(self, v: &'de str) -> Result<bool, E> {
                Ok(v == "windows")
            }
            fn visit_str<E>(self, v: &str) -> Result<bool, E> {
                Ok(v == "windows")
            }
        }
        d.deserialize_str(V)
    }
}

struct RootSeed(i64);
impl<'de> DeserializeSeed<'de> for RootSeed {
    type Value = bool;
    fn deserialize<D: Deserializer<'de>>(self, d: D) -> Result<bool, D::Error> {
        struct V(i64);
        impl<'de> Visitor<'de> for V {
            type Value = bool;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a usageLimits object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<bool, A::Error> {
                let mut reached = false;
                while let Some(is_windows) = map.next_key_seed(IsWindowsKey)? {
                    if is_windows {
                        reached = map.next_value_seed(WindowsSeed(self.0))?;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(reached)
            }
            ignore_other_json!(bool, false; bool, i64, u64, f64, str, unit, none, seq);
        }
        d.deserialize_any(V(self.0))
    }
}

/// [`super::usage_limit_reached`] directly over a compact JSON payload with zero heap allocation
/// and exact `Value` parity: malformed/non-object entries in `windows`, wrong-typed fields (such
/// as `resetsAt: "soon"` or float `resetsAt: 2000.0`), and duplicate keys (last-wins) all behave
/// identically to [`super::usage_limit_reached`].
pub fn usage_limit_reached_compact(limits: Option<&CompactJson>, now_secs: i64) -> bool {
    let Some(limits) = limits else { return false };
    let mut de = serde_json::Deserializer::from_str(limits.as_str());
    RootSeed(now_secs).deserialize(&mut de).unwrap_or(false)
}
