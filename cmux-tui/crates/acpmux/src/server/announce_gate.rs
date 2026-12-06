//! One choke point in front of every `*_changed` notification a connection gets: a repeat of what
//! the connection was last told about the same thing is dropped. Each announce makes a client
//! wake, parse and often read again (`_acpmux/harnesses_changed` makes a page fetch the model
//! list), so a source that announces on a timer whether or not anything changed woke an idle app
//! all day: the 3-minute idle app pane test (tests/web_pane_idle_frames.rs) caught
//! `_acpmux/harnesses_changed` 3 times in 180 s with nothing changed. Fixing each source alone
//! leaves the next one to repeat it; here a repeat never leaves the daemon.
//!
//! What "the same thing" is: the method and the payload's own identity, when it has one (the
//! session, chat, window or peer a row notification is about), so a change of chat A does not
//! hide the next change of chat B. The payload is compared in a stable form: object keys sorted,
//! so two payloads built in a different key order still compare equal. Only an identical payload
//! is dropped; anything else goes and becomes the new last one. A connection is new state: a
//! reconnect hears everything again, and so does a connection after any request it sends (a
//! request can ask for state again). Row streams (`STREAMS`) and nudges (`NUDGES`) always pass.
//!
//! Bounded: past [`MAX_KEYS`] identities the memory is cleared (the next announce of each goes
//! through once), so a connection that watches many chats never grows it without end.

use std::collections::HashMap;
use std::hash::{Hash, Hasher};
use std::sync::Mutex;

use serde_json::Value;

use crate::no_panic::LockExt;

/// Identities remembered per connection at most.
pub(super) const MAX_KEYS: usize = 4096;

/// The fields that name what a row notification is about, first found wins.
const IDENTITY: &[&str] = &["sessionId", "chatId", "chat_id", "window", "peer", "name", "id"];

/// Announces whose payload does not carry the state they announce: `_acpmux/harnesses_changed`
/// names the harnesses while the model lists it says changed are read with `_acpmux/models`, and
/// `_acpmux/start_mode_changed` is `{}`. An identical payload can still mean "read again", so the
/// gate never drops one; their sources announce only on a real diff, once per change
/// (`hub/model_probe.rs` `ProbeBatch`, `model_lists` `changed`).
const NUDGES: &[&str] = &["_acpmux/harnesses_changed", "_acpmux/start_mode_changed"];

/// Row streams: each notice is a row or a diff of a list the client asked to follow, under that
/// list's own protocol (revisions, patches, a full resend on reopen), not a state announce. Two
/// equal notices there can be two different facts (one row of two peers, a window's full resend
/// after a reopen), so the gate never drops one: `tests/chats_window_owned.rs` and
/// `tests/god_daemon.rs`'s attach flood failed when it did.
const STREAMS: &[&str] = &[
    "_acpmux/session_changed",
    "_acpmux/chat_changed",
    "_acpmux/chats_window_changed",
    "_acpmux/peer_rows_changed",
];

/// A notification the gate covers: a state announce (`*_changed`, `*.changed`) that carries its
/// state.
pub(super) fn covers(method: &str) -> bool {
    method.ends_with("changed") && !NUDGES.contains(&method) && !STREAMS.contains(&method)
}

#[derive(Default)]
pub(super) struct AnnounceGate {
    last: Mutex<HashMap<String, u64>>,
}

impl AnnounceGate {
    /// Forgets what this connection was told: after its request, the next announce of each
    /// thing goes through once.
    pub(super) fn forget(&self) {
        self.last.lock_or_recover().clear();
    }

    /// Whether `method` with `params` says something this connection was not last told about the
    /// same thing; records it when it does. Any other method always passes.
    pub(super) fn fresh(&self, method: &str, params: Option<&Value>) -> bool {
        if !covers(method) {
            return true;
        }
        let key = match params.and_then(identity) {
            Some(id) => format!("{method}\u{0}{id}"),
            None => method.to_owned(),
        };
        let print = fingerprint(params);
        let mut last = self.last.lock_or_recover();
        if last.get(&key) == Some(&print) {
            return false;
        }
        if last.len() >= MAX_KEYS && !last.contains_key(&key) {
            last.clear();
        }
        last.insert(key, print);
        true
    }
}

/// What the payload is about: the first identity field at the top level, or in a `chat` object.
fn identity(params: &Value) -> Option<String> {
    let find = |v: &Value| {
        IDENTITY.iter().find_map(|k| match v.get(*k)? {
            Value::String(s) => Some(format!("{k}={s}")),
            Value::Number(n) => Some(format!("{k}={n}")),
            _ => None,
        })
    };
    find(params).or_else(|| params.get("chat").and_then(find).map(|id| format!("chat.{id}")))
}

/// A hash of `params` with every object's keys in sorted order.
fn fingerprint(params: Option<&Value>) -> u64 {
    let mut h = std::collections::hash_map::DefaultHasher::new();
    match params {
        Some(v) => stable(v, &mut h),
        None => 0u8.hash(&mut h),
    }
    h.finish()
}

fn stable(v: &Value, h: &mut impl Hasher) {
    match v {
        Value::Null => 0u8.hash(h),
        Value::Bool(b) => (1u8, b).hash(h),
        Value::Number(n) => (2u8, n.to_string()).hash(h),
        Value::String(s) => (3u8, s).hash(h),
        Value::Array(a) => {
            (4u8, a.len()).hash(h);
            for x in a {
                stable(x, h);
            }
        }
        Value::Object(o) => {
            (5u8, o.len()).hash(h);
            let mut keys: Vec<&String> = o.keys().collect();
            keys.sort();
            for k in keys {
                k.hash(h);
                stable(&o[k.as_str()], h);
            }
        }
    }
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "announce_gate_tests.rs"]
mod tests;
