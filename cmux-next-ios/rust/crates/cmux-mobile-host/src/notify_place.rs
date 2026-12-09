//! Where a terminal notification's tab is, asked of the daemon one tab at a time.
//!
//! The daemon's `tab-place` (cmux-tui `spec/commands.md`) answers one tab's workspace and
//! kind, by surface, in a reply of one tab's size whatever the session holds. The terminal
//! watch (`notify_terminal.rs`) asks it when it has a notification to name. Nothing here
//! reads the tree for a daemon that has the command, and no tree event costs a request: the
//! watch read `list-workspaces` after every tree event, 6.7 MB each in a session of 1,488
//! workspaces.
//!
//! What a push is named with:
//! - the daemon lists the tab: its place, remembered (`Places`);
//! - it does not (`place: null`, a tab closed since): no place, and the remembered one is
//!   forgotten, so a push never names where the tab was;
//! - it cannot be asked (no connection, no reply in `ASK_WAIT`): the place it gave last;
//! - it has no such command (a daemon from before it refuses the line): one
//!   `list-workspaces` read for this notification, and the places of that tree.

use std::path::Path;
use std::time::Duration;

use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;

use crate::notify_content::{Place, PlaceMap, Places};

/// How long one request to the daemon may take.
pub const ASK_WAIT: Duration = Duration::from_secs(3);

/// The id of a request here: its reply is the line that carries it.
const ASK_ID: &str = "cmux-mobile-push-q";

/// Why a request has no result.
#[derive(Debug)]
enum Failed {
    /// The daemon answered `ok: false`.
    Refused(String),
    /// No connection, or no reply in `ASK_WAIT`.
    NoAnswer(String),
}

/// One request on a fresh connection to the daemon: its reply.
async fn request(socket: &Path, mut request: Value) -> Result<Value, Failed> {
    request["id"] = ASK_ID.into();
    let no_answer = |error: std::io::Error| Failed::NoAnswer(error.to_string());
    let read = async {
        let stream = UnixStream::connect(socket).await.map_err(no_answer)?;
        let (read, mut write) = stream.into_split();
        write.write_all(format!("{request}\n").as_bytes()).await.map_err(no_answer)?;
        let mut reader = BufReader::new(read);
        loop {
            let mut line = Vec::new();
            if reader.read_until(b'\n', &mut line).await.map_err(no_answer)? == 0 {
                return Err(Failed::NoAnswer("closed".to_owned()));
            }
            let Ok(value) = serde_json::from_slice::<Value>(&line) else { continue };
            if value.get("id").and_then(Value::as_str) == Some(ASK_ID) {
                return if value.get("ok").and_then(Value::as_bool) == Some(false) {
                    Err(Failed::Refused(value.get("error").map(Value::to_string).unwrap_or_default()))
                } else {
                    Ok(value)
                };
            }
        }
    };
    tokio::time::timeout(ASK_WAIT, read)
        .await
        .unwrap_or_else(|_| Err(Failed::NoAnswer("timed out".to_owned())))
}

/// Asks the daemon at `socket` where the tab of `surface` is and records the answer in
/// `places` (module doc).
pub async fn learn(socket: &Path, places: &Places, surface: u64) {
    match request(socket, json!({"cmd": "tab-place", "surface": surface})).await {
        Ok(reply) => places.learn(surface, reply.pointer("/data/place").and_then(Place::from_tab_place)),
        Err(Failed::NoAnswer(error)) => tracing::debug!(error, "tab-place for a push had no answer"),
        // A daemon from before `tab-place`: the whole tree, once, for this notification.
        Err(Failed::Refused(refusal)) => match request(socket, json!({"cmd": "list-workspaces"})).await {
            Ok(reply) => places.set(PlaceMap::from_workspaces(&reply)),
            Err(error) => tracing::debug!(refusal, ?error, "list-workspaces for a push place failed"),
        },
    }
}

#[cfg(test)]
#[path = "notify_place_tests.rs"]
mod tests;
