//! `_acpmux/render_post {sessionId, html, title?}`: a live page drawn in a chat from outside it,
//! with no turn and no agent tokens (`acpmux render SESSION FILE`). The chat's journal gets a mux
//! `render_card` record `{html, title?, bytes}`, a transcript kind (`hub/paging.rs`) that the
//! chat draws as the same sandboxed render card a `render` tool call draws (webviews
//! `direct.ts`, `RenderCard.tsx`). The agent never reads it: it is not a prompt.
//!
//! What it is for (cmuxterm-hq RFD 0150, live artifacts in chat; ask-5679bffc82): a lane that
//! changed a UI builds the touched gallery entry into one offline page (`bun run gallery:card`)
//! and puts it, interactive, into the person's chat, so they see the change without a build or a
//! relaunch. The page travels in the record, so the card draws on every client of the chat.
//!
//! Never from a Web client, or a peer forwarding for one: only this machine (its socket, its
//! app, a lane reaching it) posts pages, as `host_notice.rs`.

use crate::hub::{Control, Hub};
use crate::rpc::RpcError;
use crate::server::Conn;
use serde_json::{Map, Value, json};
use std::sync::Arc;

/// The method name.
pub(super) const METHOD: &str = "_acpmux/render_post";
/// The record kind.
pub const KIND: &str = "render_card";
/// The largest page, in UTF-8 bytes: the `render` tool's cap (cmux-tui `render_tool.rs`).
pub const MAX_HTML_BYTES: usize = 1 << 20;
/// The longest card heading, in characters: the `render` tool's.
pub const MAX_TITLE_CHARS: usize = 200;

/// The record a post appends: the page as given, a trimmed one-line title when one is named.
pub fn record(html: &str, title: Option<&str>) -> Result<Value, RpcError> {
    if html.trim().is_empty() {
        return Err(RpcError::invalid_params("html is empty"));
    }
    if html.len() > MAX_HTML_BYTES {
        return Err(RpcError::invalid_params(format!(
            "html is larger than {} KiB",
            MAX_HTML_BYTES >> 10
        )));
    }
    let mut msg = Map::new();
    msg.insert("html".into(), json!(html));
    msg.insert("bytes".into(), json!(html.len()));
    if let Some(title) = title.map(str::trim).filter(|t| !t.is_empty()) {
        if title.contains(['\n', '\r']) {
            return Err(RpcError::invalid_params("title is one line"));
        }
        if title.chars().count() > MAX_TITLE_CHARS {
            return Err(RpcError::invalid_params(format!(
                "title is at most {MAX_TITLE_CHARS} characters"
            )));
        }
        msg.insert("title".into(), json!(title));
    }
    Ok(Value::Object(msg))
}

pub(super) async fn handle(hub: &Arc<Hub>, conn: &Conn, params: &Value) -> Result<Value, RpcError> {
    if crate::server::remote_guard::control_of(conn.origin, conn.auth, params) == Control::Web {
        return Err(RpcError::new(-32000, "a render card is posted only from this machine"));
    }
    let Some(html) = params.get("html").and_then(Value::as_str) else {
        return Err(RpcError::invalid_params("html must be a string"));
    };
    let title = match params.get("title") {
        None | Some(Value::Null) => None,
        Some(Value::String(title)) => Some(title.as_str()),
        Some(_) => return Err(RpcError::invalid_params("title must be a string")),
    };
    let msg = record(html, title)?;
    let session = hub.resolve(crate::server::session_key(params)?)?;
    let bytes = html.len();
    let (hub, s) = (hub.clone(), session.clone());
    let rec = tokio::task::spawn_blocking(move || hub.append(&s, "mux", KIND, msg))
        .await
        .map_err(|e| RpcError::internal(e.to_string()))?;
    Ok(json!({"posted": true, "sessionId": session.id, "seq": rec.seq, "bytes": bytes}))
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "render_post_tests.rs"]
mod tests;
