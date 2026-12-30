//! The upgrade of a fresh connection: the client names `_acpmux/v2` on its first line and reads
//! the daemon's reply, before any v2 frame.
//!
//! A daemon serves a connection as v1 until it reads that line, and one from before 2026-12-25
//! tells every v1 connection that the model catalog changed (`catalog.changed`), asked or not. So
//! notifications may stand before the reply. An upgraded connection hears none, so the caller
//! misses nothing it waits for.

use super::{Change, Client, Phase, wire};
use serde::{Serialize, de::DeserializeOwned};
use serde_json::Value;

/// The notifications skipped before the reply. A daemon that sends more and no reply is not
/// answering the upgrade.
const MAX_NOTIFICATIONS_BEFORE_UPGRADE: usize = 32;

/// Whether `value` is a JSON-RPC notification by its form: `method` and perhaps `params`, and no
/// `id`, `result` or `error`, nor any other member.
fn is_notification(value: &Value) -> bool {
    value.as_object().is_some_and(|members| {
        members.get("jsonrpc").and_then(Value::as_str) == Some("2.0")
            && members.get("method").is_some_and(Value::is_string)
            && members.keys().all(|key| matches!(key.as_str(), "jsonrpc" | "method" | "params"))
    })
}

impl<T> Client<T>
where
    T: Serialize + DeserializeOwned + Clone,
{
    /// The notifications skipped while this connection waits for its upgrade's reply: the owner of
    /// the transport bounds that wait from the first one.
    pub fn notifications_before_upgrade(&self) -> usize {
        self.notifications_before_upgrade
    }

    /// Takes bytes read while the connection waits for the upgrade's reply; returns how many.
    pub(super) fn received_upgrade(&mut self, bytes: &[u8]) -> usize {
        let Some(end) = bytes.iter().position(|b| *b == b'\n') else {
            self.line.extend_from_slice(bytes);
            if self.line.len() > wire::MAX_FRAME_BYTES {
                self.protocol_error("upgrade line too large");
            }
            return bytes.len();
        };
        self.line.extend_from_slice(bytes.get(..=end).unwrap_or(bytes));
        let reply = std::mem::take(&mut self.line);
        if reply.len() > wire::MAX_FRAME_BYTES {
            self.protocol_error("upgrade line too large");
            return bytes.len();
        }
        let Ok(value) = serde_json::from_slice::<Value>(&reply) else {
            self.protocol_error("malformed upgrade reply");
            return bytes.len();
        };
        if value.get("error").is_some_and(Value::is_object) {
            self.phase = Phase::Fallback;
            // Decision 225: each chat sub ends with one change before the fallback; the
            // list's subs stay for the caller's v1 feed.
            self.end_chats_surface_off();
            let rest = bytes.get(end.saturating_add(1)..).unwrap_or_default().to_vec();
            self.push_change(Change::Fallback(rest), None, 0, false);
            return bytes.len();
        }
        if is_notification(&value)
            && self.notifications_before_upgrade < MAX_NOTIFICATIONS_BEFORE_UPGRADE
        {
            self.notifications_before_upgrade = self.notifications_before_upgrade.saturating_add(1);
            return self.received_after_line(bytes, end);
        }
        let valid = value.get("id") == self.upgrade_id.as_ref()
            && value.pointer("/result/upgrade").and_then(Value::as_bool) == Some(true);
        if !valid {
            self.protocol_error(&format!("invalid upgrade reply: {}", self.reply_kind(&value)));
            return bytes.len();
        }
        // Decision 223: the reply names the surfaces granted; an older daemon's names none,
        // and it granted all the handle named.
        let granted = value
            .pointer("/result/surfaces")
            .and_then(Value::as_array)
            .map(|names| names.iter().filter_map(Value::as_str).map(str::to_owned).collect())
            .unwrap_or_else(|| self.surfaces.clone());
        self.granted = Some(granted);
        self.end_subs_not_granted();
        self.phase = Phase::Hello;
        self.queue_hello();
        self.received_after_line(bytes, end)
    }

    /// Goes on with what follows the line that ends at `end`; returns all that was taken.
    fn received_after_line(&mut self, bytes: &[u8], end: usize) -> usize {
        let line = end.saturating_add(1);
        let remainder = bytes.get(line..).unwrap_or_default();
        if remainder.is_empty() {
            return line;
        }
        line.saturating_add(self.received(remainder))
    }

    /// What a line that is no answer to the upgrade is, for its error: never its content.
    fn reply_kind(&self, value: &Value) -> &'static str {
        if is_notification(value) {
            "too many notifications before it"
        } else if !value.is_object() {
            "not a JSON-RPC message"
        } else if value.get("method").is_some() {
            "a message with a method"
        } else if value.get("id") != self.upgrade_id.as_ref() {
            "an answer to another request"
        } else if value.get("result").is_some() {
            "a result without the upgrade"
        } else {
            "neither a result nor an error"
        }
    }
}

#[cfg(test)]
#[path = "upgrade_tests.rs"]
mod tests;
