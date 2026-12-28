//! The page an attach or events verb asks for, as acpmux takes it.

use serde::Deserialize;
use serde_json::{Value, json};

use super::{MAX_KINDS, MAX_PAGE, MAX_PAGE_BYTES, Refusal, SurfaceId};
use crate::panic_free::JsonFields;

/// `visible` on `agent-session-attach` and `agent-session-observe`: false shows the chat and
/// starts no agent, releases no held work and marks nothing seen.
pub const AGENT_SESSION_VISIBLE_CAPABILITY: &str = "agent-session-visible-v1";

/// Page params shared by attach and events.
#[derive(Deserialize, Default)]
pub(super) struct PageParams {
    pub(super) surface: SurfaceId,
    #[serde(default)]
    pub(super) after_seq: Option<u64>,
    #[serde(default)]
    pub(super) before_seq: Option<u64>,
    #[serde(default)]
    pub(super) limit: Option<u64>,
    #[serde(default)]
    pub(super) kinds: Option<Vec<String>>,
    #[serde(default)]
    pub(super) max_bytes: Option<u64>,
    /// Attach and observe: false when the client only shows the chat, so acpmux reads the attach
    /// as a read (`agent-session-visible-v1`). Absent: an open, as before.
    #[serde(default)]
    pub(super) visible: Option<bool>,
}

pub(super) fn page_params(
    session: &str,
    params: &PageParams,
    attach: bool,
) -> Result<Value, Refusal> {
    let mut out =
        json!({"sessionId": session, "limit": params.limit.unwrap_or(200).clamp(1, MAX_PAGE)});
    if let Some(after) = params.after_seq {
        out.insert("afterSeq", json!(after));
    }
    if let Some(before) = params.before_seq {
        out.insert("beforeSeq", json!(before));
    }
    if let Some(kinds) = &params.kinds {
        let valid = kinds.len() <= MAX_KINDS
            && kinds.iter().all(|kind| {
                (1..=64).contains(&kind.len())
                    && kind.bytes().all(|b| b.is_ascii_lowercase() || b == b'_' || b == b'.')
            });
        if !valid {
            return Err(Refusal::BadRequest);
        }
        out.insert("kinds", json!(kinds));
    }
    if let Some(bytes) = params.max_bytes {
        if bytes == 0 {
            return Err(Refusal::BadRequest);
        }
        out.insert("maxBytes", json!(bytes.min(MAX_PAGE_BYTES as u64)));
    }
    if attach {
        out.insert("eventStream", json!(true));
        // The page opening the chat asks for its newest records at once, as the app's local
        // attach does (`direct.ts` `sendAttach`): waiting for a restarted daemon's log restore
        // of a long chat outlasted `CALL_TIMEOUT`, and the remote chat opened empty.
        out.insert("waitLogs", json!(false));
        if let Some(visible) = params.visible {
            out.insert("visible", json!(visible));
        }
    }
    Ok(out)
}
