//! The phone's `list-personal` answers without `data.sessions`.
//!
//! The phone reads only `workspaces`, `groups`, `profiles` and `pins` of a
//! `list-personal` answer (CmuxMobileModel `WorkspaceArrangement`,
//! `WorkspaceGroups`). `sessions` is every session the Mac's home ever followed
//! with each one's capability list: on Leo's Mac (2026-11-28) 332 sessions,
//! 2.5 MB of a 3.8 MB answer, and the phone asks again on every tree event.
//! On his LAN link that answer queued every other channel behind it (link RTT
//! 244 to 870 ms, chat reads stalling into reopen loops, the terminal tab never
//! attaching). The daemon lane drops `sessions` from the answers to the
//! phone's own `list-personal` requests; every other line goes as it came.

use serde_json::Value;
use std::collections::HashSet;
use std::sync::Mutex;

/// Requests awaiting their answer, bounded: a daemon that never answers
/// cannot grow this past it.
const MAX_PENDING: usize = 64;

#[derive(Default)]
pub struct PersonalTrim {
    /// The JSON text of each pending `list-personal` request's `id`.
    pending: Mutex<HashSet<String>>,
}

impl PersonalTrim {
    /// A phone request line on its way to the daemon.
    pub fn observe_request(&self, line: &[u8]) {
        if !contains(line, b"list-personal") {
            return;
        }
        let Ok(request) = serde_json::from_slice::<Value>(line) else { return };
        if request.get("cmd").and_then(Value::as_str) != Some("list-personal") {
            return;
        }
        let Some(id) = request.get("id") else { return };
        let mut pending = self.pending.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if pending.len() < MAX_PENDING {
            pending.insert(id.to_string());
        }
    }

    /// A daemon line on its way to the phone (`line` may end with its newline).
    pub fn reply(&self, line: Vec<u8>) -> Vec<u8> {
        {
            let pending = self.pending.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            if pending.is_empty() {
                return line;
            }
        }
        // Only an answer carrying `sessions` is parsed: events and other answers pass untouched.
        if !contains(&line, b"\"sessions\"") {
            return line;
        }
        let newline = line.last() == Some(&b'\n');
        let body = if newline { &line[..line.len() - 1] } else { &line[..] };
        let Ok(mut reply) = serde_json::from_slice::<Value>(body) else { return line };
        let Some(id) = reply.get("id").map(Value::to_string) else { return line };
        if !self.pending.lock().unwrap_or_else(std::sync::PoisonError::into_inner).remove(&id) {
            return line;
        }
        let Some(data) = reply.get_mut("data").and_then(Value::as_object_mut) else { return line };
        if data.remove("sessions").is_none() {
            return line;
        }
        let Ok(mut out) = serde_json::to_vec(&reply) else { return line };
        if newline {
            out.push(b'\n');
        }
        out
    }
}

fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    haystack.windows(needle.len()).any(|w| w == needle)
}

#[cfg(test)]
#[path = "personal_trim_tests.rs"]
mod tests;
