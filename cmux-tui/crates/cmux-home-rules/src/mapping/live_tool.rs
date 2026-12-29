//! Streaming zero-DOM `Deserialize` for [`Tool`] and [`ToolInput`], replacing intermediate
//! `serde_json::Value` trees on every tool step in `mapping.liveEvent`, `mapping.talkRows`, and
//! `mapping.agentRun`.

use serde::Deserialize;
use serde::de::{IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde_json::Value;
use std::borrow::Cow;
use std::fmt;

/// `ConversationRunTool.Input`: only the fields Chief messages need, read leniently.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ToolInput {
    pub id: Option<String>,
    pub message: Option<String>,
    pub is_tell_envelope: bool,
    pub tasks: Option<Vec<String>>,
    pub is_spawn_envelope: bool,
    pub sender: Option<String>,
}

fn string(value: Option<&Value>) -> Option<String> {
    value.and_then(Value::as_str).map(str::to_string)
}

fn strings(value: Option<&Value>) -> Option<Vec<String>> {
    value?.as_array()?.iter().map(|item| item.as_str().map(str::to_owned)).collect()
}

impl ToolInput {
    /// `_meta.cmux.sender` when it is a string.
    fn sender(fields: &serde_json::Map<String, Value>) -> Option<String> {
        string(fields.get("_meta")?.get("cmux")?.get("sender"))
    }

    pub fn from_value(value: &Value) -> Self {
        let Some(fields) = value.as_object() else {
            return Self::default();
        };
        if let Some(arguments) = fields.get("arguments") {
            let Some(arguments) = arguments.as_object() else {
                return Self::default();
            };
            let server = string(fields.get("server"));
            let tool = string(fields.get("tool"));
            let optchat = server.as_deref() == Some("optchat");
            Self {
                id: string(arguments.get("id")),
                message: string(arguments.get("message")),
                is_tell_envelope: optchat && tool.as_deref() == Some("tell"),
                tasks: strings(arguments.get("tasks")),
                is_spawn_envelope: optchat && tool.as_deref() == Some("spawn"),
                sender: Self::sender(arguments).or_else(|| Self::sender(fields)),
            }
        } else {
            Self {
                id: string(fields.get("id")),
                message: string(fields.get("message")),
                tasks: strings(fields.get("tasks")),
                sender: Self::sender(fields),
                ..Self::default()
            }
        }
    }
}

/// `ConversationRunTool`.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Tool {
    pub name: String,
    pub input: Option<ToolInput>,
    pub status: Option<String>,
    pub output: Option<String>,
    pub started_at: Option<f64>,
}

// MARK: zero-DOM streaming helpers

macro_rules! ignore_scalars {
    ($default:expr) => {
        fn visit_bool<E: serde::de::Error>(self, _: bool) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_i64<E: serde::de::Error>(self, _: i64) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_u64<E: serde::de::Error>(self, _: u64) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_f64<E: serde::de::Error>(self, _: f64) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_str<E: serde::de::Error>(self, _: &str) -> Result<Self::Value, E> {
            Ok($default)
        }
    };
}

macro_rules! ignore_non_map_visits {
    ($default:expr) => {
        fn visit_bool<E: serde::de::Error>(self, _: bool) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_i64<E: serde::de::Error>(self, _: i64) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_u64<E: serde::de::Error>(self, _: u64) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_f64<E: serde::de::Error>(self, _: f64) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_str<E: serde::de::Error>(self, _: &str) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
            while seq.next_element::<IgnoredAny>()?.is_some() {}
            Ok($default)
        }
    };
}

macro_rules! ignore_containers_and_null {
    ($default:expr) => {
        fn visit_bool<E: serde::de::Error>(self, _: bool) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
            Ok($default)
        }
        fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
            while seq.next_element::<IgnoredAny>()?.is_some() {}
            Ok($default)
        }
        fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
            Ok($default)
        }
    };
}

struct OptString(Option<String>);

impl<'de> Deserialize<'de> for OptString {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = OptString;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(OptString(Some(v.to_owned())))
            }
            fn visit_string<E: serde::de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(OptString(Some(v)))
            }
            fn visit_i64<E: serde::de::Error>(self, _: i64) -> Result<Self::Value, E> {
                Ok(OptString(None))
            }
            fn visit_u64<E: serde::de::Error>(self, _: u64) -> Result<Self::Value, E> {
                Ok(OptString(None))
            }
            fn visit_f64<E: serde::de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(OptString(None))
            }
            ignore_containers_and_null!(OptString(None));
        }
        deserializer.deserialize_any(V)
    }
}

struct OptF64(Option<f64>);

impl<'de> Deserialize<'de> for OptF64 {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = OptF64;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_i64<E: serde::de::Error>(self, v: i64) -> Result<Self::Value, E> {
                Ok(OptF64(Some(v as f64)))
            }
            fn visit_u64<E: serde::de::Error>(self, v: u64) -> Result<Self::Value, E> {
                Ok(OptF64(Some(v as f64)))
            }
            fn visit_f64<E: serde::de::Error>(self, v: f64) -> Result<Self::Value, E> {
                Ok(OptF64(Some(v)))
            }
            fn visit_str<E: serde::de::Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(OptF64(None))
            }
            ignore_containers_and_null!(OptF64(None));
        }
        deserializer.deserialize_any(V)
    }
}

struct OptStrings(Option<Vec<String>>);

impl<'de> Deserialize<'de> for OptStrings {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = OptStrings;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut out = Vec::new();
                let mut valid = true;
                while let Some(item) = seq.next_element::<OptString>()? {
                    match item.0 {
                        Some(s) if valid => out.push(s),
                        _ => valid = false,
                    }
                }
                Ok(OptStrings(valid.then_some(out)))
            }
            ignore_scalars!(OptStrings(None));
            fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(OptStrings(None))
            }
            fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(OptStrings(None))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(OptStrings(None))
            }
        }
        deserializer.deserialize_any(V)
    }
}

struct CmuxMeta(Option<String>);

impl<'de> Deserialize<'de> for CmuxMeta {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = CmuxMeta;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut sender = None;
                while let Some(k) = map.next_key::<Cow<'de, str>>()? {
                    if k.as_ref() == "sender" {
                        sender = map.next_value::<OptString>()?.0;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(CmuxMeta(sender))
            }
            ignore_non_map_visits!(CmuxMeta(None));
        }
        deserializer.deserialize_any(V)
    }
}

struct MetaSender(Option<String>);

impl<'de> Deserialize<'de> for MetaSender {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = MetaSender;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut sender = None;
                while let Some(k) = map.next_key::<Cow<'de, str>>()? {
                    if k.as_ref() == "cmux" {
                        sender = map.next_value::<CmuxMeta>()?.0;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(MetaSender(sender))
            }
            ignore_non_map_visits!(MetaSender(None));
        }
        deserializer.deserialize_any(V)
    }
}

struct InnerArgs {
    id: Option<String>,
    message: Option<String>,
    tasks: Option<Vec<String>>,
    sender: Option<String>,
}

struct OptInnerArgs(Option<InnerArgs>);

impl<'de> Deserialize<'de> for OptInnerArgs {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = OptInnerArgs;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut id = None;
                let mut message = None;
                let mut tasks = None;
                let mut sender = None;
                while let Some(k) = map.next_key::<Cow<'de, str>>()? {
                    match k.as_ref() {
                        "id" => id = map.next_value::<OptString>()?.0,
                        "message" => message = map.next_value::<OptString>()?.0,
                        "tasks" => tasks = map.next_value::<OptStrings>()?.0,
                        "_meta" => sender = map.next_value::<MetaSender>()?.0,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(OptInnerArgs(Some(InnerArgs { id, message, tasks, sender })))
            }
            ignore_non_map_visits!(OptInnerArgs(None));
        }
        deserializer.deserialize_any(V)
    }
}

/// Decodes a `Tool.input` / `Tool.arguments` field directly: `None` only when JSON is `null`
/// (matching `.filter(|v| !v.is_null())`), otherwise `Some(ToolInput)`.
struct NullableToolInput(Option<ToolInput>);

impl<'de> Deserialize<'de> for NullableToolInput {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = NullableToolInput;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(NullableToolInput(None))
            }
            fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(NullableToolInput(None))
            }
            ignore_scalars!(NullableToolInput(Some(ToolInput::default())));
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(NullableToolInput(Some(ToolInput::default())))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut has_arguments = false;
                let mut arguments: Option<InnerArgs> = None;
                let mut server: Option<String> = None;
                let mut tool: Option<String> = None;
                let mut id: Option<String> = None;
                let mut message: Option<String> = None;
                let mut tasks: Option<Vec<String>> = None;
                let mut outer_sender: Option<String> = None;
                while let Some(k) = map.next_key::<Cow<'de, str>>()? {
                    match k.as_ref() {
                        "arguments" => {
                            has_arguments = true;
                            arguments = map.next_value::<OptInnerArgs>()?.0;
                        }
                        "server" => server = map.next_value::<OptString>()?.0,
                        "tool" => tool = map.next_value::<OptString>()?.0,
                        "id" => id = map.next_value::<OptString>()?.0,
                        "message" => message = map.next_value::<OptString>()?.0,
                        "tasks" => tasks = map.next_value::<OptStrings>()?.0,
                        "_meta" => outer_sender = map.next_value::<MetaSender>()?.0,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                let parsed = if has_arguments {
                    match arguments {
                        Some(args) => {
                            let optchat = server.as_deref() == Some("optchat");
                            ToolInput {
                                id: args.id,
                                message: args.message,
                                is_tell_envelope: optchat && tool.as_deref() == Some("tell"),
                                tasks: args.tasks,
                                is_spawn_envelope: optchat && tool.as_deref() == Some("spawn"),
                                sender: args.sender.or(outer_sender),
                            }
                        }
                        None => ToolInput::default(),
                    }
                } else {
                    ToolInput {
                        id,
                        message,
                        is_tell_envelope: false,
                        tasks,
                        is_spawn_envelope: false,
                        sender: outer_sender,
                    }
                };
                Ok(NullableToolInput(Some(parsed)))
            }
        }
        deserializer.deserialize_any(V)
    }
}

impl<'de> Deserialize<'de> for Tool {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ToolVisitor;
        impl<'de> Visitor<'de> for ToolVisitor {
            type Value = Tool;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a tool object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut name: Option<String> = None;
                let mut tool_alias: Option<String> = None;
                let mut input: Option<ToolInput> = None;
                let mut args_alias: Option<ToolInput> = None;
                let mut status: Option<String> = None;
                let mut output: Option<String> = None;
                let mut started_at: Option<f64> = None;
                while let Some(k) = map.next_key::<Cow<'de, str>>()? {
                    match k.as_ref() {
                        "name" => name = map.next_value::<OptString>()?.0,
                        "tool" => tool_alias = map.next_value::<OptString>()?.0,
                        "input" => input = map.next_value::<NullableToolInput>()?.0,
                        "arguments" => args_alias = map.next_value::<NullableToolInput>()?.0,
                        "status" => status = map.next_value::<OptString>()?.0,
                        "output" => output = map.next_value::<OptString>()?.0,
                        "started_at" => started_at = map.next_value::<OptF64>()?.0,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(Tool {
                    name: name.or(tool_alias).unwrap_or_default(),
                    input: input.or(args_alias),
                    status,
                    output,
                    started_at,
                })
            }
            ignore_non_map_visits!(Tool::default());
        }
        deserializer.deserialize_any(ToolVisitor)
    }
}
