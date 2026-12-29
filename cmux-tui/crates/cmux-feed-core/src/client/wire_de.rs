//! Lenient zero-DOM serde deserializers shared by feed wire frames and GitHub
//! polling answers.

use std::borrow::Cow;
use std::fmt;

use serde::de::{IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde::{Deserialize, Deserializer};
use serde_json::{Map, Value};

use super::item::{
    FeedItem, Poster, Priority, State, is_poster_kind, is_valid_cancel, is_valid_object_row,
    is_valid_record, whole_ms,
};

/// Zero-copy JSON object key: borrows directly from the input slice when no
/// escape decoding is needed, avoiding a heap `String` allocation per key.
pub(crate) struct KeyStr<'de>(pub(crate) Cow<'de, str>);

impl<'de> Deserialize<'de> for KeyStr<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Cow<'de, str>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a string key")
            }
            fn visit_borrowed_str<E>(self, v: &'de str) -> Result<Self::Value, E> {
                Ok(Cow::Borrowed(v))
            }
            fn visit_str<E>(self, v: &str) -> Result<Self::Value, E> {
                Ok(Cow::Owned(v.to_owned()))
            }
            fn visit_string<E>(self, v: String) -> Result<Self::Value, E> {
                Ok(Cow::Owned(v))
            }
        }
        Ok(Self(deserializer.deserialize_str(V)?))
    }
}

/// Generates lenient `serde::de::Visitor` fallback methods for JSON token kinds
/// that a field ignores without failing deserialization.
macro_rules! lenient_ignore {
    ($default:expr; $($kind:ident),+ $(,)?) => {
        $(lenient_ignore!(@one $default, $kind);)+
    };
    (@one $d:expr, bool) => { fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> { Ok($d) } };
    (@one $d:expr, i64) => { fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> { Ok($d) } };
    (@one $d:expr, u64) => { fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> { Ok($d) } };
    (@one $d:expr, f64) => { fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> { Ok($d) } };
    (@one $d:expr, str) => { fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> { Ok($d) } };
    (@one $d:expr, unit) => {
        fn visit_unit<E>(self) -> Result<Self::Value, E> { Ok($d) }
        fn visit_none<E>(self) -> Result<Self::Value, E> { Ok($d) }
    };
    (@one $d:expr, seq) => {
        fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
            while seq.next_element::<IgnoredAny>()?.is_some() {}
            Ok($d)
        }
    };
    (@one $d:expr, map) => {
        fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
            Ok($d)
        }
    };
}
pub(crate) use lenient_ignore;

/// Lenient streaming wrappers that accept any JSON token without failing and
/// discard wrong-typed values in flight (matching `FeedItem::from_value`).
pub(crate) struct LenientString(pub(crate) Option<String>);

impl<'de> Deserialize<'de> for LenientString {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Option<String>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any json value")
            }
            fn visit_str<E>(self, v: &str) -> Result<Self::Value, E> {
                Ok(Some(v.to_owned()))
            }
            fn visit_string<E>(self, v: String) -> Result<Self::Value, E> {
                Ok(Some(v))
            }
            lenient_ignore!(None; bool, i64, u64, f64, unit, seq, map);
        }
        Ok(Self(deserializer.deserialize_any(V)?))
    }
}

pub(crate) struct LenientI64(pub(crate) Option<i64>);

impl<'de> Deserialize<'de> for LenientI64 {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Option<i64>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any json value")
            }
            fn visit_i64<E>(self, v: i64) -> Result<Self::Value, E> {
                Ok(Some(v))
            }
            fn visit_u64<E>(self, v: u64) -> Result<Self::Value, E> {
                Ok(i64::try_from(v).ok())
            }
            lenient_ignore!(None; f64, bool, str, unit, seq, map);
        }
        Ok(Self(deserializer.deserialize_any(V)?))
    }
}

struct LenientMs(Option<i64>);

impl<'de> Deserialize<'de> for LenientMs {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Option<i64>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any json value")
            }
            fn visit_i64<E>(self, v: i64) -> Result<Self::Value, E> {
                Ok(Some(v))
            }
            fn visit_u64<E>(self, v: u64) -> Result<Self::Value, E> {
                Ok(i64::try_from(v).ok().or_else(|| whole_ms(v as f64)))
            }
            fn visit_f64<E>(self, v: f64) -> Result<Self::Value, E> {
                Ok(whole_ms(v))
            }
            lenient_ignore!(None; bool, str, unit, seq, map);
        }
        Ok(Self(deserializer.deserialize_any(V)?))
    }
}

struct LenientMap(Option<Map<String, Value>>);

impl<'de> Deserialize<'de> for LenientMap {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Option<Map<String, Value>>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any json value")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = Map::new();
                while let Some((k, v)) = map.next_entry::<String, Value>()? {
                    out.insert(k, v);
                }
                Ok(Some(out))
            }
            lenient_ignore!(None; bool, i64, u64, f64, str, unit, seq);
        }
        Ok(Self(deserializer.deserialize_any(V)?))
    }
}

struct LenientObjectRows(Vec<Value>);

impl<'de> Deserialize<'de> for LenientObjectRows {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Vec<Value>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any json value")
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut out = Vec::new();
                while let Some(row) = seq.next_element::<Value>()? {
                    if is_valid_object_row(&row) {
                        out.push(row);
                    }
                }
                Ok(out)
            }
            lenient_ignore!(Vec::new(); bool, i64, u64, f64, str, unit, map);
        }
        Ok(Self(deserializer.deserialize_any(V)?))
    }
}

struct LenientPoster(Option<Poster>);

impl<'de> Deserialize<'de> for LenientPoster {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Option<Poster>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any json value")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut kind = None;
                let mut label = None;
                let mut harness = None;
                let mut scope = None;
                let mut extra = Map::new();
                while let Some(KeyStr(key)) = map.next_key::<KeyStr<'de>>()? {
                    match key.as_ref() {
                        "kind" => kind = map.next_value::<LenientString>()?.0,
                        "label" => label = map.next_value::<LenientString>()?.0,
                        "harness" => harness = map.next_value::<LenientString>()?.0,
                        "scope" => scope = map.next_value::<LenientString>()?.0,
                        _ => {
                            extra.insert(key.into_owned(), map.next_value::<Value>()?);
                        }
                    }
                }
                let kind = match kind {
                    Some(s) if is_poster_kind(&s) => s,
                    _ => "agent".to_owned(),
                };
                Ok(Some(Poster { kind, label: label.unwrap_or_default(), harness, scope, extra }))
            }
            lenient_ignore!(None; bool, i64, u64, f64, str, unit, seq);
        }
        Ok(Self(deserializer.deserialize_any(V)?))
    }
}

/// Lenient streaming `FeedItem` wrapper that returns `None` for non-objects or
/// items missing required fields instead of failing the enclosing container.
pub(crate) struct LenientFeedItem(pub(crate) Option<FeedItem>);

impl<'de> Deserialize<'de> for LenientFeedItem {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Option<FeedItem>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a feed item object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let (mut id, mut home, mut kind, mut title, mut body) =
                    (None, None, None, None, None);
                let (mut prompt, mut priority, mut dedupe_key, mut thread, mut context) =
                    (None, None, None, None, None);
                let (mut attachments, mut actions, mut expires_at, mut poster, mut state) =
                    (None, None, None, None, None);
                let (mut answer, mut cancel, mut read_at, mut seen_at, mut archived_at) =
                    (None, None, None, None, None);
                let (mut snoozed_until, mut count, mut revision, mut created_at, mut updated_at) =
                    (None, None, None, None, None);
                let mut closed_at = None;
                let mut extra = Map::new();

                while let Some(KeyStr(key)) = map.next_key::<KeyStr<'de>>()? {
                    match key.as_ref() {
                        "id" => id = map.next_value::<LenientString>()?.0,
                        "home" => home = map.next_value::<LenientString>()?.0,
                        "type" => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                        "kind" => kind = map.next_value::<LenientString>()?.0,
                        "title" => title = map.next_value::<LenientString>()?.0,
                        "body" => body = map.next_value::<LenientString>()?.0,
                        "prompt" => prompt = map.next_value::<LenientMap>()?.0,
                        "priority" => priority = map.next_value::<LenientString>()?.0,
                        "dedupe_key" => dedupe_key = map.next_value::<LenientString>()?.0,
                        "thread" => thread = map.next_value::<LenientString>()?.0,
                        "context" => context = map.next_value::<LenientMap>()?.0,
                        "attachments" => {
                            attachments = Some(map.next_value::<LenientObjectRows>()?.0);
                        }
                        "actions" => actions = Some(map.next_value::<LenientObjectRows>()?.0),
                        "expires_at" => expires_at = map.next_value::<LenientMs>()?.0,
                        "poster" => poster = map.next_value::<LenientPoster>()?.0,
                        "state" => state = map.next_value::<LenientString>()?.0,
                        "answer" => {
                            answer = map
                                .next_value::<LenientMap>()?
                                .0
                                .map(Value::Object)
                                .filter(is_valid_record);
                        }
                        "cancel" => {
                            cancel = map
                                .next_value::<LenientMap>()?
                                .0
                                .map(Value::Object)
                                .filter(is_valid_cancel);
                        }
                        "read_at" => read_at = map.next_value::<LenientMs>()?.0,
                        "seen_at" => seen_at = map.next_value::<LenientMs>()?.0,
                        "archived_at" => archived_at = map.next_value::<LenientMs>()?.0,
                        "snoozed_until" => snoozed_until = map.next_value::<LenientMs>()?.0,
                        "count" => count = map.next_value::<LenientI64>()?.0,
                        "revision" => revision = map.next_value::<LenientI64>()?.0,
                        "created_at" => created_at = map.next_value::<LenientMs>()?.0,
                        "updated_at" => updated_at = map.next_value::<LenientMs>()?.0,
                        "closed_at" => closed_at = map.next_value::<LenientMs>()?.0,
                        _ => {
                            extra.insert(key.into_owned(), map.next_value::<Value>()?);
                        }
                    }
                }
                let (Some(id), Some(title), Some(poster), Some(created_at)) =
                    (id, title, poster, created_at)
                else {
                    return Ok(None);
                };
                let kind = kind.unwrap_or_else(|| "notice".to_owned());
                let priority = priority
                    .as_deref()
                    .and_then(Priority::parse)
                    .unwrap_or_else(|| Priority::default_for(&kind));
                let state = state.as_deref().map_or(State::Open, State::parse);
                Ok(Some(FeedItem {
                    id,
                    home: home.unwrap_or_else(|| "cloud".to_owned()),
                    title,
                    body: body.unwrap_or_default(),
                    prompt: Value::Object(prompt.unwrap_or_default()),
                    priority,
                    dedupe_key,
                    thread,
                    context: context.unwrap_or_default(),
                    attachments: attachments.unwrap_or_default(),
                    actions: actions.unwrap_or_default(),
                    expires_at,
                    poster,
                    state,
                    answer,
                    cancel,
                    read_at,
                    seen_at,
                    archived_at,
                    snoozed_until,
                    count: count.unwrap_or(1),
                    revision: revision.unwrap_or(1),
                    created_at,
                    updated_at: updated_at.unwrap_or(created_at),
                    closed_at,
                    kind,
                    extra,
                }))
            }
            lenient_ignore!(None; bool, i64, u64, f64, str, unit, seq);
        }
        Ok(Self(deserializer.deserialize_any(V)?))
    }
}
