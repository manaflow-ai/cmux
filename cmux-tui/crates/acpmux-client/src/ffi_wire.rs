//! Direct JSON wire serialization for C ABI replies and changes, avoiding intermediate `Value` DOMs.

use crate::Change;
use crate::chat::ChatChange;
use crate::ffi::FolderChangeJson;
use crate::wire::{Origin, PageResult};
use serde::Serialize;
use serde_json::Value;

#[derive(Serialize)]
pub(crate) struct SidReply<'a> {
    pub(crate) sid: &'a str,
}

#[derive(Serialize)]
pub(crate) struct IdReply<'a> {
    pub(crate) id: &'a str,
}

#[derive(Serialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
enum ChangeWire<'a> {
    Page {
        page: &'a PageResult<Value>,
    },
    Summary {
        sid: &'a str,
        seq: u64,
        summary: &'a Value,
        replay: bool,
    },
    Left {
        sid: &'a str,
        seq: u64,
        summary: &'a Value,
        replay: bool,
    },
    Gone {
        sid: &'a str,
        seq: u64,
        origin: &'a str,
        #[serde(rename = "chatId")]
        chat_id: &'a str,
        why: &'a Option<String>,
        replay: bool,
    },
    Origin {
        sid: &'a str,
        seq: u64,
        origin: &'a Origin,
        replay: bool,
    },
    Queue {
        sid: &'a str,
        seq: u64,
        bytes: u64,
        replay: bool,
    },
    ResumeEnd {
        sid: &'a str,
        cursor: u64,
    },
    Unconfirmed {
        sid: &'a str,
    },
    Whole {
        sid: &'a str,
        cursor: u64,
    },
    Dropped {
        sid: &'a str,
        cursor: Option<u64>,
        #[serde(rename = "newSid")]
        new_sid: &'a Option<String>,
    },
    Error {
        method: &'a str,
        sid: &'a Option<String>,
        id: &'a Option<String>,
        code: &'a str,
    },
    Fallback {
        bytes: &'a [u8],
    },
}

/// Serializes a client change directly to JSON bytes without allocating an intermediate `Value` DOM.
/// Chat changes preserve their raw row bytes, and blob changes append a newline followed by raw bytes.
pub(crate) fn change_bytes(change: Change<Value>) -> Result<Vec<u8>, serde_json::Error> {
    match change {
        Change::Window(window) => serde_json::to_vec(&window),
        Change::Page(page) => serde_json::to_vec(&ChangeWire::Page { page: &page }),
        Change::FolderWindow(window) => {
            serde_json::to_vec(&FolderChangeJson::FolderWindow { window })
        }
        Change::FolderPage(page) => serde_json::to_vec(&FolderChangeJson::FolderPage { page }),
        Change::Folder { sid, seq, row, replay } => {
            serde_json::to_vec(&FolderChangeJson::Folder { sid, seq, row, replay })
        }
        Change::FolderGone { sid, seq, origin, folder, replay } => {
            serde_json::to_vec(&FolderChangeJson::FolderGone { sid, seq, origin, folder, replay })
        }
        Change::Summary { sid, seq, summary, replay } => {
            serde_json::to_vec(&ChangeWire::Summary { sid: &sid, seq, summary: &summary, replay })
        }
        Change::Left { sid, seq, summary, replay } => {
            serde_json::to_vec(&ChangeWire::Left { sid: &sid, seq, summary: &summary, replay })
        }
        Change::Gone { sid, seq, origin, chat_id, why, replay } => {
            serde_json::to_vec(&ChangeWire::Gone {
                sid: &sid,
                seq,
                origin: &origin,
                chat_id: &chat_id,
                why: &why,
                replay,
            })
        }
        Change::Origin { sid, seq, origin, replay } => {
            serde_json::to_vec(&ChangeWire::Origin { sid: &sid, seq, origin: &origin, replay })
        }
        Change::Queue { sid, seq, bytes, replay } => {
            serde_json::to_vec(&ChangeWire::Queue { sid: &sid, seq, bytes, replay })
        }
        Change::ResumeEnd { sid, cursor } => {
            serde_json::to_vec(&ChangeWire::ResumeEnd { sid: &sid, cursor: cursor.0 })
        }
        Change::Unconfirmed { sid } => serde_json::to_vec(&ChangeWire::Unconfirmed { sid: &sid }),
        Change::Whole { sid, cursor } => {
            serde_json::to_vec(&ChangeWire::Whole { sid: &sid, cursor: cursor.0 })
        }
        Change::Dropped { sid, cursor, new_sid } => serde_json::to_vec(&ChangeWire::Dropped {
            sid: &sid,
            cursor: cursor.map(|c| c.0),
            new_sid: &new_sid,
        }),
        Change::Error { method, sid, id, code } => serde_json::to_vec(&ChangeWire::Error {
            method: &method,
            sid: &sid,
            id: &id,
            code: &code,
        }),
        Change::Fallback(bytes) => serde_json::to_vec(&ChangeWire::Fallback { bytes: &bytes }),
        Change::Chat(change) => {
            let mut out = serde_json::to_vec(&change)?;
            if let ChatChange::Blob { bytes, .. } = &change {
                out.reserve(1 + bytes.len());
                out.push(b'\n');
                out.extend_from_slice(bytes);
            }
            Ok(out)
        }
    }
}
