//! Zero-DOM serde shapes for compacting high-frequency `claude.stream_event` and
//! `tool_call`/`tool_call_update` lines without building full `serde_json::Value` trees.

use serde::Deserialize;
use std::borrow::Cow;

fn present_field<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> std::result::Result<bool, D::Error> {
    let _ = serde::de::IgnoredAny::deserialize(deserializer)?;
    Ok(true)
}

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

#[derive(Deserialize)]
pub(super) struct StreamEventMsg<'a> {
    #[serde(default)]
    pub(super) parent_tool_use_id: Option<serde::de::IgnoredAny>,
    #[serde(default, borrow)]
    pub(super) event: Option<StreamEventInner<'a>>,
}

#[derive(Deserialize)]
pub(super) struct StreamEventInner<'a> {
    #[serde(default, rename = "type", borrow)]
    pub(super) event_type: Option<Cow<'a, str>>,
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

#[derive(Deserialize)]
pub(super) struct ToolNoteMsg<'a> {
    #[serde(default, borrow)]
    pub(super) params: Option<ToolNoteParams<'a>>,
}

#[derive(Deserialize)]
pub(super) struct ToolNoteParams<'a> {
    #[serde(default, rename = "_meta")]
    pub(super) meta: Option<ToolNoteMeta>,
    #[serde(default, borrow)]
    pub(super) update: Option<ToolNoteUpdate<'a>>,
}

#[derive(Deserialize)]
pub(super) struct ToolNoteMeta {
    #[serde(default)]
    pub(super) acpmux: Option<ToolNoteAcpmux>,
}

#[derive(Deserialize)]
pub(super) struct ToolNoteAcpmux {
    #[serde(default, deserialize_with = "present_field")]
    pub(super) subagent: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ToolNoteUpdate<'a> {
    #[serde(default, borrow)]
    pub(super) tool_call_id: Option<Cow<'a, str>>,
    #[serde(default, borrow)]
    pub(super) status: Option<Cow<'a, str>>,
    #[serde(default, borrow)]
    pub(super) session_update: Option<Cow<'a, str>>,
}
