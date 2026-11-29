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
mod tests {
    use super::*;
    use serde_json::json;

    fn line(v: Value) -> Vec<u8> {
        let mut out = serde_json::to_vec(&v).unwrap();
        out.push(b'\n');
        out
    }

    #[test]
    fn drops_sessions_from_the_phones_list_personal_answer_only() {
        let trim = PersonalTrim::default();
        trim.observe_request(br#"{"id":7,"cmd":"list-personal"}"#);
        let answer = json!({"id":7,"ok":true,"data":{
            "sessions":[{"session_id":"s","capabilities":["a","b"]}],
            "workspaces":[{"session_id":"s","workspace_key":"k","index":0,"group":null}],
            "groups":[],"profiles":[],"pins":[]}});
        let out: Value = serde_json::from_slice(&trim.reply(line(answer.clone()))).unwrap();
        let mut want = answer;
        want["data"].as_object_mut().unwrap().remove("sessions");
        assert_eq!(out, want);
        // Answered once: the same id again (another request's answer) passes as it came.
        let again = line(json!({"id":7,"ok":true,"data":{"sessions":[]}}));
        assert_eq!(trim.reply(again.clone()), again);
    }

    #[test]
    fn other_lines_pass_byte_for_byte() {
        let trim = PersonalTrim::default();
        trim.observe_request(br#"{"id":"a","cmd":"list-personal"}"#);
        let event = b"{\"event\":\"personal-changed\",\"sessions\":1}\n".to_vec();
        assert_eq!(trim.reply(event.clone()), event);
        let other = line(json!({"id":"b","ok":true,"data":{"sessions":[1]}}));
        assert_eq!(trim.reply(other.clone()), other);
        let workspaces = line(json!({"id":"a","ok":true,"data":{"workspaces":[]}}));
        assert_eq!(trim.reply(workspaces.clone()), workspaces);
    }

    #[test]
    fn a_request_naming_list_personal_elsewhere_is_not_tracked() {
        let trim = PersonalTrim::default();
        trim.observe_request(br#"{"id":1,"cmd":"send","text":"list-personal"}"#);
        let answer = line(json!({"id":1,"ok":true,"data":{"sessions":[]}}));
        assert_eq!(trim.reply(answer.clone()), answer);
    }
}
