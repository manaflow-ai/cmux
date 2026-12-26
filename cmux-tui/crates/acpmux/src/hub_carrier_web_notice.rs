//! The notification that a browser new to this machine opened its session: the session daemon's own
//! `notification.create`, as `cmux notify` posts it. Its idempotency key names the browser, so the
//! daemon posts it once for each, also after this process or that one starts again.

use std::path::PathBuf;
use std::time::Duration;

use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};

// timeout: the daemon answers a local request at once; the notification is best effort past it.
const NOTICE_WAIT: Duration = Duration::from_secs(10);
/// The longest answer to it.
const NOTICE_REPLY_BYTES: u64 = 64 * 1024;

fn request(browser: &str) -> Value {
    json!({
        "protocol": "cmux.protocol/2",
        "type": "request",
        "id": "web-browser",
        "operation": "notification.create",
        "idempotency_key": format!("web-browser:{browser}"),
        "params": {
            "machine": "current",
            "session": "current",
            "level": "warning",
            "title": "A new browser opened this computer",
            "body": "A browser signed in to your cmux account can now use the terminals here. \
                     If this was not you, turn off signed-in browsers in cmux Settings.",
        },
    })
}

/// Post it for the browser whose key has the fingerprint `browser`.
pub(super) async fn tell(socket: PathBuf, browser: String) {
    let posted = tokio::time::timeout(NOTICE_WAIT, post(&socket, &browser)).await;
    if let Err(why) = posted.unwrap_or_else(|_| Err("no answer".into())) {
        tracing::warn!(target: "audit", %browser, "the new browser's notification failed: {why}");
    }
}

async fn post(socket: &std::path::Path, browser: &str) -> Result<(), String> {
    let session = super::connect_session(socket).await.map_err(|e| e.to_string())?;
    let (read, mut write) = tokio::io::split(session);
    let line = format!("{}\n", request(browser));
    write.write_all(line.as_bytes()).await.map_err(|e| e.to_string())?;
    write.flush().await.map_err(|e| e.to_string())?;
    let mut reply = String::new();
    let mut reader = BufReader::new(read.take(NOTICE_REPLY_BYTES));
    reader.read_line(&mut reply).await.map_err(|e| e.to_string())?;
    let reply: Value = serde_json::from_str(&reply).map_err(|e| e.to_string())?;
    match reply.get("error").filter(|error| !error.is_null()) {
        Some(error) => Err(error.to_string()),
        None => Ok(()),
    }
}
