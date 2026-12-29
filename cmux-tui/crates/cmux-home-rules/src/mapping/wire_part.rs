//! Zero-DOM order-independent `Deserialize` and `Serialize` for [`super::wire::Part`].
//!
//! Handles both `"type"`-first JSON and sorted-key / out-of-order JSON (such as Foundation's
//! `.sortedKeys` or `serde_json::Map` where `"text"`, `"session"`, `"title"`, `"url"` precede
//! `"type"`) without allocating an intermediate `serde_json::Map<String, Value>` for any known
//! variant (`text`, `work`, `attachment`, `link_preview`).
//!
//! Before `"type"` is observed, every pre-read field is accepted leniently via [`TypeValue`] (or
//! falls back directly to a `Map<String, Value>`), so unknown future parts with colliding field
//! names (e.g. `{"image": "https://...", "type": "image"}`) never fail to decode.

use super::wire::{Attachment, DerivedImage, LinkPreview, Part, TextRun};
use serde::de::{Error, IgnoredAny, MapAccess, Visitor};
use serde::ser::SerializeMap;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::{Map, Value};
use std::borrow::Cow;

enum TypeValue<'de> {
    Str(Cow<'de, str>),
    Null,
    Other(Value),
}

impl TypeValue<'_> {
    fn into_value(self) -> Value {
        match self {
            TypeValue::Str(s) => Value::String(s.into_owned()),
            TypeValue::Null => Value::Null,
            TypeValue::Other(v) => v,
        }
    }
}

impl<'de> Deserialize<'de> for TypeValue<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct TypeValueVisitor;
        impl<'de> Visitor<'de> for TypeValueVisitor {
            type Value = TypeValue<'de>;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_borrowed_str<E: Error>(self, v: &'de str) -> Result<Self::Value, E> {
                Ok(TypeValue::Str(Cow::Borrowed(v)))
            }
            fn visit_str<E: Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(TypeValue::Str(Cow::Owned(v.to_owned())))
            }
            fn visit_string<E: Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(TypeValue::Str(Cow::Owned(v)))
            }
            fn visit_bool<E: Error>(self, v: bool) -> Result<Self::Value, E> {
                Ok(TypeValue::Other(Value::Bool(v)))
            }
            fn visit_i64<E: Error>(self, v: i64) -> Result<Self::Value, E> {
                Ok(TypeValue::Other(Value::from(v)))
            }
            fn visit_u64<E: Error>(self, v: u64) -> Result<Self::Value, E> {
                Ok(TypeValue::Other(Value::from(v)))
            }
            fn visit_f64<E: Error>(self, v: f64) -> Result<Self::Value, E> {
                Ok(TypeValue::Other(
                    serde_json::Number::from_f64(v).map_or(Value::Null, Value::Number),
                ))
            }
            fn visit_unit<E: Error>(self) -> Result<Self::Value, E> {
                Ok(TypeValue::Null)
            }
            fn visit_none<E: Error>(self) -> Result<Self::Value, E> {
                Ok(TypeValue::Null)
            }
            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                let mut vec = Vec::new();
                while let Some(v) = seq.next_element::<Value>()? {
                    vec.push(v);
                }
                Ok(TypeValue::Other(Value::Array(vec)))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut m = Map::new();
                while let Some((k, v)) = map.next_entry::<String, Value>()? {
                    m.insert(k, v);
                }
                Ok(TypeValue::Other(Value::Object(m)))
            }
        }
        deserializer.deserialize_any(TypeValueVisitor)
    }
}

fn decode_part_from_map<E: Error>(mut fields: Map<String, Value>) -> Result<Part, E> {
    let kind = fields
        .get("type")
        .and_then(Value::as_str)
        .ok_or_else(|| E::custom("a part without a type"))?
        .to_string();
    let take = |map: &mut Map<String, Value>, name: &str| map.remove(name).unwrap_or(Value::Null);
    match kind.as_str() {
        "text" => {
            let text = serde_json::from_value(take(&mut fields, "text")).map_err(E::custom)?;
            let runs = match take(&mut fields, "runs") {
                Value::Null => Vec::new(),
                runs => serde_json::from_value(runs).map_err(E::custom)?,
            };
            Ok(Part::Text { text, runs })
        }
        "work" => Ok(Part::Work {
            session: serde_json::from_value(take(&mut fields, "session")).map_err(E::custom)?,
            host: serde_json::from_value(take(&mut fields, "host")).map_err(E::custom)?,
            status: serde_json::from_value(take(&mut fields, "status")).map_err(E::custom)?,
            preview: serde_json::from_value(take(&mut fields, "preview")).map_err(E::custom)?,
        }),
        "attachment" => {
            Ok(Part::Attachment(serde_json::from_value(Value::Object(fields)).map_err(E::custom)?))
        }
        "link_preview" => {
            Ok(Part::LinkPreview(serde_json::from_value(Value::Object(fields)).map_err(E::custom)?))
        }
        _ => Ok(Part::Unknown { kind, payload: Value::Object(fields) }),
    }
}

fn finish_map<'de, A: MapAccess<'de>>(
    mut fields: Map<String, Value>,
    map: &mut A,
) -> Result<Part, A::Error> {
    while let Some((k, v)) = map.next_entry::<String, Value>()? {
        fields.insert(k, v);
    }
    decode_part_from_map(fields)
}

/// Fast path when `"text"` arrives first (common in sorted-key JSON).
fn read_text_first<'de, A: MapAccess<'de>>(map: &mut A) -> Result<Part, A::Error> {
    let mut kind: Option<Cow<'de, str>> = None;
    let mut runs: Option<Vec<TextRun>> = None;
    let mut text = match map.next_value::<TypeValue<'de>>()? {
        TypeValue::Str(s) => Some(s.into_owned()),
        other => {
            let mut fields = Map::new();
            fields.insert("text".into(), other.into_value());
            return finish_map(fields, map);
        }
    };

    while let Some(k) = map.next_key::<Cow<'de, str>>()? {
        match k.as_ref() {
            "type" => {
                if kind.is_some() {
                    return Err(A::Error::duplicate_field("type"));
                }
                match map.next_value::<TypeValue<'de>>()? {
                    TypeValue::Str(s) if s.as_ref() == "text" => kind = Some(s),
                    other => {
                        let mut fields = Map::new();
                        if let Some(t) = text {
                            fields.insert("text".into(), Value::String(t));
                        }
                        fields.insert("type".into(), other.into_value());
                        return finish_map(fields, map);
                    }
                }
            }
            "text" => match map.next_value::<TypeValue<'de>>()? {
                TypeValue::Str(s) => text = Some(s.into_owned()),
                other => {
                    let mut fields = Map::new();
                    if let Some(kd) = kind {
                        fields.insert("type".into(), Value::String(kd.into_owned()));
                    }
                    fields.insert("text".into(), other.into_value());
                    return finish_map(fields, map);
                }
            },
            "runs" => {
                if kind.is_some() {
                    runs = map.next_value()?;
                } else {
                    let val = map.next_value::<Value>()?;
                    let mut fields = Map::new();
                    if let Some(t) = text {
                        fields.insert("text".into(), Value::String(t));
                    }
                    fields.insert("runs".into(), val);
                    return finish_map(fields, map);
                }
            }
            other_key => {
                if kind.is_some() {
                    let _ = map.next_value::<IgnoredAny>()?;
                } else {
                    let val = map.next_value::<Value>()?;
                    let mut fields = Map::new();
                    if let Some(t) = text {
                        fields.insert("text".into(), Value::String(t));
                    }
                    fields.insert(other_key.to_owned(), val);
                    return finish_map(fields, map);
                }
            }
        }
    }
    if kind.is_none() {
        return Err(A::Error::custom("a part without a type"));
    }
    let text = text.ok_or_else(|| A::Error::missing_field("text"))?;
    Ok(Part::Text { text, runs: runs.unwrap_or_default() })
}

/// Fast path when `"host"`, `"session"`, or `"status"` arrives first.
/// Every pre-`"type"` value is read leniently via `TypeValue` so unknown parts never error.
fn read_work_first<'de, A: MapAccess<'de>>(first_key: &str, map: &mut A) -> Result<Part, A::Error> {
    let mut kind: Option<Cow<'de, str>> = None;
    let mut session: Option<String> = None;
    let mut host: Option<String> = None;
    let mut status: Option<String> = None;
    let mut preview: Option<String> = None;
    let mut saw_host = false;
    let mut saw_preview = false;

    let rebuild = |kind: Option<Cow<'de, str>>,
                   session: Option<String>,
                   host: Option<String>,
                   saw_host: bool,
                   status: Option<String>,
                   preview: Option<String>,
                   saw_preview: bool| {
        let mut fields = Map::new();
        if let Some(kd) = kind {
            fields.insert("type".into(), Value::String(kd.into_owned()));
        }
        if let Some(s) = session {
            fields.insert("session".into(), Value::String(s));
        }
        if saw_host {
            fields.insert("host".into(), host.map_or(Value::Null, Value::String));
        }
        if let Some(st) = status {
            fields.insert("status".into(), Value::String(st));
        }
        if saw_preview {
            fields.insert("preview".into(), preview.map_or(Value::Null, Value::String));
        }
        fields
    };

    match first_key {
        "session" => match map.next_value::<TypeValue<'de>>()? {
            TypeValue::Str(s) => session = Some(s.into_owned()),
            other => {
                let mut f = Map::new();
                f.insert("session".into(), other.into_value());
                return finish_map(f, map);
            }
        },
        "host" => match map.next_value::<TypeValue<'de>>()? {
            TypeValue::Str(s) => {
                saw_host = true;
                host = Some(s.into_owned());
            }
            TypeValue::Null => {
                saw_host = true;
                host = None;
            }
            other => {
                let mut f = Map::new();
                f.insert("host".into(), other.into_value());
                return finish_map(f, map);
            }
        },
        "status" => match map.next_value::<TypeValue<'de>>()? {
            TypeValue::Str(s) => status = Some(s.into_owned()),
            other => {
                let mut f = Map::new();
                f.insert("status".into(), other.into_value());
                return finish_map(f, map);
            }
        },
        _ => {}
    }

    while let Some(k) = map.next_key::<Cow<'de, str>>()? {
        match k.as_ref() {
            "type" => {
                if kind.is_some() {
                    return Err(A::Error::duplicate_field("type"));
                }
                match map.next_value::<TypeValue<'de>>()? {
                    TypeValue::Str(s) if s.as_ref() == "work" => kind = Some(s),
                    other => {
                        let mut f =
                            rebuild(kind, session, host, saw_host, status, preview, saw_preview);
                        f.insert("type".into(), other.into_value());
                        return finish_map(f, map);
                    }
                }
            }
            "session" => match map.next_value::<TypeValue<'de>>()? {
                TypeValue::Str(s) => session = Some(s.into_owned()),
                other => {
                    let mut f =
                        rebuild(kind, session, host, saw_host, status, preview, saw_preview);
                    f.insert("session".into(), other.into_value());
                    return finish_map(f, map);
                }
            },
            "host" => match map.next_value::<TypeValue<'de>>()? {
                TypeValue::Str(s) => {
                    saw_host = true;
                    host = Some(s.into_owned());
                }
                TypeValue::Null => {
                    saw_host = true;
                    host = None;
                }
                other => {
                    let mut f =
                        rebuild(kind, session, host, saw_host, status, preview, saw_preview);
                    f.insert("host".into(), other.into_value());
                    return finish_map(f, map);
                }
            },
            "status" => match map.next_value::<TypeValue<'de>>()? {
                TypeValue::Str(s) => status = Some(s.into_owned()),
                other => {
                    let mut f =
                        rebuild(kind, session, host, saw_host, status, preview, saw_preview);
                    f.insert("status".into(), other.into_value());
                    return finish_map(f, map);
                }
            },
            "preview" => match map.next_value::<TypeValue<'de>>()? {
                TypeValue::Str(s) => {
                    saw_preview = true;
                    preview = Some(s.into_owned());
                }
                TypeValue::Null => {
                    saw_preview = true;
                    preview = None;
                }
                other => {
                    let mut f =
                        rebuild(kind, session, host, saw_host, status, preview, saw_preview);
                    f.insert("preview".into(), other.into_value());
                    return finish_map(f, map);
                }
            },
            other_key => {
                if kind.is_some() {
                    let _ = map.next_value::<IgnoredAny>()?;
                } else {
                    let val = map.next_value::<Value>()?;
                    let mut f =
                        rebuild(kind, session, host, saw_host, status, preview, saw_preview);
                    f.insert(other_key.to_owned(), val);
                    return finish_map(f, map);
                }
            }
        }
    }
    if kind.is_none() {
        return Err(A::Error::custom("a part without a type"));
    }
    Ok(Part::Work {
        session: session.ok_or_else(|| A::Error::missing_field("session"))?,
        host,
        status: status.ok_or_else(|| A::Error::missing_field("status"))?,
        preview,
    })
}

/// Fast path when `"site"`, `"title"`, or `"url"` arrives first.
/// Every pre-`"type"` value is read leniently via `TypeValue` (and `"image"` before `"type"` falls
/// back to the map), so unknown parts never fail to decode.
fn read_link_preview_first<'de, A: MapAccess<'de>>(
    first_key: &str,
    map: &mut A,
) -> Result<Part, A::Error> {
    let mut kind: Option<Cow<'de, str>> = None;
    let mut url: Option<String> = None;
    let mut title: Option<String> = None;
    let mut site: Option<String> = None;
    let mut image: Option<DerivedImage> = None;
    let mut saw_title = false;
    let mut saw_site = false;

    let rebuild = |kind: Option<Cow<'de, str>>,
                   url: Option<String>,
                   title: Option<String>,
                   saw_title: bool,
                   site: Option<String>,
                   saw_site: bool| {
        let mut fields = Map::new();
        if let Some(kd) = kind {
            fields.insert("type".into(), Value::String(kd.into_owned()));
        }
        if let Some(u) = url {
            fields.insert("url".into(), Value::String(u));
        }
        if saw_title {
            fields.insert("title".into(), title.map_or(Value::Null, Value::String));
        }
        if saw_site {
            fields.insert("site".into(), site.map_or(Value::Null, Value::String));
        }
        fields
    };

    match first_key {
        "url" => match map.next_value::<TypeValue<'de>>()? {
            TypeValue::Str(s) => url = Some(s.into_owned()),
            other => {
                let mut f = Map::new();
                f.insert("url".into(), other.into_value());
                return finish_map(f, map);
            }
        },
        "title" => match map.next_value::<TypeValue<'de>>()? {
            TypeValue::Str(s) => {
                saw_title = true;
                title = Some(s.into_owned());
            }
            TypeValue::Null => {
                saw_title = true;
                title = None;
            }
            other => {
                let mut f = Map::new();
                f.insert("title".into(), other.into_value());
                return finish_map(f, map);
            }
        },
        "site" => match map.next_value::<TypeValue<'de>>()? {
            TypeValue::Str(s) => {
                saw_site = true;
                site = Some(s.into_owned());
            }
            TypeValue::Null => {
                saw_site = true;
                site = None;
            }
            other => {
                let mut f = Map::new();
                f.insert("site".into(), other.into_value());
                return finish_map(f, map);
            }
        },
        _ => {}
    }

    while let Some(k) = map.next_key::<Cow<'de, str>>()? {
        match k.as_ref() {
            "type" => {
                if kind.is_some() {
                    return Err(A::Error::duplicate_field("type"));
                }
                match map.next_value::<TypeValue<'de>>()? {
                    TypeValue::Str(s) if s.as_ref() == "link_preview" => kind = Some(s),
                    other => {
                        let mut f = rebuild(kind, url, title, saw_title, site, saw_site);
                        f.insert("type".into(), other.into_value());
                        return finish_map(f, map);
                    }
                }
            }
            "url" => match map.next_value::<TypeValue<'de>>()? {
                TypeValue::Str(s) => url = Some(s.into_owned()),
                other => {
                    let mut f = rebuild(kind, url, title, saw_title, site, saw_site);
                    f.insert("url".into(), other.into_value());
                    return finish_map(f, map);
                }
            },
            "title" => match map.next_value::<TypeValue<'de>>()? {
                TypeValue::Str(s) => {
                    saw_title = true;
                    title = Some(s.into_owned());
                }
                TypeValue::Null => {
                    saw_title = true;
                    title = None;
                }
                other => {
                    let mut f = rebuild(kind, url, title, saw_title, site, saw_site);
                    f.insert("title".into(), other.into_value());
                    return finish_map(f, map);
                }
            },
            "site" => match map.next_value::<TypeValue<'de>>()? {
                TypeValue::Str(s) => {
                    saw_site = true;
                    site = Some(s.into_owned());
                }
                TypeValue::Null => {
                    saw_site = true;
                    site = None;
                }
                other => {
                    let mut f = rebuild(kind, url, title, saw_title, site, saw_site);
                    f.insert("site".into(), other.into_value());
                    return finish_map(f, map);
                }
            },
            "image" => {
                if kind.is_some() {
                    image = map.next_value()?;
                } else {
                    let val = map.next_value::<Value>()?;
                    let mut f = rebuild(kind, url, title, saw_title, site, saw_site);
                    f.insert("image".into(), val);
                    return finish_map(f, map);
                }
            }
            other_key => {
                if kind.is_some() {
                    let _ = map.next_value::<IgnoredAny>()?;
                } else {
                    let val = map.next_value::<Value>()?;
                    let mut f = rebuild(kind, url, title, saw_title, site, saw_site);
                    f.insert(other_key.to_owned(), val);
                    return finish_map(f, map);
                }
            }
        }
    }
    if kind.is_none() {
        return Err(A::Error::custom("a part without a type"));
    }
    Ok(Part::LinkPreview(LinkPreview {
        url: url.ok_or_else(|| A::Error::missing_field("url"))?,
        title,
        site,
        image,
    }))
}

struct PartVisitor;

impl<'de> Visitor<'de> for PartVisitor {
    type Value = Part;

    fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("a conversation part object")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Part, A::Error> {
        let Some(first_key) = map.next_key::<Cow<'de, str>>()? else {
            return Err(A::Error::custom("a part without a type"));
        };
        match first_key.as_ref() {
            "type" => {
                let first_val = map.next_value::<TypeValue<'de>>()?;
                if let TypeValue::Str(kind_cow) = &first_val {
                    match kind_cow.as_ref() {
                        "text" => {
                            let mut text: Option<String> = None;
                            let mut runs: Option<Vec<TextRun>> = None;
                            while let Some(k) = map.next_key::<Cow<'de, str>>()? {
                                match k.as_ref() {
                                    "type" => return Err(A::Error::duplicate_field("type")),
                                    "text" => text = Some(map.next_value()?),
                                    "runs" => runs = map.next_value()?,
                                    _ => {
                                        let _ = map.next_value::<IgnoredAny>()?;
                                    }
                                }
                            }
                            let text = text.ok_or_else(|| A::Error::missing_field("text"))?;
                            return Ok(Part::Text { text, runs: runs.unwrap_or_default() });
                        }
                        "work" => {
                            let mut session: Option<String> = None;
                            let mut host: Option<String> = None;
                            let mut status: Option<String> = None;
                            let mut preview: Option<String> = None;
                            while let Some(k) = map.next_key::<Cow<'de, str>>()? {
                                match k.as_ref() {
                                    "type" => return Err(A::Error::duplicate_field("type")),
                                    "session" => session = Some(map.next_value()?),
                                    "host" => host = map.next_value()?,
                                    "status" => status = Some(map.next_value()?),
                                    "preview" => preview = map.next_value()?,
                                    _ => {
                                        let _ = map.next_value::<IgnoredAny>()?;
                                    }
                                }
                            }
                            return Ok(Part::Work {
                                session: session
                                    .ok_or_else(|| A::Error::missing_field("session"))?,
                                host,
                                status: status.ok_or_else(|| A::Error::missing_field("status"))?,
                                preview,
                            });
                        }
                        "attachment" => {
                            let mut hash: Option<String> = None;
                            let mut name: Option<String> = None;
                            let mut mime_type: Option<String> = None;
                            let mut byte_count: Option<i64> = None;
                            let mut width: Option<i64> = None;
                            let mut height: Option<i64> = None;
                            let mut duration_ms: Option<i64> = None;
                            let mut poster: Option<DerivedImage> = None;
                            let mut preview: Option<DerivedImage> = None;
                            while let Some(k) = map.next_key::<Cow<'de, str>>()? {
                                match k.as_ref() {
                                    "type" => return Err(A::Error::duplicate_field("type")),
                                    "hash" => hash = Some(map.next_value()?),
                                    "name" => name = Some(map.next_value()?),
                                    "mime_type" => mime_type = Some(map.next_value()?),
                                    "byte_count" => byte_count = Some(map.next_value()?),
                                    "width" => width = map.next_value()?,
                                    "height" => height = map.next_value()?,
                                    "duration_ms" => duration_ms = map.next_value()?,
                                    "poster" => poster = map.next_value()?,
                                    "preview" => preview = map.next_value()?,
                                    _ => {
                                        let _ = map.next_value::<IgnoredAny>()?;
                                    }
                                }
                            }
                            return Ok(Part::Attachment(Attachment {
                                hash: hash.ok_or_else(|| A::Error::missing_field("hash"))?,
                                name: name.ok_or_else(|| A::Error::missing_field("name"))?,
                                mime_type: mime_type
                                    .ok_or_else(|| A::Error::missing_field("mime_type"))?,
                                byte_count: byte_count
                                    .ok_or_else(|| A::Error::missing_field("byte_count"))?,
                                width,
                                height,
                                duration_ms,
                                poster,
                                preview,
                            }));
                        }
                        "link_preview" => {
                            let mut url: Option<String> = None;
                            let mut title: Option<String> = None;
                            let mut site: Option<String> = None;
                            let mut image: Option<DerivedImage> = None;
                            while let Some(k) = map.next_key::<Cow<'de, str>>()? {
                                match k.as_ref() {
                                    "type" => return Err(A::Error::duplicate_field("type")),
                                    "url" => url = Some(map.next_value()?),
                                    "title" => title = map.next_value()?,
                                    "site" => site = map.next_value()?,
                                    "image" => image = map.next_value()?,
                                    _ => {
                                        let _ = map.next_value::<IgnoredAny>()?;
                                    }
                                }
                            }
                            return Ok(Part::LinkPreview(LinkPreview {
                                url: url.ok_or_else(|| A::Error::missing_field("url"))?,
                                title,
                                site,
                                image,
                            }));
                        }
                        _ => {}
                    }
                }
                let mut fields = Map::new();
                fields.insert(first_key.into_owned(), first_val.into_value());
                finish_map(fields, &mut map)
            }
            "text" => read_text_first(&mut map),
            "session" | "host" | "status" => read_work_first(first_key.as_ref(), &mut map),
            "url" | "title" | "site" => read_link_preview_first(first_key.as_ref(), &mut map),
            _ => {
                let mut fields = Map::new();
                fields.insert(first_key.into_owned(), map.next_value()?);
                finish_map(fields, &mut map)
            }
        }
    }
}

impl<'de> Deserialize<'de> for Part {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        deserializer.deserialize_map(PartVisitor)
    }
}

impl Serialize for Part {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            Part::Text { text, runs } => {
                let len = if runs.is_empty() { 2 } else { 3 };
                let mut map = serializer.serialize_map(Some(len))?;
                map.serialize_entry("type", "text")?;
                map.serialize_entry("text", text)?;
                if !runs.is_empty() {
                    map.serialize_entry("runs", runs)?;
                }
                map.end()
            }
            Part::Work { session, host, status, preview } => {
                let len = 3usize
                    .saturating_add(usize::from(host.is_some()))
                    .saturating_add(usize::from(preview.is_some()));
                let mut map = serializer.serialize_map(Some(len))?;
                map.serialize_entry("type", "work")?;
                map.serialize_entry("session", session)?;
                if let Some(host) = host {
                    map.serialize_entry("host", host)?;
                }
                map.serialize_entry("status", status)?;
                if let Some(preview) = preview {
                    map.serialize_entry("preview", preview)?;
                }
                map.end()
            }
            Part::Attachment(a) => {
                let len = 5usize
                    .saturating_add(usize::from(a.width.is_some()))
                    .saturating_add(usize::from(a.height.is_some()))
                    .saturating_add(usize::from(a.duration_ms.is_some()))
                    .saturating_add(usize::from(a.poster.is_some()))
                    .saturating_add(usize::from(a.preview.is_some()));
                let mut map = serializer.serialize_map(Some(len))?;
                map.serialize_entry("type", "attachment")?;
                map.serialize_entry("hash", &a.hash)?;
                map.serialize_entry("name", &a.name)?;
                map.serialize_entry("mime_type", &a.mime_type)?;
                map.serialize_entry("byte_count", &a.byte_count)?;
                if let Some(width) = &a.width {
                    map.serialize_entry("width", width)?;
                }
                if let Some(height) = &a.height {
                    map.serialize_entry("height", height)?;
                }
                if let Some(duration_ms) = &a.duration_ms {
                    map.serialize_entry("duration_ms", duration_ms)?;
                }
                if let Some(poster) = &a.poster {
                    map.serialize_entry("poster", poster)?;
                }
                if let Some(preview) = &a.preview {
                    map.serialize_entry("preview", preview)?;
                }
                map.end()
            }
            Part::LinkPreview(l) => {
                let len = 2usize
                    .saturating_add(usize::from(l.title.is_some()))
                    .saturating_add(usize::from(l.site.is_some()))
                    .saturating_add(usize::from(l.image.is_some()));
                let mut map = serializer.serialize_map(Some(len))?;
                map.serialize_entry("type", "link_preview")?;
                map.serialize_entry("url", &l.url)?;
                if let Some(title) = &l.title {
                    map.serialize_entry("title", title)?;
                }
                if let Some(site) = &l.site {
                    map.serialize_entry("site", site)?;
                }
                if let Some(image) = &l.image {
                    map.serialize_entry("image", image)?;
                }
                map.end()
            }
            Part::Unknown { payload, .. } => payload.serialize(serializer),
        }
    }
}
