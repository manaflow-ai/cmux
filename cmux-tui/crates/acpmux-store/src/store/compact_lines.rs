//! Zero-DOM serde shapes for compacting high-frequency `claude.stream_event` and
//! `tool_call`/`tool_call_update` lines without building full `serde_json::Value` trees.
//!
//! Nested message shapes intentionally implement `visit_map` only (rejecting JSON arrays) so
//! array-shaped payloads fail deserialization and fall back to the exact `EventRecord`/`Value`
//! path instead of matching positional struct fields.

use serde::de::{IgnoredAny, MapAccess, Visitor};
use serde::{Deserialize, Deserializer};
use std::borrow::Cow;
use std::fmt;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct StreamEventLine<'a> {
    #[serde(rename = "seq")]
    _seq: u64,
    #[serde(rename = "at")]
    _at: u64,
    #[serde(borrow, rename = "dir")]
    _dir: Cow<'a, str>,
    #[serde(borrow, rename = "kind")]
    _kind: Cow<'a, str>,
    #[serde(borrow)]
    pub(super) msg: StreamEventMsg<'a>,
    #[serde(default, rename = "hostSeq")]
    _host_seq: Option<u64>,
}

pub(super) struct StreamEventMsg<'a> {
    pub(super) parent_tool_use_id: Option<IgnoredAny>,
    pub(super) event: Option<StreamEventInner<'a>>,
}

impl<'de: 'a, 'a> Deserialize<'de> for StreamEventMsg<'a> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct MsgVisitor;
        impl<'de> Visitor<'de> for MsgVisitor {
            type Value = StreamEventMsg<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a stream event msg object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut parent_tool_use_id = None;
                let mut event = None;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "parent_tool_use_id" => {
                            parent_tool_use_id = map.next_value::<Option<IgnoredAny>>()?;
                        }
                        "event" => {
                            event = map.next_value::<Option<StreamEventInner<'de>>>()?;
                        }
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(StreamEventMsg { parent_tool_use_id, event })
            }
        }
        deserializer.deserialize_map(MsgVisitor)
    }
}

pub(super) struct StreamEventInner<'a> {
    pub(super) event_type: Option<Cow<'a, str>>,
}

impl<'de: 'a, 'a> Deserialize<'de> for StreamEventInner<'a> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct InnerVisitor;
        impl<'de> Visitor<'de> for InnerVisitor {
            type Value = StreamEventInner<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a stream event object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut event_type = None;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    if key.as_ref() == "type" {
                        event_type = map.next_value::<Option<Cow<'de, str>>>()?;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(StreamEventInner { event_type })
            }
        }
        deserializer.deserialize_map(InnerVisitor)
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ToolNoteLine<'a> {
    #[serde(rename = "seq")]
    _seq: u64,
    #[serde(rename = "at")]
    _at: u64,
    #[serde(borrow, rename = "dir")]
    _dir: Cow<'a, str>,
    #[serde(borrow, rename = "kind")]
    _kind: Cow<'a, str>,
    #[serde(borrow)]
    pub(super) msg: ToolNoteMsg<'a>,
    #[serde(default, rename = "hostSeq")]
    _host_seq: Option<u64>,
}

pub(super) struct ToolNoteMsg<'a> {
    pub(super) params: Option<ToolNoteParams<'a>>,
}

impl<'de: 'a, 'a> Deserialize<'de> for ToolNoteMsg<'a> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct MsgVisitor;
        impl<'de> Visitor<'de> for MsgVisitor {
            type Value = ToolNoteMsg<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a tool note msg object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut params = None;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    if key.as_ref() == "params" {
                        params = map.next_value::<Option<ToolNoteParams<'de>>>()?;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(ToolNoteMsg { params })
            }
        }
        deserializer.deserialize_map(MsgVisitor)
    }
}

pub(super) struct ToolNoteParams<'a> {
    pub(super) meta: Option<ToolNoteMeta>,
    pub(super) update: Option<ToolNoteUpdate<'a>>,
}

impl<'de: 'a, 'a> Deserialize<'de> for ToolNoteParams<'a> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ParamsVisitor;
        impl<'de> Visitor<'de> for ParamsVisitor {
            type Value = ToolNoteParams<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a tool note params object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut meta = None;
                let mut update = None;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "_meta" => meta = map.next_value::<Option<ToolNoteMeta>>()?,
                        "update" => update = map.next_value::<Option<ToolNoteUpdate<'de>>>()?,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(ToolNoteParams { meta, update })
            }
        }
        deserializer.deserialize_map(ParamsVisitor)
    }
}

pub(super) struct ToolNoteMeta {
    pub(super) acpmux: Option<ToolNoteAcpmux>,
}

impl<'de> Deserialize<'de> for ToolNoteMeta {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct MetaVisitor;
        impl<'de> Visitor<'de> for MetaVisitor {
            type Value = ToolNoteMeta;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a tool note _meta object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut acpmux = None;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    if key.as_ref() == "acpmux" {
                        acpmux = map.next_value::<Option<ToolNoteAcpmux>>()?;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(ToolNoteMeta { acpmux })
            }
        }
        deserializer.deserialize_map(MetaVisitor)
    }
}

pub(super) struct ToolNoteAcpmux {
    pub(super) subagent: bool,
}

impl<'de> Deserialize<'de> for ToolNoteAcpmux {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct AcpmuxVisitor;
        impl<'de> Visitor<'de> for AcpmuxVisitor {
            type Value = ToolNoteAcpmux;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a tool note acpmux object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut subagent = false;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    let _ = map.next_value::<IgnoredAny>()?;
                    if key.as_ref() == "subagent" {
                        subagent = true;
                    }
                }
                Ok(ToolNoteAcpmux { subagent })
            }
        }
        deserializer.deserialize_map(AcpmuxVisitor)
    }
}

pub(super) struct ToolNoteUpdate<'a> {
    pub(super) tool_call_id: Option<Cow<'a, str>>,
    pub(super) status: Option<Cow<'a, str>>,
    pub(super) session_update: Option<Cow<'a, str>>,
}

impl<'de: 'a, 'a> Deserialize<'de> for ToolNoteUpdate<'a> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct UpdateVisitor;
        impl<'de> Visitor<'de> for UpdateVisitor {
            type Value = ToolNoteUpdate<'de>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a tool note update object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut tool_call_id = None;
                let mut status = None;
                let mut session_update = None;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "toolCallId" => {
                            tool_call_id = map.next_value::<Option<Cow<'de, str>>>()?;
                        }
                        "status" => {
                            status = map.next_value::<Option<Cow<'de, str>>>()?;
                        }
                        "sessionUpdate" => {
                            session_update = map.next_value::<Option<Cow<'de, str>>>()?;
                        }
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(ToolNoteUpdate { tool_call_id, status, session_update })
            }
        }
        deserializer.deserialize_map(UpdateVisitor)
    }
}
