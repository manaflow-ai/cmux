//! The `chief` service's line filter: a paired phone of the Mac's owner
//! talking to the Chief's conversation owner (the cmux-tui session
//! `cmux-chief-<hash>` of `~/.cmux/chief/<account>`,
//! plans/cmux-next/home-state-ownership.md).
//!
//! cmux-mobile-host reaches that daemon over its Unix socket, so the daemon
//! treats every line as the Mac owner's own trusted connection (`user_local`),
//! the principal the Mac app's Chief uses too. A paired phone is the Mac's
//! person and does what the Mac app does with Chief (T45; Aziz: "remove every
//! single thing that blocks the phone from doing something on the mac"):
//! every command, op, message part and `cmux.protocol/2` operation goes to
//! the owner, about any conversation (with agents or with other people), and
//! every event the owner sends comes back. The owner answers the phone as it
//! answers the Mac app: it stamps the actor from the connection and validates
//! every op itself.
//!
//! What stays here is identity and framing, never a narrowing of what the
//! person may do:
//!
//! - Identity: the phone never becomes an agent, another person or the cmux
//!   app's own connection. `conversation-agent-token`, `conversation-bind` and
//!   `client-hello` are refused, as are the agent-only op fields `answers` and
//!   `answers_pending`, a launch `credential` on any line, and an `origin`
//!   claim on a `cmux.protocol/2` request. A `question.answer` counts only
//!   with the phone's signed approval (`chief_answers.rs`); `approval` rides
//!   on that op alone and is stripped before the line goes on.
//! - Framing: one JSON object of at most 4 MiB per line, with a string or
//!   unsigned integer `id` that is not reused while it waits, and at most
//!   `MAXIMUM_IN_FLIGHT` waiting. A reply reaches the phone only for its own
//!   waiting request, once; events pass.
//! - `home-inbox` windows (`offset`/`limit`, `ids`): pagination cut here from
//!   the owner's whole list, within the bounds below.
//!
//! These open rules are a phone's only. A machine peer (a Mac or Linux
//! computer the person paired with a Control grant) keeps the rules this lane
//! had before T45: `ChiefPolicy::for_machine()`, in `chief_policy/machine.rs`.

mod machine;

use std::collections::HashMap;
use std::sync::{Arc, Mutex, PoisonError};

use serde_json::{Map, Value};

use crate::policy::{MAXIMUM_LINE_BYTES, Verdict, error_line};

/// Commands that would make this connection someone else:
/// `conversation-agent-token` mints the credential of an agent or another
/// person, `conversation-bind` speaks as one, and `client-hello` claims the
/// cmux app's own connection role (the verified app approves pairings and
/// mints launch credentials).
const IDENTITY_COMMANDS: &[&str] = &["conversation-agent-token", "conversation-bind", "client-hello"];

/// `conversation-op` op fields only an agent's turn reply carries.
const AGENT_OP_FIELDS: &[&str] = &["answers", "answers_pending"];

/// Requests a phone may have waiting for a reply at once.
pub const MAXIMUM_IN_FLIGHT: usize = 256;

/// The most rows one windowed `home-inbox` reply carries.
pub const HOME_INBOX_WINDOW_MAX: u64 = 500;
/// The most conversations one `home-inbox` `ids` read names.
pub const HOME_INBOX_IDS_MAX: usize = 64;

/// A window of the owner's Home list, cut here from its whole reply (a
/// machine's after its scope narrowed it), so its positions and `total` count
/// the list the peer sees. The phone reads its first
/// screen with `limit` alone, and a row an event names with `ids` (each row
/// then carries its `index` in the whole list), instead of every row on every
/// change (cmux-next-ios/design/instant-perf.md, `home_list_first_screen`,
/// `home_list_one_row_update`). The owner never sees these params. A host
/// without this refuses them, and the phone falls back to the whole list.
#[derive(Debug, Clone, PartialEq, Eq)]
enum InboxWindow {
    Range { offset: usize, limit: usize },
    Ids(Vec<String>),
}

/// Every forwarded request waiting for its reply, by `id` (as JSON text),
/// with the window its `home-inbox` reply is cut to, if any.
type InFlight = HashMap<String, Option<InboxWindow>>;

/// The per-channel policy; clones share one table of waiting requests (one
/// per direction).
#[derive(Debug, Clone, Default)]
pub struct ChiefPolicy {
    /// An id is never reused while it waits, so a reply cannot be taken for
    /// another request's.
    in_flight: Arc<Mutex<InFlight>>,
    /// Supervised: a `question.answer` counts only with this phone's signed
    /// approval (`chief_answers.rs`). None (unsupervised): no keys to check.
    answers: Option<crate::chief_answers::AnswerCheck>,
    /// A machine peer's rules (`for_machine`), which judge every line in
    /// place of the phone's.
    machine: Option<machine::MachineChief>,
}

impl ChiefPolicy {
    /// A phone's policy.
    pub fn new() -> Self {
        Self::default()
    }

    /// A paired phone's policy: its `question.answer`s need the phone's signature.
    pub fn signed(answers: crate::chief_answers::AnswerCheck) -> Self {
        Self { answers: Some(answers), ..Self::default() }
    }

    /// This policy for a machine peer instead of a phone: the rules the lane
    /// had before T45, unchanged, with the same answer check.
    #[must_use]
    pub fn for_machine(self) -> Self {
        let machine = machine::MachineChief::new(self.answers.clone());
        Self { machine: Some(machine), ..self }
    }

    fn with_in_flight<T>(&self, f: impl FnOnce(&mut InFlight) -> T) -> T {
        f(&mut self.in_flight.lock().unwrap_or_else(PoisonError::into_inner))
    }

    /// Judge one newline-stripped request line.
    pub fn evaluate(&self, line: &[u8]) -> Verdict {
        if let Some(machine) = &self.machine {
            return machine.evaluate(line);
        }
        if line.len() > MAXIMUM_LINE_BYTES {
            return Verdict::Refuse(error_line(None, "too_large", "request exceeds 4 MiB"));
        }
        let Ok(Value::Object(object)) = serde_json::from_slice::<Value>(line) else {
            return Verdict::Refuse(error_line(None, "bad_request", "request is not a JSON object"));
        };
        let id = object.get("id");
        // Every request names itself, so its reply is matched to it alone.
        let Some(key) = id.filter(|id| id.is_string() || id.is_u64()).map(Value::to_string) else {
            return Verdict::Refuse(error_line(id, "bad_request", "a request needs a string or integer id"));
        };
        let busy = self.with_in_flight(|in_flight| {
            if in_flight.contains_key(&key) {
                Some("this id is still waiting for its reply")
            } else if in_flight.len() >= MAXIMUM_IN_FLIGHT {
                Some("too many requests waiting")
            } else {
                None
            }
        });
        if let Some(why) = busy {
            return Verdict::Refuse(error_line(id, "bad_request", why));
        }
        // A `protocol` member makes the line a `cmux.protocol/2` message (the
        // owner's own test); its refusals are v2 failure responses.
        let resource = object.contains_key("protocol");
        let refuse = |why: &str| {
            Verdict::Refuse(if resource {
                resource_refusal(id, why)
            } else {
                error_line(id, "forbidden", why)
            })
        };
        // A launch credential would make the request an agent session's.
        if object.contains_key("credential") {
            return refuse("a phone presents no launch credential");
        }
        if resource {
            if object.contains_key("origin") {
                return refuse("a phone claims no origin");
            }
            if object.contains_key("approval") {
                return refuse("approval is only for question.answer");
            }
            self.with_in_flight(|in_flight| in_flight.insert(key, None));
            return Verdict::Forward;
        }
        let Some(command) = object.get("cmd").and_then(Value::as_str) else {
            return Verdict::Refuse(error_line(id, "bad_request", "missing cmd"));
        };
        if IDENTITY_COMMANDS.contains(&command) {
            return refuse(&format!("{command} would make this phone someone else"));
        }
        let op = object.get("op").filter(|_| command == "conversation-op");
        if let Some(field) =
            op.and_then(|op| AGENT_OP_FIELDS.iter().copied().find(|field| op.get(*field).is_some()))
        {
            return refuse(&format!("{command}: {field} is an agent's turn reply field"));
        }
        let mut rewrite = None;
        match op {
            Some(op) if op.get("kind").and_then(Value::as_str) == Some("question.answer") => {
                // A question's answer may grant something: it counts with the
                // iPhone's Face ID signature only (chief_answers.rs).
                if let Some(check) = &self.answers {
                    let conversation = object.get("conversation").and_then(Value::as_str).unwrap_or_default();
                    if let Err(why) = check.verify(conversation, op, object.get("approval")) {
                        return refuse(&format!("{command}: {why}"));
                    }
                }
                if object.contains_key("approval") {
                    let mut stripped = object.clone();
                    stripped.remove("approval");
                    rewrite = serde_json::to_vec(&Value::Object(stripped)).ok();
                }
            }
            _ if object.contains_key("approval") => {
                return refuse(&format!("{command}: approval is only for question.answer"));
            }
            _ => {}
        }
        let mut window = None;
        if command == "home-inbox" {
            match inbox_window(&object) {
                Ok(asked) => window = asked,
                Err(why) => {
                    return Verdict::Refuse(error_line(id, "bad_request", &format!("{command}: {why}")));
                }
            }
            if window.is_some() {
                // The owner reads its whole list; the window is cut from its reply.
                let mut stripped = object.clone();
                for key in ["offset", "limit", "ids"] {
                    stripped.remove(key);
                }
                rewrite = serde_json::to_vec(&Value::Object(stripped)).ok();
            }
        }
        self.with_in_flight(|in_flight| in_flight.insert(key, window));
        match rewrite {
            Some(line) => Verdict::Rewrite(line),
            None => Verdict::Forward,
        }
    }

    /// Filter one newline-stripped line from the owner: `None` drops it,
    /// `Some` is what the peer gets (the line itself, or a windowed copy).
    pub fn filter_reply(&self, line: &[u8]) -> Option<Vec<u8>> {
        if let Some(machine) = &self.machine {
            return machine.filter_reply(line);
        }
        let Ok(Value::Object(mut object)) = serde_json::from_slice::<Value>(line) else {
            // Nothing the owner sends is not a JSON object; drop it.
            return None;
        };
        // An event (a v12 `event` line, or a v2 `stream_item`/`stream_end`,
        // which names its stream and no request) is for this connection's own
        // subscriptions: every one reaches the phone.
        let id = match object.get("id") {
            Some(id) if !object.get("event").is_some_and(Value::is_string) => id.to_string(),
            _ => return Some(line.to_vec()),
        };
        // Only replies to requests this phone sent, each once.
        let window = self.with_in_flight(|in_flight| in_flight.remove(&id))?;
        // The owner's acpmux socket is a path in the person's home, said for hostd's own probe
        // (`lane_mark.rs`), which never comes through here: a phone's own `set-client-info` on a
        // lane hostd left unmarked never learns it.
        let socket = object
            .get_mut("data")
            .and_then(Value::as_object_mut)
            .and_then(|data| data.remove("acpmux_socket"));
        let Some(window) = window else {
            return match socket {
                Some(_) => serde_json::to_vec(&Value::Object(object)).ok(),
                None => Some(line.to_vec()),
            };
        };
        let Some(Value::Object(data)) = object.get_mut("data") else { return Some(line.to_vec()) };
        let all = match data.remove("rows") {
            Some(Value::Array(all)) => all,
            _ => Vec::new(),
        };
        cut_window(data, all, window);
        serde_json::to_vec(&Value::Object(object)).ok()
    }
}

/// Puts `rows` cut to `window` into a `home-inbox` reply's `data`: `total`
/// counts every row given, a range adds its `offset`, and an `ids` read adds
/// the whole order's digest and each row's `index` in it.
fn cut_window(data: &mut Map<String, Value>, rows: Vec<Value>, window: InboxWindow) {
    data.insert("total".into(), Value::from(rows.len()));
    let rows: Vec<Value> = match window {
        InboxWindow::Range { offset, limit } => {
            data.insert("offset".into(), Value::from(offset));
            rows.into_iter().skip(offset).take(limit).collect()
        }
        InboxWindow::Ids(ids) => {
            data.insert("order".into(), Value::from(order_digest(&rows)));
            rows.into_iter()
                .enumerate()
                .filter(|(_, row)| {
                    row.get("id")
                        .and_then(Value::as_str)
                        .is_some_and(|id| ids.iter().any(|asked| asked == id))
                })
                .map(|(index, mut row)| {
                    if let Value::Object(fields) = &mut row {
                        fields.insert("index".into(), Value::from(index));
                    }
                    row
                })
                .collect()
        }
    };
    data.insert("rows".into(), Value::Array(rows));
}

/// The whole list's order as one digest (FNV-1a 64 over each row id and a newline,
/// lowercase hex), sent with an `ids` read: a phone that placed rows by their index checks
/// its list against it, and reads the whole list when two moves crossed.
fn order_digest(rows: &[Value]) -> String {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for row in rows {
        let id = row.get("id").and_then(Value::as_str).unwrap_or_default();
        for byte in id.bytes().chain(std::iter::once(b'\n')) {
            hash ^= u64::from(byte);
            hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
        }
    }
    format!("{hash:x}")
}

/// The window a `home-inbox` asks for, if any: `limit` (1-500) rows from
/// `offset` (default 0), or the rows of 1-64 conversation ids (`ids`), never
/// both. Its bounds keep one reply and the request's work small.
fn inbox_window(object: &Map<String, Value>) -> Result<Option<InboxWindow>, String> {
    let number = |key: &str| -> Result<Option<u64>, String> {
        match object.get(key) {
            None => Ok(None),
            Some(value) => {
                value.as_u64().map(Some).ok_or_else(|| format!("{key} is not an unsigned integer"))
            }
        }
    };
    let offset = number("offset")?;
    let limit = number("limit")?;
    if let Some(ids) = object.get("ids") {
        if offset.is_some() || limit.is_some() {
            return Err("ids takes no offset or limit".into());
        }
        let Some(ids) = ids.as_array().filter(|ids| !ids.is_empty() && ids.len() <= HOME_INBOX_IDS_MAX)
        else {
            return Err(format!("ids must be 1-{HOME_INBOX_IDS_MAX} conversation ids"));
        };
        let ids = ids
            .iter()
            .map(|id| id.as_str().map(str::to_owned))
            .collect::<Option<Vec<_>>>()
            .ok_or("ids must be strings")?;
        return Ok(Some(InboxWindow::Ids(ids)));
    }
    match (offset, limit) {
        (None, None) => Ok(None),
        (_, None) => Err("offset needs a limit".into()),
        (offset, Some(limit)) => {
            if !(1..=HOME_INBOX_WINDOW_MAX).contains(&limit) {
                return Err(format!("limit must be 1-{HOME_INBOX_WINDOW_MAX}"));
            }
            let offset = usize::try_from(offset.unwrap_or(0)).map_err(|_| "offset is too large")?;
            // At most 500 by the check above.
            let limit = usize::try_from(limit).unwrap_or(usize::MAX);
            Ok(Some(InboxWindow::Range { offset, limit }))
        }
    }
}

/// A v2 failure response, so the phone's resource client reads it as one.
fn resource_refusal(id: Option<&Value>, why: &str) -> String {
    serde_json::json!({
        "protocol": "cmux.protocol/2",
        "type": "response",
        "id": id.cloned().unwrap_or(Value::Null),
        "ok": false,
        "error": {"code": "origin.forbidden", "message": why, "details": {"reason": "phone_policy"}, "retryable": false},
    })
    .to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const CHIEF: &str = "conv_01JCHIEF000000000000000000";
    const OTHER: &str = "conv_01JOTHER000000000000000000";
    const REMOTE: &str = "conv_01JREMOTE00000000000000000";
    const CLOUD: &str = "conv_01JCLOUD0000000000000000000";

    fn line(value: &Value) -> Vec<u8> {
        value.to_string().into_bytes()
    }

    /// The phone's request goes to the owner as it came, and the owner's reply
    /// comes back to the phone as it came (which frees its id).
    fn round_trip(policy: &ChiefPolicy, request: &Value) {
        assert_eq!(policy.evaluate(&line(request)), Verdict::Forward, "{request}");
        let reply = json!({"id": request["id"], "ok": true, "data": {}});
        assert_eq!(policy.filter_reply(&line(&reply)), Some(line(&reply)), "{request}");
    }

    /// The refusal the phone gets for `request`, parsed.
    fn refused(policy: &ChiefPolicy, request: &Value) -> Value {
        match policy.evaluate(&line(request)) {
            Verdict::Refuse(answer) => serde_json::from_str(&answer).unwrap(),
            other => panic!("{other:?} for {request}"),
        }
    }

    /// Supervised, a question answer needs the phone's signed approval
    /// (chief_answers.rs has the signature cases); approval rides only on one.
    #[test]
    fn a_paired_links_question_answer_needs_its_approval() {
        let trust = crate::pairing::DeviceTrust::default();
        let signed = ChiefPolicy::signed(crate::chief_answers::AnswerCheck {
            mac: "mac".into(),
            phone: "phone".into(),
            trust: tokio::sync::watch::channel(Some(trust)).1,
            spent: Arc::default(),
        });
        let answer = json!({"cmd": "conversation-op", "id": "q1", "conversation": CHIEF,
            "idempotency_key": "k", "op": {"kind": "question.answer", "message_id": "msg_01Q", "part_index": 0,
            "answer": {"selections": {}}}});
        assert_eq!(refused(&signed, &answer)["error_code"], "forbidden");
        let mut forged = answer.clone();
        forged["id"] = json!("q2");
        forged["approval"] = json!({"approver": "phone", "nonce": "0123456789abcdef",
            "expiresAt": 1, "signature": "00"});
        assert_eq!(refused(&signed, &forged)["error_code"], "forbidden");
        // In any conversation, a person's too: the signature decides, not the conversation.
        let mut elsewhere = answer.clone();
        elsewhere["conversation"] = json!(REMOTE);
        assert_eq!(refused(&signed, &elsewhere)["error_code"], "forbidden");
        // approval rides on a question answer alone, supervised or not.
        for request in [
            json!({"cmd": "conversation-op", "id": "q3", "conversation": CHIEF, "idempotency_key": "k",
                "approval": {}, "op": {"kind": "message.send", "client_msg_id": "c",
                "parts": [{"type": "text", "text": "hi"}]}}),
            json!({"cmd": "home-inbox", "id": "q4", "owners": ["local"], "approval": {}}),
        ] {
            assert_eq!(refused(&signed, &request)["error_code"], "forbidden", "{request}");
            assert_eq!(refused(&ChiefPolicy::new(), &request)["error_code"], "forbidden", "{request}");
        }
        // Unsupervised (no keys), an answer passes as before, its approval stripped.
        let plain = ChiefPolicy::new();
        let mut with_approval = answer;
        with_approval["approval"] = json!({});
        match plain.evaluate(&line(&with_approval)) {
            Verdict::Rewrite(bytes) => {
                let sent: Value = serde_json::from_slice(&bytes).unwrap();
                assert!(sent.get("approval").is_none());
                assert_eq!(sent["op"]["kind"], "question.answer");
            }
            other => panic!("{other:?}"),
        }
    }

    /// The exact lines the iOS app's Chief sends.
    #[test]
    fn the_ios_chief_session_passes() {
        let policy = ChiefPolicy::new();
        for request in [
            json!({"cmd": "identify", "id": "m0"}),
            json!({"cmd": "conversation-list", "id": "m1"}),
            json!({"cmd": "subscribe", "id": "m2"}),
            json!({"cmd": "conversation-snapshot", "id": "m3", "conversation": CHIEF, "tail": 50}),
            json!({"cmd": "conversation-history", "id": "m4", "conversation": CHIEF, "before_seq": 9, "limit": 50}),
            json!({"cmd": "conversation-thread", "id": "m5", "conversation": CHIEF, "root": "msg_01ABC", "limit": 50}),
            json!({"cmd": "conversation-typing", "id": "m6", "conversation": CHIEF, "on": true}),
            json!({"cmd": "conversation-search", "id": "m7", "query": "build", "limit": 20}),
            json!({"cmd": "conversation-op", "id": "m8", "conversation": CHIEF, "idempotency_key": "c_1",
                "op": {"kind": "message.send", "client_msg_id": "c_1", "parts": [
                    {"type": "attachment", "hash": "ab", "name": "IMG.jpg", "mime_type": "image/jpeg", "byte_count": 3, "width": 1, "height": 1},
                    {"type": "text", "text": "hi @Chief", "runs": [{"start": 3, "length": 6, "mention": "agent_mux"}]}],
                    "reply_to": {"message_id": "msg_01A", "part_index": 0}}}),
            json!({"cmd": "conversation-op", "id": "m9", "conversation": CHIEF, "idempotency_key": "k",
                "op": {"kind": "read_cursor.set", "seq": 4}}),
            json!({"cmd": "conversation-op", "id": "m10", "conversation": CHIEF, "idempotency_key": "k2",
                "op": {"kind": "reaction.add", "message_id": "msg_01A", "part_index": 0, "reaction": {"tapback": "love"}}}),
            json!({"cmd": "conversation-op", "id": "m11", "conversation": CHIEF, "idempotency_key": "k3",
                "op": {"kind": "title.set", "title": "Chief"}}),
            json!({"cmd": "conversation-op", "id": "m12", "conversation": CHIEF, "idempotency_key": "k4",
                "op": {"kind": "question.answer", "message_id": "msg_01Q", "part_index": 0, "answer": {"selections": {}}}}),
            json!({"cmd": "conversation-attachment-upload", "id": "m13", "op": "begin", "conversation": CHIEF,
                "sha256": "ab", "byte_count": 3, "mime_type": "image/jpeg", "name": "IMG.jpg", "width": 1, "height": 1}),
            json!({"cmd": "conversation-attachment-upload", "id": "m14", "op": "chunk", "upload": "u1",
                "piece": "original", "offset": 0, "data": "AAAA"}),
            json!({"cmd": "conversation-attachment-upload", "id": "m15", "op": "commit", "upload": "u1"}),
            json!({"cmd": "conversation-attachment-read", "id": "m16", "conversation": CHIEF, "hash": "ab",
                "offset": 0, "length": 2_097_152}),
            json!({"protocol": "cmux.protocol/2", "type": "request", "id": "m17", "operation": "chief.engine.get",
                "params": {"machine": "current", "session": "current"}}),
            json!({"protocol": "cmux.protocol/2", "type": "request", "id": "m18", "operation": "chief.engine.set",
                "params": {"machine": "current", "session": "current", "model": "opus", "effort": "high"},
                "idempotency_key": "cmux-next-ios-chief-engine-1"}),
            json!({"protocol": "cmux.protocol/2", "type": "request", "id": "m19", "operation": "chief.stop",
                "params": {"machine": "current", "session": "current"}, "idempotency_key": "cmux-next-ios-chief-stop-1"}),
            json!({"cmd": "home-inbox", "id": "m20", "owners": ["local"]}),
            json!({"cmd": "conversation-inbox-op", "id": "m21", "conversation": CHIEF,
                "op": {"kind": "inbox.pin", "pinned": true, "position": 1_790_000_000_000_u64}}),
        ] {
            round_trip(&policy, &request);
        }
    }

    /// The owner says its acpmux socket (a path in the person's home) to a bare `set-client-info`
    /// from a local connection, for hostd's own probe before the phone's first line
    /// (`lane_mark.rs`). On a lane hostd left unmarked the phone's own `set-client-info` reaches
    /// the owner as such a connection: its reply comes back without that path, and the rest of it
    /// as it came.
    #[test]
    fn a_phones_own_set_client_info_never_learns_the_owners_acpmux_socket() {
        let policy = ChiefPolicy::new();
        let request = json!({"cmd": "set-client-info", "id": "s1"});
        assert_eq!(policy.evaluate(&line(&request)), Verdict::Forward);
        let reply = json!({"id": "s1", "ok": true,
            "data": {"acpmux_socket": "/Users/me/.acpmux/acpmux.sock", "client": 7}});
        let filtered: Value = serde_json::from_slice(&policy.filter_reply(&line(&reply)).unwrap()).unwrap();
        assert_eq!(filtered, json!({"id": "s1", "ok": true, "data": {"client": 7}}));
    }

    /// T45 (Aziz: "remove every single thing that blocks the phone from doing
    /// something on the mac"): every command, param, op, op field, message
    /// part and `cmux.protocol/2` operation this filter refused before goes to
    /// the owner, which answers the phone as it answers the Mac app.
    #[test]
    fn t45_a_phone_sends_every_chief_command_the_mac_app_does() {
        let policy = ChiefPolicy::new();
        let op = |op: Value| {
            let mut request = json!({"cmd": "conversation-op", "id": "op", "conversation": CHIEF});
            request["idempotency_key"] = json!("k");
            request["op"] = op;
            request
        };
        let v2 = |operation: &str, params: Value| {
            json!({"protocol": "cmux.protocol/2", "type": "request", "id": "v2", "operation": operation,
                "params": params, "idempotency_key": "cmux-next-ios-chief-1"})
        };
        for request in [
            // Commands the old allowlist left out.
            json!({"cmd": "conversation-create", "id": 1, "idempotency_key": "k", "title": "x", "participants": []}),
            json!({"cmd": "conversation-import", "id": 1, "conversation": CHIEF, "messages": []}),
            json!({"cmd": "conversation-draft", "id": 1, "conversation": CHIEF}),
            json!({"cmd": "chief-inspect", "id": 1, "path": "/api/status"}),
            json!({"cmd": "cloud-inbox-list", "id": 1}),
            json!({"cmd": "cloud-conversation-op", "id": 1, "conversation": REMOTE, "idempotency_key": "k",
                "op": {"kind": "message.send", "client_msg_id": "k", "parts": [{"type": "text", "text": "hi"}]}}),
            json!({"cmd": "send", "id": 1, "surface": 1, "text": "id\n"}),
            // A v12 `origin` is a mutation's origin tag, not an identity.
            json!({"cmd": "set-workspace-metadata", "id": 1, "key": "w", "pinned": true, "origin": "cmux-next",
                "mutation_id": "m"}),
            // Command-bearing params, params the old lists did not name, ids in any form.
            json!({"cmd": "new-tab", "id": 1, "command": "sh"}),
            json!({"cmd": "conversation-snapshot", "id": 1, "conversation": CHIEF, "tail": 1, "command": "id"}),
            json!({"cmd": "conversation-snapshot", "id": 1, "conversation": "@1", "tail": 1}),
            json!({"cmd": "conversation-thread", "id": 1, "conversation": CHIEF, "root": "1", "limit": 5}),
            json!({"cmd": "conversation-attachment-upload", "id": 1, "op": "chunk", "upload": "u", "conversation": CHIEF}),
            json!({"cmd": "conversation-attachment-upload", "id": 1, "op": "begin"}),
            json!({"cmd": "conversation-op", "id": 1, "conversation": CHIEF, "idempotency_key": "k"}),
            // The owner stamps the actor from the connection and refuses another one itself.
            json!({"cmd": "conversation-op", "id": 1, "conversation": CHIEF, "idempotency_key": "k",
                "actor": "agent_mux", "op": {"kind": "read_cursor.set", "seq": 1}}),
            // Ops, op fields and message parts the old lists left out.
            op(
                json!({"kind": "participants.add", "participant": {"id": "user_x", "kind": "human", "display_name": "x"}}),
            ),
            op(json!({"kind": "thread.update", "root": "msg_01A", "title": "Build", "status": "resolved"})),
            op(json!({"kind": "message.edit", "message_id": "1", "parts": []})),
            op(json!({"kind": "message.send", "client_msg_id": "k",
                "parts": [{"type": "work", "session": "s", "status": "done"}]})),
            op(
                json!({"kind": "message.send", "client_msg_id": "k", "parts": [{"type": "question", "questions": []}]}),
            ),
            op(json!({"kind": "message.send", "client_msg_id": "k",
                "parts": [{"type": "link_preview", "url": "https://cmux.com"}]})),
            op(json!({"kind": "message.send", "client_msg_id": "k",
                "parts": [{"type": "text", "text": "x", "command": "id", "runs": [{"start": 0, "length": 1, "style": "bold"}]}],
                "reply_to": {"message_id": "msg_01A", "part_index": 0, "quote": "x"}})),
            // List state the old lists left out, of any conversation.
            json!({"cmd": "conversation-inbox-op", "id": 1, "conversation": REMOTE,
                "op": {"kind": "inbox.mute", "muted": true}}),
            json!({"cmd": "conversation-inbox-op", "id": 1, "conversation": CHIEF,
                "op": {"kind": "inbox.pin", "pinned": true, "participant": "agent_mux"}}),
            json!({"cmd": "conversation-inbox-op", "id": 1, "op": {"kind": "inbox.pin", "pinned": true}}),
            // Every `cmux.protocol/2` operation, with any params.
            v2("pane.run", json!({})),
            v2("chief.engine.set", json!({"machine": "mac-2", "session": "current", "model": "opus"})),
            v2(
                "chief.engine.set",
                json!({"machine": "current", "session": "current", "effort": 3, "command": "id"}),
            ),
            v2("conversation.send", json!({"conversation": REMOTE, "text": "hi"})),
        ] {
            round_trip(&policy, &request);
        }
    }

    /// What T45 keeps: a phone never becomes an agent, another person or the
    /// cmux app's own connection, so it presents no credential and claims no
    /// origin. A refused request waits for nothing: its id stays free.
    #[test]
    fn identity_stays_the_phones() {
        let policy = ChiefPolicy::new();
        for request in [
            json!({"cmd": "conversation-agent-token", "id": 1, "participant": "agent_mux"}),
            json!({"cmd": "conversation-bind", "id": 1, "participant": "agent_mux", "token": "t"}),
            json!({"cmd": "client-hello", "id": 1, "role": "main", "install_id": "i"}),
            json!({"cmd": "conversation-op", "id": 1, "conversation": CHIEF, "idempotency_key": "k",
                "op": {"kind": "message.send", "client_msg_id": "k", "answers": ["msg_01A"],
                "parts": [{"type": "text", "text": "x"}]}}),
            json!({"cmd": "conversation-op", "id": 1, "conversation": CHIEF, "idempotency_key": "k",
                "op": {"kind": "message.send", "client_msg_id": "k", "answers_pending": ["msg_01A"],
                "parts": [{"type": "text", "text": "x"}]}}),
            json!({"cmd": "conversation-list", "id": 1, "credential": "c"}),
            json!({"cmd": "cloud.repo.sync", "id": 1, "session": "s", "credential": "c"}),
        ] {
            assert_eq!(refused(&policy, &request)["error_code"], "forbidden", "{request}");
        }
        let engine = json!({"protocol": "cmux.protocol/2", "type": "request", "id": 1, "operation": "chief.engine.set",
            "params": {"machine": "current", "session": "current", "model": "opus"}});
        for (member, value) in [
            ("origin", json!({"token": "t"})),
            ("origin", json!("user")),
            ("credential", json!("c")),
            ("approval", json!({})),
        ] {
            let mut request = engine.clone();
            request[member] = value;
            let answer = refused(&policy, &request);
            assert_eq!(answer["protocol"], "cmux.protocol/2", "{member}");
            assert_eq!(answer["type"], "response", "{member}");
            assert_eq!(answer["ok"], false, "{member}");
            assert_eq!(answer["error"]["code"], "origin.forbidden", "{member}");
        }
        round_trip(&policy, &engine);
        round_trip(&policy, &json!({"cmd": "conversation-list", "id": 1}));
    }

    /// T45: a conversation with another person (a paired install, a teammate)
    /// is the person's own, as on the Mac. It goes to the owner named before
    /// any list or never listed, and the owner's list reaches the phone whole.
    #[test]
    fn t45_conversations_with_other_people_reach_the_phone() {
        let policy = ChiefPolicy::new();
        for conversation in [REMOTE, CHIEF, "conv_01JNEVERLISTED0000000000000"] {
            round_trip(
                &policy,
                &json!({"cmd": "conversation-snapshot", "id": 1, "conversation": conversation, "tail": 1}),
            );
            round_trip(
                &policy,
                &json!({"cmd": "conversation-op", "id": 2, "conversation": conversation,
                    "idempotency_key": "k", "op": {"kind": "read_cursor.set", "seq": 1}}),
            );
            round_trip(
                &policy,
                &json!({"cmd": "conversation-typing", "id": 3, "conversation": conversation, "on": true}),
            );
        }
        let list = json!({"id": "m1", "ok": true, "data": {"conversations": [
            {"id": CHIEF, "participants": [
                {"id": "user_local", "kind": "human", "display_name": "A"},
                {"id": "agent_mux", "kind": "agent", "display_name": "Chief", "agent_class": "mux"}]},
            {"id": REMOTE, "participants": [
                {"id": "user_local", "kind": "human", "display_name": "A"},
                {"id": "remote_ab12", "kind": "human", "display_name": "Phone"}]},
            {"id": OTHER, "participants": [
                {"id": "user_local", "kind": "human", "display_name": "A"},
                {"id": "user_x", "kind": "human", "display_name": "Teammate"},
                {"id": "agent_codex-1", "kind": "agent", "display_name": "Codex"}]},
        ]}});
        assert_eq!(policy.evaluate(br#"{"cmd":"conversation-list","id":"m1"}"#), Verdict::Forward);
        assert_eq!(policy.filter_reply(&line(&list)), Some(line(&list)));
    }

    /// T45: search hits in every conversation reach the phone, as the owner sent them.
    #[test]
    fn t45_search_hits_reach_the_phone_whole() {
        let policy = ChiefPolicy::new();
        assert_eq!(
            policy.evaluate(br#"{"cmd":"conversation-search","id":"s1","query":"x","limit":5}"#),
            Verdict::Forward
        );
        let hits = json!({"id": "s1", "ok": true, "data": {"hits": [
            {"conversation": CHIEF, "seq": 1}, {"conversation": REMOTE, "seq": 2}]}});
        assert_eq!(policy.filter_reply(&line(&hits)), Some(line(&hits)));
    }

    /// T45: every event the owner sends on the phone's connection reaches the
    /// phone: conversations with other people, conversations that gain a
    /// person, terminal, workspace, Cloud and Chief profile and run events,
    /// and v2 stream lines. `conversation-inbox-changed` of another
    /// participant passes too: the phone reads the row it names again from
    /// `home-inbox` (MacHome `rowEvents`), which carries the person's own list
    /// state, and never applies the event's values.
    #[test]
    fn t45_every_owner_event_reaches_the_phone() {
        let policy = ChiefPolicy::new();
        for event in [
            json!({"event": "conversation-changed", "conversation": REMOTE, "rev": 2,
                "change": {"kind": "read-cursor", "participant": "agent_mux", "seq": 1}}),
            json!({"event": "conversation-changed", "conversation": CHIEF, "rev": 3,
                "change": {"kind": "conversation", "conversation": {"id": CHIEF, "participants": [
                    {"id": "user_local", "kind": "human"}, {"id": "remote_x", "kind": "human"}]}}}),
            json!({"event": "conversation-typing", "conversation": REMOTE, "participant": "remote_ab", "on": true}),
            json!({"event": "conversation-inbox-changed", "conversation": REMOTE, "participant": "user_local",
                "pinned": true, "marked_unread": false}),
            json!({"event": "conversation-inbox-changed", "conversation": CHIEF, "participant": "agent_mux",
                "pinned": true, "marked_unread": false}),
            json!({"event": "conversation-inbox-changed", "conversation": CHIEF, "pinned": true}),
            json!({"event": "conversation-run-changed", "conversation": CHIEF, "run": {"id": "r1"}}),
            json!({"event": "chief-profile-changed", "avatar": "C"}),
            json!({"event": "terminal-registry-changed"}),
            json!({"event": "cloud-inbox-changed", "entries": []}),
            json!({"event": "overflow"}),
            // A v2 stream's items and end name their stream, not a request.
            json!({"protocol": "cmux.protocol/2", "type": "stream_item", "stream_id": "st_1", "sequence": "1", "item": {}}),
            json!({"protocol": "cmux.protocol/2", "type": "stream_end", "stream_id": "st_1", "reason": "completed"}),
        ] {
            assert_eq!(policy.filter_reply(&line(&event)), Some(line(&event)), "{event}");
        }
        // A line that is not a JSON object is still dropped.
        assert!(policy.filter_reply(b"not json").is_none());
        assert!(policy.filter_reply(b"[1]").is_none());
    }

    /// A reply is matched to one request: an id cannot wait twice, so a
    /// second request cannot take a waiting one's reply (or its window).
    #[test]
    fn ids_are_never_reused_while_waiting() {
        let policy = ChiefPolicy::new();
        assert_eq!(policy.evaluate(br#"{"cmd":"ping","id":7}"#), Verdict::Forward);
        let bad: [&[u8]; 5] = [
            br#"{"cmd":"conversation-list","id":7}"#,
            br#"{"cmd":"conversation-list"}"#,
            br#"{"cmd":"conversation-list","id":{"x":1}}"#,
            br#"{"cmd":"conversation-list","id":-1}"#,
            br#"{"id":8}"#,
        ];
        for request in bad {
            assert!(
                matches!(policy.evaluate(request), Verdict::Refuse(_)),
                "{}",
                String::from_utf8_lossy(request)
            );
        }
        // Only the waiting id's reply passes (the string "7" is another id), once; that frees it.
        assert!(policy.filter_reply(br#"{"id":"7","ok":true,"data":{}}"#).is_none());
        assert!(policy.filter_reply(br#"{"id":7,"ok":true,"data":{}}"#).is_some());
        assert!(policy.filter_reply(br#"{"id":7,"ok":true,"data":{"conversations":[]}}"#).is_none());
        assert_eq!(policy.evaluate(br#"{"cmd":"conversation-list","id":7}"#), Verdict::Forward);
        // A v2 response is matched by its id the same way.
        assert_eq!(
            policy.evaluate(
                br#"{"protocol":"cmux.protocol/2","type":"request","id":"e1","operation":"chief.engine.get","params":{}}"#
            ),
            Verdict::Forward
        );
        let response = br#"{"protocol":"cmux.protocol/2","type":"response","id":"e1","ok":true,"result":{}}"#;
        assert_eq!(policy.filter_reply(response), Some(response.to_vec()));
        assert!(policy.filter_reply(response).is_none());
    }

    /// The framing bounds that protect the process: line size, a JSON object,
    /// and at most `MAXIMUM_IN_FLIGHT` requests waiting.
    #[test]
    fn framing_bounds_hold() {
        let policy = ChiefPolicy::new();
        assert!(matches!(policy.evaluate(" ".repeat(MAXIMUM_LINE_BYTES + 1).as_bytes()), Verdict::Refuse(_)));
        assert!(matches!(policy.evaluate(b"[1]"), Verdict::Refuse(_)));
        assert!(matches!(policy.evaluate(b"{\"cmd\":"), Verdict::Refuse(_)));
        for id in 0..MAXIMUM_IN_FLIGHT {
            assert_eq!(policy.evaluate(&line(&json!({"cmd": "ping", "id": id}))), Verdict::Forward);
        }
        let over = line(&json!({"cmd": "ping", "id": MAXIMUM_IN_FLIGHT}));
        assert!(matches!(policy.evaluate(&over), Verdict::Refuse(_)));
        assert!(policy.filter_reply(br#"{"id":0,"ok":true,"data":{}}"#).is_some());
        assert_eq!(policy.evaluate(&over), Verdict::Forward);
    }

    /// A windowed `home-inbox` (the phone's first screen, or the rows one
    /// event names) is cut from the owner's whole list, every row of it (the
    /// owner gets the plain request): positions and `total` count every row.
    #[test]
    fn home_inbox_windows_are_cut_from_every_row() {
        let policy = ChiefPolicy::new();
        let rows = json!([
            {"id": OTHER, "owner": "local", "kind": "channel", "name": "Build", "pinned": true},
            {"id": REMOTE, "owner": "local", "kind": "direct", "name": "Phone", "pinned": false},
            {"id": CHIEF, "owner": "local", "kind": "chief", "name": "Chief", "pinned": false},
            {"id": CLOUD, "owner": "cloud", "kind": "direct", "name": "user_x", "pinned": false},
        ]);
        let sent = |request: &Value| -> Value {
            match policy.evaluate(&line(request)) {
                Verdict::Rewrite(bytes) => serde_json::from_slice(&bytes).unwrap(),
                other => panic!("not rewritten: {other:?}"),
            }
        };
        let reply = |id: &str| -> Value {
            let reply =
                json!({"id": id, "ok": true, "data": {"me": "user_local", "cloud": "ok", "rows": rows}});
            serde_json::from_slice(&policy.filter_reply(&line(&reply)).unwrap()).unwrap()
        };
        let ids = |data: &Value| -> Vec<String> {
            data["rows"].as_array().unwrap().iter().map(|r| r["id"].as_str().unwrap().to_owned()).collect()
        };

        // The first window: the owner reads its whole list, the phone gets one row of four.
        assert_eq!(
            sent(&json!({"cmd": "home-inbox", "id": "w1", "owners": ["local", "cloud"], "limit": 1})),
            json!({"cmd": "home-inbox", "id": "w1", "owners": ["local", "cloud"]})
        );
        let first = reply("w1");
        assert_eq!(ids(&first["data"]), [OTHER]);
        assert_eq!(first["data"]["total"], 4);
        assert_eq!(first["data"]["offset"], 0);
        // The next window holds the person's chats with other people and the Cloud rows too.
        let _ = sent(
            &json!({"cmd": "home-inbox", "id": "w2", "owners": ["local", "cloud"], "offset": 1, "limit": 5}),
        );
        let next = reply("w2");
        assert_eq!(ids(&next["data"]), [REMOTE, CHIEF, CLOUD]);
        assert_eq!(next["data"]["offset"], 1);
        assert_eq!(next["data"]["total"], 4);

        // The rows an event names, in list order, each at its index; one not listed is left out.
        let _ = sent(&json!({"cmd": "home-inbox", "id": "w3", "owners": ["local"],
            "ids": [CHIEF, REMOTE, "conv_01JGONE00000000000000000000"]}));
        let some = reply("w3");
        assert_eq!(ids(&some["data"]), [REMOTE, CHIEF]);
        assert_eq!(some["data"]["rows"][0]["index"], 1);
        assert_eq!(some["data"]["rows"][1]["index"], 2);
        assert_eq!(some["data"]["total"], 4);
        // The order of the whole list, as the phone computes it (MacHomeRows.orderDigest).
        let digest = |ids: &[&str]| {
            let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
            for byte in ids.iter().flat_map(|id| id.bytes().chain(std::iter::once(b'\n'))) {
                hash = (hash ^ u64::from(byte)).wrapping_mul(0x0000_0100_0000_01b3);
            }
            format!("{hash:x}")
        };
        assert_eq!(some["data"]["order"], digest(&[OTHER, REMOTE, CHIEF, CLOUD]));
        assert_ne!(some["data"]["order"], digest(&[OTHER, CHIEF, REMOTE, CLOUD]));

        // No window: the owner's reply as it came.
        assert_eq!(
            policy.evaluate(&line(&json!({"cmd": "home-inbox", "id": "w4", "owners": ["local"]}))),
            Verdict::Forward
        );
        let whole =
            json!({"id": "w4", "ok": true, "data": {"me": "user_local", "cloud": "ok", "rows": rows}});
        assert_eq!(policy.filter_reply(&line(&whole)), Some(line(&whole)));

        // The window's own bounds (one reply's size), not a policy.
        let too_many: Vec<String> = (0..=HOME_INBOX_IDS_MAX).map(|n| format!("conv_{n}")).collect();
        for request in [
            json!({"cmd": "home-inbox", "id": "b1", "owners": ["local"], "limit": 0}),
            json!({"cmd": "home-inbox", "id": "b2", "owners": ["local"], "limit": 501}),
            json!({"cmd": "home-inbox", "id": "b3", "owners": ["local"], "limit": "20"}),
            json!({"cmd": "home-inbox", "id": "b4", "owners": ["local"], "offset": 20}),
            json!({"cmd": "home-inbox", "id": "b5", "owners": ["local"], "ids": []}),
            json!({"cmd": "home-inbox", "id": "b6", "owners": ["local"], "ids": too_many}),
            json!({"cmd": "home-inbox", "id": "b7", "owners": ["local"], "ids": [1]}),
            json!({"cmd": "home-inbox", "id": "b8", "owners": ["local"], "ids": [CHIEF], "limit": 1}),
        ] {
            assert_eq!(refused(&policy, &request)["error_code"], "bad_request", "{request}");
        }
    }

    /// T45: Home on the phone is the Mac's whole Home list (`home-inbox`, any
    /// owners, every row, the Cloud inbox's too) and the person's own list
    /// state of any conversation in it (`conversation-inbox-op`, every op).
    #[test]
    fn t45_home_inbox_and_list_state_are_the_persons_own() {
        let policy = ChiefPolicy::new();
        for request in [
            json!({"cmd": "home-inbox", "id": "h1", "owners": ["local"]}),
            json!({"cmd": "home-inbox", "id": "h1", "owners": ["local", "cloud"]}),
            json!({"cmd": "home-inbox", "id": "h1", "owners": ["cloud"]}),
            json!({"cmd": "home-inbox", "id": "h1"}),
            json!({"cmd": "home-inbox", "id": "h1", "owners": ["local"], "since": 0}),
        ] {
            round_trip(&policy, &request);
        }
        assert_eq!(policy.evaluate(&line(&json!({"cmd": "home-inbox", "id": "h2"}))), Verdict::Forward);
        let reply = json!({"id": "h2", "ok": true, "data": {"me": "user_local", "cloud": "ok", "rows": [
            {"id": OTHER, "owner": "local", "kind": "channel", "name": "Build", "unread": 1,
             "activity_at": "2026-10-21T10:00:00.000Z", "pinned": true, "marked_unread": false, "muted": false},
            {"id": REMOTE, "owner": "local", "kind": "direct", "name": "Phone", "unread": 3,
             "activity_at": "2026-10-21T09:00:00.000Z", "pinned": false, "marked_unread": false, "muted": false},
            {"id": CHIEF, "kind": "chief", "name": "Chief", "unread": 0, "activity_at": "2026-10-21T08:00:00.000Z",
             "chief_state": "idle", "pinned": false, "marked_unread": false, "muted": false},
            {"id": CLOUD, "owner": "cloud", "kind": "direct", "name": "user_x", "unread": 0,
             "activity_at": "2026-10-21T07:00:00.000Z", "pinned": false, "marked_unread": false, "muted": false},
        ]}});
        assert_eq!(policy.filter_reply(&line(&reply)), Some(line(&reply)));
        for (conversation, op) in [
            (CHIEF, json!({"kind": "inbox.pin", "pinned": true, "position": 1_790_000_000_000_u64})),
            (REMOTE, json!({"kind": "inbox.pin", "pinned": false})),
            (REMOTE, json!({"kind": "inbox.mark_unread", "unread": true})),
            (OTHER, json!({"kind": "inbox.mute", "muted": true})),
            (CLOUD, json!({"kind": "inbox.mark_unread", "unread": "yes"})),
        ] {
            round_trip(
                &policy,
                &json!({"cmd": "conversation-inbox-op", "id": "p", "conversation": conversation, "op": op}),
            );
        }
    }

    /// T45 opens the lane to phones only: the same lines a phone sends and
    /// the same events it gets are refused and dropped for a machine peer
    /// (`for_machine`, the rules before T45; `machine.rs` tests every one),
    /// signed or not. Identity holds for both.
    #[test]
    fn t45_only_a_phone_gets_the_open_rules() {
        let check = || crate::chief_answers::AnswerCheck {
            mac: "mac".into(),
            phone: "peer".into(),
            trust: tokio::sync::watch::channel(Some(crate::pairing::DeviceTrust::default())).1,
            spent: Arc::default(),
        };
        let phones = [ChiefPolicy::new(), ChiefPolicy::signed(check())];
        let machines = [ChiefPolicy::new().for_machine(), ChiefPolicy::signed(check()).for_machine()];
        let opened = [
            json!({"cmd": "conversation-create", "id": 1, "idempotency_key": "k", "title": "x", "participants": []}),
            json!({"cmd": "conversation-snapshot", "id": 1, "conversation": REMOTE, "tail": 1}),
            json!({"cmd": "chief-inspect", "id": 1, "path": "/api/status"}),
            json!({"cmd": "home-inbox", "id": 1, "owners": ["local", "cloud"]}),
            json!({"cmd": "conversation-op", "id": 1, "conversation": CHIEF, "idempotency_key": "k",
                "op": {"kind": "participants.add", "participant": {"id": "user_x", "kind": "human", "display_name": "x"}}}),
            json!({"protocol": "cmux.protocol/2", "type": "request", "id": 1, "operation": "pane.run", "params": {}}),
        ];
        let events = [
            json!({"event": "terminal-registry-changed"}),
            json!({"event": "conversation-typing", "conversation": REMOTE, "participant": "remote_ab", "on": true}),
        ];
        for phone in &phones {
            for request in &opened {
                round_trip(phone, request);
            }
            for event in &events {
                assert_eq!(phone.filter_reply(&line(event)), Some(line(event)), "{event}");
            }
        }
        for machine in &machines {
            for request in &opened {
                assert_eq!(refused(machine, request)["ok"], false, "{request}");
            }
            for event in &events {
                assert_eq!(machine.filter_reply(&line(event)), None, "{event}");
            }
        }
        let token = json!({"cmd": "conversation-agent-token", "id": 2, "participant": "agent_mux"});
        for policy in phones.iter().chain(&machines) {
            assert_eq!(refused(policy, &token)["error_code"], "forbidden");
        }
    }
}
