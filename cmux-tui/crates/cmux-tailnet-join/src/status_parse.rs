//! Tolerant streaming JSON parser for `tailscale status --json`: skips the
//! full `serde_json::Value` DOM while preserving exact `Value::get` type-check
//! fallback semantics for any non-matching JSON value types.

use std::fmt;

use serde::de::{Error, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde::{Deserialize, Deserializer};

macro_rules! ignore_primitives {
    ($default:expr) => {
        fn visit_bool<E: Error>(self, _: bool) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_i64<E: Error>(self, _: i64) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_u64<E: Error>(self, _: u64) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_f64<E: Error>(self, _: f64) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_unit<E: Error>(self) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_none<E: Error>(self) -> Result<Self::Value, E> {
            Ok($default)
        }
    };
}

macro_rules! ignore_seq {
    ($default:expr) => {
        fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
            while seq.next_element::<IgnoredAny>()?.is_some() {}
            Ok($default)
        }
    };
}

macro_rules! ignore_map {
    ($default:expr) => {
        fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
            Ok($default)
        }
    };
}

struct OptString(Option<String>);

impl<'de> Deserialize<'de> for OptString {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct OptStringVisitor;

        impl<'de> Visitor<'de> for OptStringVisitor {
            type Value = OptString;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }

            fn visit_str<E: Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(OptString(Some(v.to_owned())))
            }

            fn visit_string<E: Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(OptString(Some(v)))
            }

            ignore_primitives!(OptString(None));
            ignore_seq!(OptString(None));
            ignore_map!(OptString(None));
        }

        deserializer.deserialize_any(OptStringVisitor)
    }
}

struct OptBool(bool);

impl<'de> Deserialize<'de> for OptBool {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct OptBoolVisitor;

        impl<'de> Visitor<'de> for OptBoolVisitor {
            type Value = OptBool;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }

            fn visit_bool<E: Error>(self, v: bool) -> Result<Self::Value, E> {
                Ok(OptBool(v))
            }

            fn visit_str<E: Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(OptBool(false))
            }

            fn visit_i64<E: Error>(self, _: i64) -> Result<Self::Value, E> {
                Ok(OptBool(false))
            }
            fn visit_u64<E: Error>(self, _: u64) -> Result<Self::Value, E> {
                Ok(OptBool(false))
            }
            fn visit_f64<E: Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(OptBool(false))
            }
            fn visit_unit<E: Error>(self) -> Result<Self::Value, E> {
                Ok(OptBool(false))
            }
            fn visit_none<E: Error>(self) -> Result<Self::Value, E> {
                Ok(OptBool(false))
            }
            ignore_seq!(OptBool(false));
            ignore_map!(OptBool(false));
        }

        deserializer.deserialize_any(OptBoolVisitor)
    }
}

struct StringList(Vec<String>);

impl<'de> Deserialize<'de> for StringList {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct StringListVisitor;

        impl<'de> Visitor<'de> for StringListVisitor {
            type Value = StringList;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }

            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut out = Vec::with_capacity(seq.size_hint().unwrap_or(0));
                while let Some(item) = seq.next_element::<OptString>()? {
                    if let Some(s) = item.0 {
                        out.push(s);
                    }
                }
                Ok(StringList(out))
            }

            fn visit_str<E: Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(StringList(Vec::new()))
            }

            ignore_primitives!(StringList(Vec::new()));
            ignore_map!(StringList(Vec::new()));
        }

        deserializer.deserialize_any(StringListVisitor)
    }
}

#[derive(Default)]
pub(crate) struct ParsedSelf {
    pub(crate) dns_name: String,
    pub(crate) ips: Vec<String>,
    pub(crate) tags: Vec<String>,
    pub(crate) online: bool,
}

impl<'de> Deserialize<'de> for ParsedSelf {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        enum Field {
            DnsName,
            TailscaleIps,
            Tags,
            Online,
            Ignore,
        }

        impl<'de> Deserialize<'de> for Field {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                struct FieldVisitor;
                impl Visitor<'_> for FieldVisitor {
                    type Value = Field;
                    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                        f.write_str("Self field identifier")
                    }
                    fn visit_str<E: Error>(self, v: &str) -> Result<Self::Value, E> {
                        Ok(match v {
                            "DNSName" => Field::DnsName,
                            "TailscaleIPs" => Field::TailscaleIps,
                            "Tags" => Field::Tags,
                            "Online" => Field::Online,
                            _ => Field::Ignore,
                        })
                    }
                }
                deserializer.deserialize_identifier(FieldVisitor)
            }
        }

        struct SelfVisitor;

        impl<'de> Visitor<'de> for SelfVisitor {
            type Value = ParsedSelf;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = ParsedSelf::default();
                while let Some(field) = map.next_key::<Field>()? {
                    match field {
                        Field::DnsName => {
                            let val: OptString = map.next_value()?;
                            out.dns_name = val
                                .0
                                .map(|mut s| {
                                    let trimmed_len = s.trim_end_matches('.').len();
                                    s.truncate(trimmed_len);
                                    s
                                })
                                .unwrap_or_default();
                        }
                        Field::TailscaleIps => {
                            out.ips = map.next_value::<StringList>()?.0;
                        }
                        Field::Tags => {
                            out.tags = map.next_value::<StringList>()?.0;
                        }
                        Field::Online => {
                            out.online = map.next_value::<OptBool>()?.0;
                        }
                        Field::Ignore => {
                            let _: IgnoredAny = map.next_value()?;
                        }
                    }
                }
                Ok(out)
            }

            fn visit_str<E: Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(ParsedSelf::default())
            }

            ignore_primitives!(ParsedSelf::default());
            ignore_seq!(ParsedSelf::default());
        }

        deserializer.deserialize_any(SelfVisitor)
    }
}

#[derive(Default)]
pub(crate) struct ParsedStatus {
    pub(crate) backend_state: Option<String>,
    pub(crate) me: ParsedSelf,
}

impl<'de> Deserialize<'de> for ParsedStatus {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        enum Field {
            BackendState,
            Me,
            Ignore,
        }

        impl<'de> Deserialize<'de> for Field {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                struct FieldVisitor;
                impl Visitor<'_> for FieldVisitor {
                    type Value = Field;
                    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                        f.write_str("status field identifier")
                    }
                    fn visit_str<E: Error>(self, v: &str) -> Result<Self::Value, E> {
                        Ok(match v {
                            "BackendState" => Field::BackendState,
                            "Self" => Field::Me,
                            _ => Field::Ignore,
                        })
                    }
                }
                deserializer.deserialize_identifier(FieldVisitor)
            }
        }

        struct StatusVisitor;

        impl<'de> Visitor<'de> for StatusVisitor {
            type Value = ParsedStatus;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = ParsedStatus::default();
                while let Some(field) = map.next_key::<Field>()? {
                    match field {
                        Field::BackendState => {
                            out.backend_state = map.next_value::<OptString>()?.0;
                        }
                        Field::Me => {
                            out.me = map.next_value::<ParsedSelf>()?;
                        }
                        Field::Ignore => {
                            let _: IgnoredAny = map.next_value()?;
                        }
                    }
                }
                Ok(out)
            }

            fn visit_str<E: Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(ParsedStatus::default())
            }

            ignore_primitives!(ParsedStatus::default());
            ignore_seq!(ParsedStatus::default());
        }

        deserializer.deserialize_any(StatusVisitor)
    }
}
