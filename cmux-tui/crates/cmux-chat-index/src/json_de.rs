//! Zero-DOM `serde::Deserialize` helpers for JSONL chat stores.

use std::borrow::Cow;
use std::fmt;
use std::marker::PhantomData;

use serde::de::{self, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};

use crate::text::prompt_str;

/// Generates `Visitor` methods that ignore unexpected JSON scalar/container
/// variants and return `$val`, keeping zero-DOM visitors concise and tolerant
/// of arbitrary JSON shapes (matching `serde_json::Value` lookups).
macro_rules! ignore_json_variants {
    (scalars => $val:expr) => {
        fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
            Ok($val)
        }
        fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
            Ok($val)
        }
        fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
            Ok($val)
        }
        fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
            Ok($val)
        }
        fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
            Ok($val)
        }
        fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
            Ok($val)
        }
    };
    (non_map => $val:expr) => {
        $crate::json_scan::ignore_json_variants!(scalars => $val);
        fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
            Ok($val)
        }
        fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
            while seq.next_element::<IgnoredAny>()?.is_some() {}
            Ok($val)
        }
    };
    (non_str_seq => $val:expr) => {
        $crate::json_scan::ignore_json_variants!(scalars => $val);
        fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
            Ok($val)
        }
    };
    (non_str => $val:expr) => {
        $crate::json_scan::ignore_json_variants!(non_str_seq => $val);
        fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
            while seq.next_element::<IgnoredAny>()?.is_some() {}
            Ok($val)
        }
    };
    (non_seq => $val:expr) => {
        $crate::json_scan::ignore_json_variants!(scalars => $val);
        fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
            Ok($val)
        }
        fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
            Ok($val)
        }
    };
}
pub(crate) use ignore_json_variants;

/// Zero-DOM `Deserialize` extractor matching [`crate::text::prompt_text`].
#[derive(Default)]
pub(crate) struct PromptField(pub Option<String>);

impl<'de> de::Deserialize<'de> for PromptField {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct PromptVisitor;
        impl<'de> Visitor<'de> for PromptVisitor {
            type Value = PromptField;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a prompt content string, array, or ignored JSON value")
            }
            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(PromptField(prompt_str(v)))
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut saw_tool_result = false;
                let mut first_non_empty: Option<String> = None;
                while let Some(part) = seq.next_element::<PromptPart>()? {
                    if part.is_tool_result {
                        saw_tool_result = true;
                    } else if !saw_tool_result
                        && first_non_empty.is_none()
                        && part.is_text_part
                        && let Some(text) = part.text
                        && !text.trim().is_empty()
                    {
                        first_non_empty = Some(text);
                    }
                }
                if saw_tool_result {
                    return Ok(PromptField(None));
                }
                Ok(PromptField(first_non_empty.as_deref().and_then(prompt_str)))
            }
            ignore_json_variants!(non_str_seq => PromptField(None));
        }
        deserializer.deserialize_any(PromptVisitor)
    }
}

#[derive(Default)]
struct PromptPart {
    is_tool_result: bool,
    is_text_part: bool,
    text: Option<String>,
}

enum PromptPartField {
    Type,
    Text,
    Other,
}

impl<'de> de::Deserialize<'de> for PromptPartField {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl Visitor<'_> for V {
            type Value = PromptPartField;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a content part key")
            }
            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(match v {
                    "type" => PromptPartField::Type,
                    "text" => PromptPartField::Text,
                    _ => PromptPartField::Other,
                })
            }
        }
        deserializer.deserialize_identifier(V)
    }
}

impl<'de> de::Deserialize<'de> for PromptPart {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct PartVisitor;
        impl<'de> Visitor<'de> for PartVisitor {
            type Value = PromptPart;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a content part")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut kind: Option<Option<Cow<'de, str>>> = None;
                let mut text: Option<Option<String>> = None;
                while let Some(key) = map.next_key::<PromptPartField>()? {
                    match key {
                        PromptPartField::Type => kind = Some(map.next_value::<OptCowStr<'de>>()?.0),
                        PromptPartField::Text => text = Some(map.next_value::<OptStr>()?.0),
                        PromptPartField::Other => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                let kind_str = kind.as_ref().and_then(|o| o.as_deref());
                Ok(PromptPart {
                    is_tool_result: kind_str == Some("tool_result"),
                    is_text_part: matches!(kind_str, Some("text" | "input_text") | None),
                    text: text.flatten(),
                })
            }
            ignore_json_variants!(non_map => PromptPart::default());
        }
        deserializer.deserialize_any(PartVisitor)
    }
}

/// Deserializes a JSON string as `Some(String)` and any other valid JSON value as `None`.
#[derive(Default)]
pub(crate) struct OptStr(pub Option<String>);

impl<'de> de::Deserialize<'de> for OptStr {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = OptStr;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(OptStr(Some(v.to_owned())))
            }
            fn visit_string<E: de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(OptStr(Some(v)))
            }
            ignore_json_variants!(non_str => OptStr(None));
        }
        deserializer.deserialize_any(V)
    }
}

/// Deserializes a JSON string as `Some(Cow<'de, str>)` (borrowing directly when unescaped).
#[derive(Default)]
pub(crate) struct OptCowStr<'a>(pub Option<Cow<'a, str>>);

impl<'de> de::Deserialize<'de> for OptCowStr<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = OptCowStr<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_borrowed_str<E: de::Error>(self, v: &'de str) -> Result<Self::Value, E> {
                Ok(OptCowStr(Some(Cow::Borrowed(v))))
            }
            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(OptCowStr(Some(Cow::Owned(v.to_owned()))))
            }
            fn visit_string<E: de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(OptCowStr(Some(Cow::Owned(v))))
            }
            ignore_json_variants!(non_str => OptCowStr(None));
        }
        deserializer.deserialize_any(V)
    }
}

/// Deserializes JSON boolean `true` as `true` and any other valid JSON value as `false`.
#[derive(Default)]
pub(crate) struct IsTrue(pub bool);

impl<'de> de::Deserialize<'de> for IsTrue {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = IsTrue;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_bool<E: de::Error>(self, v: bool) -> Result<Self::Value, E> {
                Ok(IsTrue(v))
            }
            fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
                Ok(IsTrue(false))
            }
            fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
                Ok(IsTrue(false))
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(IsTrue(false))
            }
            fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(IsTrue(false))
            }
            fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(IsTrue(false))
            }
            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(IsTrue(false))
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(IsTrue(false))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(IsTrue(false))
            }
        }
        deserializer.deserialize_any(V)
    }
}

/// Deserializes a JSON integer (`i64`) as `Some(i64)` and any other valid JSON value as `None`.
#[derive(Default)]
pub(crate) struct OptI64(pub Option<i64>);

impl<'de> de::Deserialize<'de> for OptI64 {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = OptI64;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_i64<E: de::Error>(self, v: i64) -> Result<Self::Value, E> {
                Ok(OptI64(Some(v)))
            }
            fn visit_u64<E: de::Error>(self, v: u64) -> Result<Self::Value, E> {
                Ok(OptI64(i64::try_from(v).ok()))
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(OptI64(None))
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(OptI64(None))
            }
            fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(OptI64(None))
            }
            fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(OptI64(None))
            }
            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(OptI64(None))
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(OptI64(None))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(OptI64(None))
            }
        }
        deserializer.deserialize_any(V)
    }
}

/// Deserializes a JSON object as `Some(T)` and any non-object valid JSON value as `None`.
pub(crate) struct OptObj<T>(pub Option<T>);

impl<T> Default for OptObj<T> {
    fn default() -> Self {
        Self(None)
    }
}

impl<'de, T: de::Deserialize<'de>> de::Deserialize<'de> for OptObj<T> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V<T>(PhantomData<T>);
        impl<'de, T: de::Deserialize<'de>> Visitor<'de> for V<T> {
            type Value = OptObj<T>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a JSON object or ignored JSON value")
            }
            fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<Self::Value, A::Error> {
                let inner = T::deserialize(de::value::MapAccessDeserializer::new(map))?;
                Ok(OptObj(Some(inner)))
            }
            ignore_json_variants!(non_map => OptObj(None));
        }
        deserializer.deserialize_any(V(PhantomData))
    }
}
