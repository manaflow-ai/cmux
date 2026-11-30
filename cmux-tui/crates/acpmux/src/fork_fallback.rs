//! What a new chat starts on when its fork (RFD 0168) does not happen, behind `cloud.autoCloud`.
//!
//! `_acpmux/place_chat` may answer `fork: {at: "fork", ...}`; the app then calls
//! `cloud.machine.fork`. Any refusal, error or timeout of that call falls back to the reply's
//! `placement` (the warm path): never a silent cold create. When that placement is a fresh Cloud
//! machine, the chat shows one line saying so. This module decides both, so the app only carries
//! them out: it reads `fallback` from the reply and never reasons about it.

use serde_json::{Value, json};

/// The one line a chat shows when it starts on a fresh Cloud machine instead of a copy.
pub const COLD_LINE: &str = "starting a fresh machine: no warm copy of this project yet";

/// The longest a fork call may take before the app keeps the warm path (RFD 0168: fork p50 37 to
/// 58 s on staging; past 90 s the chat should not wait on it).
pub const FORK_TIMEOUT_MS: u64 = 90_000;

/// The reply's `fallback`: the `placement` to start on when the fork does not happen, and `line`
/// when that start is a fresh Cloud machine.
pub fn fallback(placement: &Value) -> Value {
    let mut out = serde_json::Map::new();
    out.insert("placement".into(), placement.clone());
    out.insert("forkTimeoutMs".into(), json!(FORK_TIMEOUT_MS));
    if is_cold(placement) {
        out.insert("line".into(), json!(COLD_LINE));
    }
    Value::Object(out)
}

/// A placement on Cloud is a machine taken for this chat: with no fork, a fresh one.
fn is_cold(placement: &Value) -> bool {
    placement.get("at").and_then(Value::as_str) == Some("there")
        && placement.get("place").and_then(Value::as_str) == Some("cloud")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn here_keeps_the_chat_here_with_no_line() {
        let v = fallback(&json!({"at": "here"}));
        assert_eq!(v["placement"], json!({"at": "here"}));
        assert!(v.get("line").is_none(), "{v}");
        assert_eq!(v["forkTimeoutMs"], FORK_TIMEOUT_MS);
    }

    #[test]
    fn cloud_fallback_says_it_is_a_fresh_machine() {
        let v = fallback(&json!({"at": "there", "place": "cloud"}));
        assert_eq!(v["placement"]["place"], "cloud");
        assert_eq!(v["line"], COLD_LINE);
    }

    #[test]
    fn another_place_is_not_a_cold_create() {
        let v = fallback(&json!({"at": "there", "place": "ssh:box"}));
        assert!(v.get("line").is_none(), "{v}");
    }
}
