//! Public request, error, event, and batch types for [`crate::page::ListDriver`].

use crate::wire::{ListKey, ListView};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// The page-host batch limit. A single change larger than this is allowed to travel alone so it
/// cannot be split in the middle of a row.
pub const MAX_BATCH_BYTES: usize = 64 * 1024;
/// Maximum encoded page reply, including its event envelope.
pub const MAX_REPLY_BYTES: usize = 256 * 1024;
/// Maximum wanted keys, including parent keys added by the v1 projection.
pub const MAX_WANTED_KEYS: usize = 4_096;
/// Maximum encoded page-driver request accepted at the ABI door.
pub const MAX_REQUEST_BYTES: usize = 1 << 20;
/// Maximum active page questions on one list handle.
/// Measured: each reply is up to MAX_REPLY_BYTES (256 KiB) held until read: 4 MiB a handle.
pub const MAX_QUESTIONS: usize = 16;
/// Maximum rows in a head or question slot.
pub const MAX_ROWS: usize = 200;
pub const HEAD_WINDOW: u16 = 20;

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct OpenRequest {
    pub sid: String,
    pub view: ListView,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct PageRequest {
    pub sid: String,
    pub kind: PageKind,
    #[serde(default)]
    pub key: Option<ListKey>,
    #[serde(default)]
    pub folder: Option<String>,
    #[serde(default)]
    pub cold: bool,
}

#[derive(Clone, Copy, Debug, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PageKind {
    Older,
    Family,
    Forks,
    Folder,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct NextRequest {
    pub sid: String,
    pub id: String,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct CloseRequest {
    pub sid: String,
    #[serde(default)]
    pub id: Option<String>,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub enum DriverError {
    Invalid(InvalidCode),
    Busy,
    Limit(&'static str),
    MissingQuestion,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub enum InvalidCode {
    Sid,
    Request,
    Page,
    Unsupported,
    Protocol(String),
}

impl InvalidCode {
    pub fn text(&self) -> String {
        match self {
            Self::Sid => "list.sid".into(),
            Self::Request => "list.request".into(),
            Self::Page => "list.page".into(),
            Self::Unsupported => "list.unsupported".into(),
            Self::Protocol(_) => "list.protocol".into(),
        }
    }
}

pub fn error_code(error: &DriverError) -> String {
    match error {
        DriverError::Invalid(code) => code.text(),
        DriverError::Busy => "list.busy".into(),
        DriverError::Limit(code) => (*code).into(),
        DriverError::MissingQuestion => "list.question".into(),
    }
}

/// The page-facing event. The fields deliberately contain no protocol cursor, edition, or
/// continuation value. `complete` is true only after a walk has no next page.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum ListEvent {
    Rows {
        sid: String,
        slot: String,
        upserts: Vec<Value>,
        remove: Vec<RowRef>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        complete: bool,
    },
    Page {
        sid: String,
        id: String,
        rows: Vec<Value>,
        #[serde(rename = "hasBefore")]
        has_before: bool,
        #[serde(rename = "hasAfter")]
        has_after: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        complete: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        #[serde(rename = "coldUnread")]
        cold_unread: bool,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        deeper: Vec<RowRef>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        missing: Vec<RowRef>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        unknown: Vec<RowRef>,
    },
    Origin {
        sid: String,
        origin: String,
        state: String,
    },
    On {
        sid: String,
    },
    Off {
        sid: Option<String>,
        code: String,
    },
    Error {
        sid: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        id: Option<String>,
        code: String,
    },
}

#[derive(Clone, Debug, Eq, Hash, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RowRef {
    pub origin: String,
    pub chat_id: String,
}

/// An event batch. The number is opaque to the page and is echoed to [`crate::page::ListDriver::taken`].
#[derive(Clone, Debug, PartialEq)]
pub struct ListBatch {
    pub number: u64,
    pub events: Vec<ListEvent>,
}

#[derive(Serialize)]
struct ListBatchJson<'a> {
    batch: u64,
    changes: &'a [ListEvent],
}

impl ListBatch {
    pub fn json(&self) -> Result<Vec<u8>, serde_json::Error> {
        serde_json::to_vec(&ListBatchJson { batch: self.number, changes: &self.events })
    }
}
