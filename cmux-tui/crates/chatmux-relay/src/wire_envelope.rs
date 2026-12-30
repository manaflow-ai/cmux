use std::borrow::Cow;
use std::fmt;

use serde::Deserialize;
use serde::de::{self, Deserializer, IgnoredAny, MapAccess, Visitor};

macro_rules! ignore_non_matching_json {
    ($out:ident, $($method:ident($ty:ty)),* $(,)?) => {
        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { f.write_str("any JSON") }
        $(fn $method<E>(self, _: $ty) -> Result<Self::Value, E> { Ok($out(None)) })*
        fn visit_unit<E>(self) -> Result<Self::Value, E> { Ok($out(None)) }
        fn visit_none<E>(self) -> Result<Self::Value, E> { Ok($out(None)) }
        fn visit_seq<A: de::SeqAccess<'de>>(self, mut s: A) -> Result<Self::Value, A::Error> {
            while s.next_element::<IgnoredAny>()?.is_some() {}
            Ok($out(None))
        }
        fn visit_map<A: MapAccess<'de>>(self, mut m: A) -> Result<Self::Value, A::Error> {
            while m.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
            Ok($out(None))
        }
    };
}

struct MaybeU64(Option<u64>);

impl<'de> Deserialize<'de> for MaybeU64 {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = MaybeU64;
            fn visit_u64<E>(self, v: u64) -> Result<Self::Value, E> {
                Ok(MaybeU64(Some(v)))
            }
            ignore_non_matching_json!(
                MaybeU64,
                visit_i64(i64),
                visit_f64(f64),
                visit_bool(bool),
                visit_str(&str)
            );
        }
        deserializer.deserialize_any(V)
    }
}

struct MaybeString(Option<String>);

impl<'de> Deserialize<'de> for MaybeString {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = MaybeString;
            fn visit_str<E>(self, v: &str) -> Result<Self::Value, E> {
                Ok(MaybeString(Some(v.to_owned())))
            }
            fn visit_string<E>(self, v: String) -> Result<Self::Value, E> {
                Ok(MaybeString(Some(v)))
            }
            ignore_non_matching_json!(
                MaybeString,
                visit_u64(u64),
                visit_i64(i64),
                visit_f64(f64),
                visit_bool(bool)
            );
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
pub(super) struct WireEnvelope {
    pub(super) frame_type: Option<String>,
    pub(super) version: Option<u64>,
    pub(super) heartbeat_interval_ms: Option<u64>,
    pub(super) relay_protocol_version: Option<u64>,
    pub(super) machine_name: Option<String>,
    pub(super) scope: Option<String>,
    pub(super) trust: Option<String>,
    pub(super) owner_user_id: Option<String>,
    pub(super) managed_session_token: Option<String>,
    pub(super) min_version: Option<u64>,
    pub(super) message: Option<String>,
    pub(super) code: Option<String>,
}

impl<'de> Deserialize<'de> for WireEnvelope {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct EnvVisitor;
        impl<'de> Visitor<'de> for EnvVisitor {
            type Value = WireEnvelope;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a relay server frame JSON object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut env = WireEnvelope::default();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "type" => env.frame_type = map.next_value::<MaybeString>()?.0,
                        "version" => env.version = map.next_value::<MaybeU64>()?.0,
                        "heartbeatIntervalMs" => {
                            env.heartbeat_interval_ms = map.next_value::<MaybeU64>()?.0;
                        }
                        "relayProtocolVersion" => {
                            env.relay_protocol_version = map.next_value::<MaybeU64>()?.0;
                        }
                        "machineName" => env.machine_name = map.next_value::<MaybeString>()?.0,
                        "scope" => env.scope = map.next_value::<MaybeString>()?.0,
                        "trust" => env.trust = map.next_value::<MaybeString>()?.0,
                        "ownerUserId" => env.owner_user_id = map.next_value::<MaybeString>()?.0,
                        "managedSessionToken" => {
                            env.managed_session_token = map.next_value::<MaybeString>()?.0;
                        }
                        "minVersion" => env.min_version = map.next_value::<MaybeU64>()?.0,
                        "message" => env.message = map.next_value::<MaybeString>()?.0,
                        "code" => env.code = map.next_value::<MaybeString>()?.0,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(env)
            }
        }
        deserializer.deserialize_map(EnvVisitor)
    }
}
