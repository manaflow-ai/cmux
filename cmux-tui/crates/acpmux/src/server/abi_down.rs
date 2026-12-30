//! A connection whose hello named an older ABI revision (`abi_compat.rs`): its events and replies
//! written down to that revision just before they go out. Split from `mod.rs` (huge-files gate).

use super::Conn;
use crate::rpc::Message;
use serde_json::Value;
use std::sync::Arc;
use std::sync::atomic::Ordering;

impl Conn {
    /// `msg` written down to the older ABI revision this connection's hello named
    /// (`abi_compat.rs`); none when it reads this build's messages, or no rule changes `msg`.
    /// `reply_to` names a reply's request, whose rules a result follows.
    pub(super) fn written_down(&self, msg: &Message, reply_to: Option<&str>) -> Option<Message> {
        let to = self.abi_down.load(Ordering::Relaxed);
        if to == 0 {
            return None;
        }
        let kind = match msg {
            Message::Notification { method, .. } | Message::Request { method, .. } => {
                format!("event:{method}")
            }
            Message::Response { .. } => format!("response:{}", reply_to?),
        };
        if !crate::abi_compat::changes(&kind, to) {
            return None;
        }
        let mut copy = msg.clone();
        let changed = match &mut copy {
            Message::Notification { method, params: Some(params) }
            | Message::Request { method, params: Some(params), .. } => {
                crate::abi_compat::down_event(method, to, params)
            }
            Message::Response { result: Some(result), .. } => {
                reply_to.is_some_and(|m| crate::abi_compat::down_result(m, to, result))
            }
            _ => false,
        };
        changed.then_some(copy)
    }

    /// [`Self::written_down`] of a shared `session/update` line, parsed only when a rule
    /// changes that event for this connection's revision.
    pub(super) fn written_down_line(&self, line: &str) -> Option<String> {
        self.written_down_line_for(crate::rpc::method::SESSION_UPDATE, line)
    }

    /// Enqueues a pre-serialized notification line for a local raw-text connection, preserving
    /// durable gating, wire-size accounting, perf-watch accounting, and ABI write-down.
    // perf-hot: 1us acpmux-token-fanout (every streamed token, per attached connection)
    pub(super) fn send_notification_line(&self, method: &str, line: std::borrow::Cow<'_, str>) {
        self.raise_gate();
        if line.len() > crate::rpc::MAX_MESSAGE_BYTES {
            crate::wire_size::observe(crate::wire_size::What::Method(method), crate::rpc::OVER_CAP);
            self.left_out_too_large(Some(method), crate::rpc::OVER_CAP);
            return;
        }
        crate::wire_size::observe(crate::wire_size::What::Method(method), line.len());
        if crate::perf_watch::on() {
            self.perf_bytes(|| method.to_owned(), line.len());
        }
        if let Some(rewritten) = self.written_down_line_for(method, &line) {
            self.out.push(rewritten);
            return;
        }
        self.out.push(line.into_owned());
    }

    /// Enqueues a pre-serialized row notification line for a local raw-text connection,
    /// preserving durable gating, wire-size accounting, perf-watch accounting, ABI write-down,
    /// and row-superseding queue semantics (`outbound::Row`).
    pub(super) fn send_row_line(&self, method: &str, line: String, row: super::outbound::Row) {
        self.raise_gate();
        if line.len() > crate::rpc::MAX_MESSAGE_BYTES {
            crate::wire_size::observe(crate::wire_size::What::Method(method), crate::rpc::OVER_CAP);
            self.left_out_too_large(Some(method), crate::rpc::OVER_CAP);
            return;
        }
        crate::wire_size::observe(crate::wire_size::What::Method(method), line.len());
        if crate::perf_watch::on() {
            self.perf_bytes(|| method.to_owned(), line.len());
        }
        let line = self.written_down_line_for(method, &line).unwrap_or(line);
        self.out.lock().push_row(line, super::outbound::Lane::Bulk, row);
    }

    /// [`Self::written_down`] of a pre-serialized notification line for `method`, parsed only
    /// when a rule changes that event for this connection's revision.
    pub(super) fn written_down_line_for(&self, method: &str, line: &str) -> Option<String> {
        // perf-hot: one atomic load for a connection at this build's revision (every one today).
        let to = self.abi_down.load(Ordering::Relaxed);
        if to == 0 {
            return None;
        }
        let kind = format!("event:{method}");
        if !crate::abi_compat::changes(&kind, to) {
            return None;
        }
        let mut value: Value = serde_json::from_str(line).ok()?;
        let params = value.get_mut("params")?;
        if !crate::abi_compat::down_event(method, to, params) {
            return None;
        }
        let mut out = value.to_string();
        if line.ends_with('\n') {
            out.push('\n');
        }
        Some(out)
    }

    /// An already serialized `result` of a `method` request, written down like
    /// [`Self::written_down`]; the same `Arc` when nothing changes.
    pub(super) fn written_down_result(
        &self,
        method: Option<&str>,
        result: Arc<String>,
    ) -> Arc<String> {
        let to = self.abi_down.load(Ordering::Relaxed);
        let Some(method) = method.filter(|_| to != 0) else { return result };
        if !crate::abi_compat::changes(&format!("response:{method}"), to) {
            return result;
        }
        let Ok(mut value) = serde_json::from_str::<Value>(&result) else { return result };
        if !crate::abi_compat::down_result(method, to, &mut value) {
            return result;
        }
        Arc::new(value.to_string())
    }
}
