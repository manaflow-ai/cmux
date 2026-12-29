//! Paired text projections used by the summary bound and the book codec.

use crate::Summary;
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TextRef<'a> {
    pub(crate) title: &'a str,
    pub(crate) harness: &'a str,
    pub(crate) state: &'a str,
    pub(crate) last_activity: u64,
    pub(crate) unread: u32,
    pub(crate) workspace: &'a Option<String>,
    pub(crate) pinned: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub(crate) archived: bool,
    pub(crate) peer_form: &'a Option<Box<RawValue>>,
    pub(crate) extra: &'a RawValue,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Text {
    pub title: String,
    pub harness: String,
    pub state: String,
    pub last_activity: u64,
    pub unread: u32,
    pub workspace: Option<String>,
    pub pinned: bool,
    #[serde(default)]
    pub archived: bool,
    pub peer_form: Option<Box<RawValue>>,
    pub extra: Box<RawValue>,
}

pub fn text(summary: &Summary) -> TextRef<'_> {
    TextRef {
        title: &summary.title,
        harness: &summary.harness,
        state: &summary.state,
        last_activity: summary.last_activity,
        unread: summary.unread,
        workspace: &summary.workspace,
        pinned: summary.pinned,
        archived: summary.archived,
        peer_form: &summary.peer_form,
        extra: &summary.extra,
    }
}

pub(super) fn text_len(summary: &Summary) -> usize {
    crate::json_len::text_ref_json_len(text(summary))
}
