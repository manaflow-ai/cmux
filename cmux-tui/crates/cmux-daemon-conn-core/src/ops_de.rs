//! Zero-DOM streaming deserializers for [`crate::ops_bytes`].
//!
//! These match the lenient field extraction of `serde_json::Value::get`
//! without building intermediate `Value` maps or arrays.

use crate::idle;
use crate::ops::{END_TERMINALS_KEEP_LAYOUT, TAB_RESTART_KEPT_LAYOUT};
use serde::Deserialize as _;
use serde::de::{self, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};
use std::borrow::Cow;
use std::fmt;

macro_rules! ignore_scalars {
    ($ret:expr; bool) => {
        fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> { Ok($ret) }
    };
    ($ret:expr; ints) => {
        fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> { Ok($ret) }
        fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> { Ok($ret) }
    };
    ($ret:expr; f64) => {
        fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> { Ok($ret) }
    };
    ($ret:expr; str) => {
        fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> { Ok($ret) }
    };
    ($ret:expr; unit) => {
        fn visit_unit<E>(self) -> Result<Self::Value, E> { Ok($ret) }
    };
    ($ret:expr; seq) => {
        fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
            while seq.next_element::<IgnoredAny>()?.is_some() {}
            Ok($ret)
        }
    };
    ($ret:expr; map) => {
        fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
            Ok($ret)
        }
    };
    ($ret:expr; $($kind:ident),+ $(,)?) => {
        $(ignore_scalars!($ret; $kind);)+
    };
}

macro_rules! expect_any {
    () => {
        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("any JSON value")
        }
    };
}

pub(crate) struct LenientBool<const DEFAULT: bool>(pub bool);

impl<const DEFAULT: bool> Default for LenientBool<DEFAULT> {
    fn default() -> Self {
        Self(DEFAULT)
    }
}

impl<'de, const DEFAULT: bool> serde::Deserialize<'de> for LenientBool<DEFAULT> {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V<const DEF: bool>;
        impl<'de, const DEF: bool> Visitor<'de> for V<DEF> {
            type Value = LenientBool<DEF>;
            expect_any!();
            fn visit_bool<E>(self, v: bool) -> Result<Self::Value, E> {
                Ok(LenientBool(v))
            }
            ignore_scalars!(LenientBool(DEF); ints, f64, str, unit, seq, map);
        }
        d.deserialize_any(V::<DEFAULT>)
    }
}

#[derive(Default)]
pub(crate) struct LenientOptStr<'a>(pub Option<Cow<'a, str>>);

impl<'de: 'a, 'a> serde::Deserialize<'de> for LenientOptStr<'a> {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = LenientOptStr<'de>;
            expect_any!();
            fn visit_borrowed_str<E>(self, v: &'de str) -> Result<Self::Value, E> {
                Ok(LenientOptStr(Some(Cow::Borrowed(v))))
            }
            fn visit_str<E>(self, v: &str) -> Result<Self::Value, E> {
                Ok(LenientOptStr(Some(Cow::Owned(v.to_owned()))))
            }
            fn visit_string<E>(self, v: String) -> Result<Self::Value, E> {
                Ok(LenientOptStr(Some(Cow::Owned(v))))
            }
            ignore_scalars!(LenientOptStr(None); bool, ints, f64, unit, seq, map);
        }
        let LenientOptStr(inner) = d.deserialize_any(V)?;
        Ok(LenientOptStr(inner))
    }
}

#[derive(Default)]
pub(crate) struct LenientOptU64(pub Option<u64>);

impl<'de> serde::Deserialize<'de> for LenientOptU64 {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = LenientOptU64;
            expect_any!();
            fn visit_u64<E>(self, v: u64) -> Result<Self::Value, E> {
                Ok(LenientOptU64(Some(v)))
            }
            fn visit_i64<E>(self, v: i64) -> Result<Self::Value, E> {
                Ok(LenientOptU64(u64::try_from(v).ok()))
            }
            ignore_scalars!(LenientOptU64(None); bool, f64, str, unit, seq, map);
        }
        d.deserialize_any(V)
    }
}

#[derive(Default)]
pub(crate) struct LenientOptF64(pub Option<f64>);

impl<'de> serde::Deserialize<'de> for LenientOptF64 {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = LenientOptF64;
            expect_any!();
            fn visit_f64<E>(self, v: f64) -> Result<Self::Value, E> {
                Ok(LenientOptF64(Some(v)))
            }
            fn visit_i64<E>(self, v: i64) -> Result<Self::Value, E> {
                Ok(LenientOptF64(Some(v as f64)))
            }
            fn visit_u64<E>(self, v: u64) -> Result<Self::Value, E> {
                Ok(LenientOptF64(Some(v as f64)))
            }
            ignore_scalars!(LenientOptF64(None); bool, str, unit, seq, map);
        }
        d.deserialize_any(V)
    }
}

pub(crate) fn opt_strings<'de, D: Deserializer<'de>>(d: D) -> Result<Vec<String>, D::Error> {
    Ok(Option::<Vec<String>>::deserialize(d)?.unwrap_or_default())
}

/// Streaming accumulator for `owner_idle_clients`: scans client objects directly
/// without constructing `serde_json::Value`.
#[derive(Default)]
pub(crate) struct StreamingClients {
    pub busy: bool,
    pub min_connected: Option<f64>,
}

struct ConnectedSeconds(f64);

impl<'de> serde::Deserialize<'de> for ConnectedSeconds {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = ConnectedSeconds;
            expect_any!();
            fn visit_str<E>(self, v: &str) -> Result<Self::Value, E> {
                Ok(ConnectedSeconds(v.trim().parse::<f64>().unwrap_or(0.0)))
            }
            fn visit_f64<E>(self, v: f64) -> Result<Self::Value, E> {
                Ok(ConnectedSeconds(v))
            }
            fn visit_i64<E>(self, v: i64) -> Result<Self::Value, E> {
                Ok(ConnectedSeconds(v as f64))
            }
            fn visit_u64<E>(self, v: u64) -> Result<Self::Value, E> {
                Ok(ConnectedSeconds(v as f64))
            }
            ignore_scalars!(ConnectedSeconds(0.0); bool, unit, seq, map);
        }
        d.deserialize_any(V)
    }
}

enum ClientEntry {
    SkipSelf,
    Busy,
    OtherKind,
    Kindless(f64),
}

impl<'de> serde::Deserialize<'de> for ClientEntry {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = ClientEntry;
            expect_any!();
            ignore_scalars!(ClientEntry::Busy; bool, ints, f64, str, unit, seq);
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let (mut is_self, mut is_unix, mut kind_state, mut connected) =
                    (false, false, 0u8, 0.0f64);
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "self" => is_self = map.next_value::<LenientBool<false>>()?.0,
                        "transport" => {
                            is_unix = map.next_value::<LenientOptStr<'de>>()?.0.as_deref()
                                == Some("unix");
                        }
                        "client_kind" => {
                            kind_state = match map.next_value::<LenientOptStr<'de>>()?.0.as_deref()
                            {
                                None => 0,
                                Some(s) if idle::BUSY_CLIENT_KINDS.contains(&s) => 1,
                                Some(_) => 2,
                            };
                        }
                        "connected_seconds" => connected = map.next_value::<ConnectedSeconds>()?.0,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                if is_self {
                    Ok(ClientEntry::SkipSelf)
                } else if !is_unix || kind_state == 1 {
                    Ok(ClientEntry::Busy)
                } else if kind_state == 2 {
                    Ok(ClientEntry::OtherKind)
                } else {
                    Ok(ClientEntry::Kindless(connected))
                }
            }
        }
        d.deserialize_any(V)
    }
}

impl<'de> serde::Deserialize<'de> for StreamingClients {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = StreamingClients;
            expect_any!();
            ignore_scalars!(StreamingClients::default(); bool, ints, f64, str, unit, map);
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut acc = StreamingClients::default();
                while let Some(entry) = seq.next_element::<ClientEntry>()? {
                    match entry {
                        ClientEntry::SkipSelf | ClientEntry::OtherKind => {}
                        ClientEntry::Busy => {
                            acc.busy = true;
                            while seq.next_element::<IgnoredAny>()?.is_some() {}
                            break;
                        }
                        ClientEntry::Kindless(c) if !c.is_nan() => {
                            acc.min_connected = Some(acc.min_connected.map_or(c, |m| m.min(c)));
                        }
                        ClientEntry::Kindless(_) => {}
                    }
                }
                Ok(acc)
            }
        }
        d.deserialize_any(V)
    }
}

/// Streaming collector for `owner_idle_conversations`.
pub(crate) struct StreamingConversations(pub Option<Vec<String>>);

impl Default for StreamingConversations {
    fn default() -> Self {
        Self(Some(Vec::new()))
    }
}

struct ConvId(Option<String>);

impl<'de> serde::Deserialize<'de> for ConvId {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = ConvId;
            expect_any!();
            ignore_scalars!(ConvId(None); bool, ints, f64, str, unit, seq);
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut id = None;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    if key == "id" {
                        id = map.next_value::<LenientOptStr<'de>>()?.0.map(Cow::into_owned);
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(ConvId(id))
            }
        }
        d.deserialize_any(V)
    }
}

impl<'de> serde::Deserialize<'de> for StreamingConversations {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = StreamingConversations;
            expect_any!();
            ignore_scalars!(StreamingConversations::default(); bool, ints, f64, str, unit, map);
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut ids = Vec::with_capacity(seq.size_hint().unwrap_or(0));
                while let Some(ConvId(maybe)) = seq.next_element::<ConvId>()? {
                    match maybe {
                        Some(id) => ids.push(id),
                        None => {
                            while seq.next_element::<IgnoredAny>()?.is_some() {}
                            return Ok(StreamingConversations(None));
                        }
                    }
                }
                Ok(StreamingConversations(Some(ids)))
            }
        }
        d.deserialize_any(V)
    }
}

/// Streaming checker for `owner_idle_typing` (`snapshot.typing == []`).
#[derive(Default)]
pub(crate) struct StreamingTypingSnapshot(pub bool);

struct EmptyArrayCheck(bool);

impl<'de> serde::Deserialize<'de> for EmptyArrayCheck {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = EmptyArrayCheck;
            expect_any!();
            ignore_scalars!(EmptyArrayCheck(false); bool, ints, f64, str, unit, map);
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let empty = seq.next_element::<IgnoredAny>()?.is_none();
                if !empty {
                    while seq.next_element::<IgnoredAny>()?.is_some() {}
                }
                Ok(EmptyArrayCheck(empty))
            }
        }
        d.deserialize_any(V)
    }
}

impl<'de> serde::Deserialize<'de> for StreamingTypingSnapshot {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = StreamingTypingSnapshot;
            expect_any!();
            ignore_scalars!(StreamingTypingSnapshot(false); bool, ints, f64, str, unit, seq);
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut idle = false;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    if key == "typing" {
                        idle = map.next_value::<EmptyArrayCheck>()?.0;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(StreamingTypingSnapshot(idle))
            }
        }
        d.deserialize_any(V)
    }
}

/// Streaming validator/matcher for `session_ending_keeps_layout` capabilities.
#[derive(Default)]
pub(crate) struct StreamingLayoutCaps(pub bool);

impl<'de> serde::Deserialize<'de> for StreamingLayoutCaps {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = StreamingLayoutCaps;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a sequence of capability strings or null")
            }
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(StreamingLayoutCaps(false))
            }
            fn visit_none<E>(self) -> Result<Self::Value, E> {
                Ok(StreamingLayoutCaps(false))
            }
            fn visit_some<D2: Deserializer<'de>>(self, d: D2) -> Result<Self::Value, D2::Error> {
                d.deserialize_seq(SeqV)
            }
            fn visit_seq<A: SeqAccess<'de>>(self, seq: A) -> Result<Self::Value, A::Error> {
                SeqV.visit_seq(seq)
            }
        }
        struct SeqV;
        impl<'de> Visitor<'de> for SeqV {
            type Value = StreamingLayoutCaps;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a sequence of capability strings")
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let (mut has_end, mut has_restart) = (false, false);
                while let Some(cap) = seq.next_element::<Cow<'de, str>>()? {
                    if cap == END_TERMINALS_KEEP_LAYOUT {
                        has_end = true;
                    } else if cap == TAB_RESTART_KEPT_LAYOUT {
                        has_restart = true;
                    }
                }
                Ok(StreamingLayoutCaps(has_end && has_restart))
            }
        }
        d.deserialize_option(V).map_err(de::Error::custom)
    }
}
