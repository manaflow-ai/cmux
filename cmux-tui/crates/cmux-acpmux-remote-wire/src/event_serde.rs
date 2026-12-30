//! Streaming zero-buffering `Deserialize` for [`crate::wire::Event`].
//!
//! Avoids `serde`'s internal `Content` DOM buffering generated for `#[serde(tag = "kind")]`
//! enums while preserving exact field-order, unknown-variant, and error semantics.

use crate::wire::Event;
use serde::Deserialize;
use serde::de::{self, Deserializer, IgnoredAny, MapAccess, Visitor};
use std::borrow::Cow;
use std::fmt;

enum EventStrField {
    Missing,
    Valid(String),
    InvalidType,
    Duplicate,
}

struct LooseString(Option<String>);

impl<'de> Deserialize<'de> for LooseString {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct LooseStrVisitor;
        impl<'de> Visitor<'de> for LooseStrVisitor {
            type Value = LooseString;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }

            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(LooseString(Some(v.to_owned())))
            }

            fn visit_string<E: de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(LooseString(Some(v)))
            }

            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(LooseString(None))
            }

            fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
                Ok(LooseString(None))
            }

            fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
                Ok(LooseString(None))
            }

            fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(LooseString(None))
            }

            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(LooseString(None))
            }

            fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(LooseString(None))
            }

            fn visit_seq<A: de::SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(LooseString(None))
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(LooseString(None))
            }
        }
        deserializer.deserialize_any(LooseStrVisitor)
    }
}

impl<'de> Deserialize<'de> for Event {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Clone, Copy)]
        enum EventKindTag {
            Record,
            Permission,
            Changed,
            Presence,
            Closed,
            HostCall,
            Unknown,
        }

        struct EventVisitor;
        impl<'de> Visitor<'de> for EventVisitor {
            type Value = Event;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a tagged Event object")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut kind: Option<EventKindTag> = None;
                let mut data = EventStrField::Missing;
                let mut reason = EventStrField::Missing;

                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "kind" => {
                            if kind.is_some() {
                                return Err(de::Error::duplicate_field("kind"));
                            }
                            let tag = map.next_value::<Cow<'de, str>>()?;
                            kind = Some(match tag.as_ref() {
                                "record" => EventKindTag::Record,
                                "permission" => EventKindTag::Permission,
                                "changed" => EventKindTag::Changed,
                                "presence" => EventKindTag::Presence,
                                "closed" => EventKindTag::Closed,
                                "host_call" => EventKindTag::HostCall,
                                _ => EventKindTag::Unknown,
                            });
                        }
                        "data" => {
                            let val = map.next_value::<LooseString>()?;
                            data = match data {
                                EventStrField::Missing => match val.0 {
                                    Some(s) => EventStrField::Valid(s),
                                    None => EventStrField::InvalidType,
                                },
                                _ => EventStrField::Duplicate,
                            };
                        }
                        "reason" => {
                            let val = map.next_value::<LooseString>()?;
                            reason = match reason {
                                EventStrField::Missing => match val.0 {
                                    Some(s) => EventStrField::Valid(s),
                                    None => EventStrField::InvalidType,
                                },
                                _ => EventStrField::Duplicate,
                            };
                        }
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }

                let take_required = |field: EventStrField, name: &'static str| match field {
                    EventStrField::Valid(s) => Ok(s),
                    EventStrField::Missing => Err(de::Error::missing_field(name)),
                    EventStrField::InvalidType => Err(de::Error::custom("expected string")),
                    EventStrField::Duplicate => Err(de::Error::duplicate_field(name)),
                };

                match kind.ok_or_else(|| de::Error::missing_field("kind"))? {
                    EventKindTag::Record => {
                        Ok(Event::Record { data: take_required(data, "data")? })
                    }
                    EventKindTag::Permission => {
                        Ok(Event::Permission { data: take_required(data, "data")? })
                    }
                    EventKindTag::Changed => {
                        Ok(Event::Changed { data: take_required(data, "data")? })
                    }
                    EventKindTag::Presence => {
                        Ok(Event::Presence { data: take_required(data, "data")? })
                    }
                    EventKindTag::Closed => {
                        Ok(Event::Closed { reason: take_required(reason, "reason")? })
                    }
                    EventKindTag::HostCall => {
                        Ok(Event::HostCall { data: take_required(data, "data")? })
                    }
                    EventKindTag::Unknown => Ok(Event::Unknown),
                }
            }
        }

        deserializer.deserialize_map(EventVisitor)
    }
}
