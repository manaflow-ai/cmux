//! A machine peer's `chief` rules (a Mac or Linux computer the person paired
//! with a Control grant): the filter as it was before T45, unchanged. T45
//! opened the lane to the Mac's own paired phones only (`super`); a machine
//! keeps these rules.
//!
//! They follow the rules of the daemon's own remote relay gate
//! (`cmux-tui-core/src/server/remote_relay/gate.rs`): default deny, a command
//! passes only by its exact name with exactly the params listed,
//! command-bearing params are refused everywhere, ids must be plain owner-made
//! ids, and op kinds and message parts are allowlisted. Beyond the relay they
//! allow what Chief on the Mac does for its owner (attachments, threads,
//! search, rename, question answers and the brain's engine controls), and they
//! scope every object: a machine sees and writes only conversations between
//! the owner (`user_local`) and agents (`agent_*`). Events and list replies for
//! any other conversation never reach it. See cmux-next-ios/SECURITY.md, "Chief".

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, PoisonError};

use serde_json::{Map, Value};

use super::{InboxWindow, MAXIMUM_IN_FLIGHT, cut_window, inbox_window, resource_refusal};
use crate::policy::{MAXIMUM_LINE_BYTES, Verdict, error_line};

/// Params that carry a command to run. Refused on every command and op
/// (the relay gate's list).
const COMMAND_PARAMS: &[&str] = &["initial_command", "command", "tmux_start_command", "pane_start_command"];

/// The owner, as the daemon names the human on a trusted local connection.
const OWNER: &str = "user_local";

/// v12 commands a machine may send, with exactly the params each accepts.
/// Not listed (refused): `conversation-create` (the Mac creates Chief),
/// `conversation-import`, `conversation-bind`, `conversation-agent-token`
/// (would let the machine speak as Chief), `conversation-draft` (agents only),
/// `chief-inspect` (the memory inspector stays on the Mac), every `cloud-*`
/// and every non-conversation command.
const ALLOWED_COMMANDS: &[(&str, &[&str])] = &[
    ("identify", &[]),
    ("ping", &[]),
    ("subscribe", &[]),
    ("conversation-list", &[]),
    ("conversation-snapshot", &["conversation", "tail"]),
    ("conversation-history", &["conversation", "before_seq", "limit"]),
    ("conversation-thread", &["conversation", "root", "after_seq", "limit"]),
    ("conversation-search", &["query", "limit"]),
    ("conversation-op", &["conversation", "idempotency_key", "transaction", "op", "approval"]),
    ("conversation-typing", &["conversation", "on"]),
    (
        "conversation-attachment-upload",
        &[
            "op",
            "conversation",
            "sha256",
            "byte_count",
            "mime_type",
            "name",
            "width",
            "height",
            "duration_ms",
            "poster",
            "preview",
            "upload",
            "piece",
            "offset",
            "data",
        ],
    ),
    ("conversation-attachment-read", &["conversation", "hash", "variant", "offset", "length"]),
    // Home: the Mac's Home list (the local owner's rows only, narrowed to the
    // scope) and the person's own pin and unread mark of a conversation in it.
    // `offset`/`limit` and `ids` window it here, after the narrowing
    // (``InboxWindow``); the owner never sees them.
    ("home-inbox", &["owners", "offset", "limit", "ids"]),
    ("conversation-inbox-op", &["conversation", "op"]),
];

/// `conversation-inbox-op` kinds a machine may send, with their exact fields
/// (`inbox.mute` is the Cloud owner's and is not here).
const ALLOWED_INBOX_OPS: &[(&str, &[&str])] =
    &[("inbox.pin", &["pinned", "position"]), ("inbox.mark_unread", &["unread"])];

/// Op kinds a machine may send, with their exact fields. Refused by omission:
/// `participants.add` (it would widen the conversation, and the scope), and
/// agent-only fields (`answers`, `answers_pending`).
const ALLOWED_OPS: &[(&str, &[&str])] = &[
    ("message.send", &["client_msg_id", "parts", "reply_to", "thread_root"]),
    ("message.edit", &["message_id", "parts"]),
    ("message.retract", &["message_id"]),
    ("reaction.add", &["message_id", "part_index", "reaction"]),
    ("reaction.remove", &["message_id", "part_index", "reaction"]),
    ("read_cursor.set", &["seq"]),
    ("title.set", &["title"]),
    ("question.answer", &["message_id", "part_index", "answer"]),
];

const TEXT_PART_FIELDS: &[&str] = &["type", "text", "runs"];
const TEXT_RUN_FIELDS: &[&str] = &["start", "length", "mention", "link"];
const ATTACHMENT_PART_FIELDS: &[&str] = &[
    "type",
    "hash",
    "name",
    "mime_type",
    "byte_count",
    "width",
    "height",
    "duration_ms",
    "poster",
    "preview",
];
const REPLY_TO_FIELDS: &[&str] = &["message_id", "part_index"];

/// `cmux.protocol/2` operations a machine may send: the brain's engine
/// controls the Mac's Chief settings use (ChiefControlClient). The daemon
/// answers them only on the owner's trusted connection, which this is.
const ALLOWED_RESOURCE_OPERATIONS: &[(&str, &[&str])] = &[
    ("chief.engine.get", &["machine", "session"]),
    ("chief.engine.set", &["machine", "session", "harness", "model", "effort", "speed", "compactor_speed"]),
    ("chief.stop", &["machine", "session", "name"]),
];
const RESOURCE_FIELDS: &[&str] = &["protocol", "type", "id", "operation", "params", "idempotency_key"];

/// Events a machine receives, for conversations in scope only.
const FORWARDED_EVENTS: &[&str] =
    &["conversation-changed", "conversation-typing", "conversation-inbox-changed"];

/// What a forwarded request's reply needs.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Pending {
    /// `conversation-list`: keep only conversations in scope, and learn them.
    List,
    /// `conversation-search`: keep only hits in scope.
    Search,
    /// `home-inbox`: keep only the local owner's rows in scope, then the
    /// window asked for, if any (cut after the scope narrowed the rows, so
    /// its positions and `total` count only the conversations in scope).
    Inbox(Option<InboxWindow>),
}

#[derive(Debug, Default)]
struct Scope {
    /// Conversations the machine may name: listed (or announced) by the owner
    /// and between the owner and agents only.
    allowed: HashSet<String>,
    /// Every forwarded request waiting for its reply, by `id` (as JSON
    /// text), with what its reply needs. An id is never reused while it
    /// waits, so a reply cannot be taken for another request's.
    in_flight: HashMap<String, Option<Pending>>,
}

/// One machine channel's rules; clones share one scope (one per direction).
#[derive(Debug, Clone)]
pub(super) struct MachineChief {
    scope: Arc<Mutex<Scope>>,
    /// Supervised: a `question.answer` counts only with the peer's signed
    /// approval (`chief_answers.rs`). None (unsupervised): no keys to check.
    answers: Option<crate::chief_answers::AnswerCheck>,
}

/// True for a conversation between the owner and agents only.
fn in_scope(summary: &Value) -> bool {
    let Some(participants) = summary.get("participants").and_then(Value::as_array) else { return false };
    let mut has_owner = false;
    for participant in participants {
        let id = participant.get("id").and_then(Value::as_str).unwrap_or_default();
        let kind = participant.get("kind").and_then(Value::as_str).unwrap_or_default();
        if id == OWNER && kind == "human" {
            has_owner = true;
        } else if !(kind == "agent" && plain_id(id, "agent_")) {
            return false;
        }
    }
    has_owner
}

impl MachineChief {
    pub(super) fn new(answers: Option<crate::chief_answers::AnswerCheck>) -> Self {
        Self { scope: Arc::default(), answers }
    }

    fn with_scope<T>(&self, f: impl FnOnce(&mut Scope) -> T) -> T {
        f(&mut self.scope.lock().unwrap_or_else(PoisonError::into_inner))
    }

    /// Judge one newline-stripped machine request line.
    pub(super) fn evaluate(&self, line: &[u8]) -> Verdict {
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
        let busy = self.with_scope(|scope| {
            if scope.in_flight.contains_key(&key) {
                Some("this id is still waiting for its reply")
            } else if scope.in_flight.len() >= MAXIMUM_IN_FLIGHT {
                Some("too many requests waiting")
            } else {
                None
            }
        });
        if let Some(why) = busy {
            return Verdict::Refuse(error_line(id, "bad_request", why));
        }
        if object.contains_key("protocol") {
            return match check_resource(&object) {
                Ok(()) => {
                    self.with_scope(|scope| scope.in_flight.insert(key, None));
                    Verdict::Forward
                }
                Err(why) => Verdict::Refuse(resource_refusal(id, &why)),
            };
        }
        let refuse = |why: String| Verdict::Refuse(error_line(id, "forbidden", &why));
        let Some(command) = object.get("cmd").and_then(Value::as_str) else {
            return Verdict::Refuse(error_line(id, "bad_request", "missing cmd"));
        };
        let Some((_, params)) = ALLOWED_COMMANDS.iter().find(|(name, _)| *name == command) else {
            return refuse(format!("{command} is not available to a machine"));
        };
        if let Err(why) = check_fields(&object, params, &["id", "cmd"]) {
            return refuse(format!("{command}: {why}"));
        }
        if let Some(conversation) = object.get("conversation") {
            let Some(conversation) = conversation.as_str().filter(|c| plain_id(c, "conv_")) else {
                return refuse(format!("{command}: conversation is not a plain id"));
            };
            if !self.with_scope(|scope| scope.allowed.contains(conversation)) {
                return refuse(format!(
                    "{command}: {conversation} is not a Chief conversation of this machine"
                ));
            }
        }
        if let Some(root) = object.get("root")
            && !root.as_str().is_some_and(|r| plain_id(r, "msg_"))
        {
            return refuse(format!("{command}: root is not a plain id"));
        }
        let mut rewrite = None;
        match object.get("op").filter(|_| command == "conversation-op") {
            Some(op) => {
                if let Err(why) = check_op(op) {
                    return refuse(format!("{command}: {why}"));
                }
                let answers = op.get("kind").and_then(Value::as_str) == Some("question.answer");
                if !answers && object.contains_key("approval") {
                    return refuse(format!("{command}: approval is only for question.answer"));
                }
                if answers {
                    // A question's answer may grant something: it counts with the
                    // peer's signature only (chief_answers.rs).
                    if let Some(check) = &self.answers {
                        let conversation =
                            object.get("conversation").and_then(Value::as_str).unwrap_or_default();
                        if let Err(why) = check.verify(conversation, op, object.get("approval")) {
                            return refuse(format!("{command}: {why}"));
                        }
                    }
                    if object.contains_key("approval") {
                        let mut stripped = object.clone();
                        stripped.remove("approval");
                        rewrite = serde_json::to_vec(&Value::Object(stripped)).ok();
                    }
                }
            }
            None if command == "conversation-op" => return refuse("conversation-op: missing op".into()),
            None => {}
        }
        if command == "conversation-attachment-upload"
            && let Err(why) = check_upload(&object)
        {
            return refuse(format!("{command}: {why}"));
        }
        let mut window = None;
        if command == "home-inbox" {
            match check_home_inbox(&object) {
                Ok(asked) => window = asked,
                Err(why) => return refuse(format!("{command}: {why}")),
            }
            if window.is_some() {
                // The owner reads its whole list; the window is cut from the narrowed reply.
                let mut stripped = object.clone();
                for key in ["offset", "limit", "ids"] {
                    stripped.remove(key);
                }
                rewrite = serde_json::to_vec(&Value::Object(stripped)).ok();
            }
        }
        if command == "conversation-inbox-op" {
            if !object.contains_key("conversation") {
                return refuse(format!("{command}: missing conversation"));
            }
            if let Err(why) = check_inbox_op(object.get("op")) {
                return refuse(format!("{command}: {why}"));
            }
        }
        let pending = match command {
            "conversation-list" => Some(Pending::List),
            "conversation-search" => Some(Pending::Search),
            "home-inbox" => Some(Pending::Inbox(window)),
            _ => None,
        };
        self.with_scope(|scope| scope.in_flight.insert(key, pending));
        match rewrite {
            Some(line) => Verdict::Rewrite(line),
            None => Verdict::Forward,
        }
    }

    /// Filter one newline-stripped line from the owner: `None` drops it,
    /// `Some` is what the machine gets (the line itself, or a narrowed copy).
    pub(super) fn filter_reply(&self, line: &[u8]) -> Option<Vec<u8>> {
        let Ok(Value::Object(mut object)) = serde_json::from_slice::<Value>(line) else {
            // Nothing the owner sends is not a JSON object; drop it.
            return None;
        };
        if let Some(event) = object.get("event").and_then(Value::as_str) {
            return self.filter_event(event, &object).then(|| line.to_vec());
        }
        let Some(id) = object.get("id").map(Value::to_string) else {
            // A v2 response carries an id; anything else is not for the machine.
            return None;
        };
        // Only replies to requests this machine sent, each once.
        let pending = self.with_scope(|scope| scope.in_flight.remove(&id))?;
        let Some(pending) = pending else {
            return Some(line.to_vec());
        };
        let Some(Value::Object(data)) = object.get_mut("data") else { return Some(line.to_vec()) };
        match pending {
            Pending::List => {
                let kept: Vec<Value> = data
                    .get("conversations")
                    .and_then(Value::as_array)
                    .map(|all| all.iter().filter(|summary| in_scope(summary)).cloned().collect())
                    .unwrap_or_default();
                // The owner's whole list: the scope is exactly what it holds now.
                self.with_scope(|scope| {
                    scope.allowed = kept
                        .iter()
                        .filter_map(|summary| summary.get("id").and_then(Value::as_str))
                        .filter(|conversation| plain_id(conversation, "conv_"))
                        .map(str::to_owned)
                        .collect();
                });
                data.insert("conversations".into(), Value::Array(kept));
            }
            Pending::Search => {
                let allowed = self.with_scope(|scope| scope.allowed.clone());
                let kept: Vec<Value> = data
                    .get("hits")
                    .and_then(Value::as_array)
                    .map(|all| {
                        all.iter()
                            .filter(|hit| {
                                hit.get("conversation")
                                    .and_then(Value::as_str)
                                    .is_some_and(|c| allowed.contains(c))
                            })
                            .cloned()
                            .collect()
                    })
                    .unwrap_or_default();
                data.insert("hits".into(), Value::Array(kept));
            }
            Pending::Inbox(window) => {
                let allowed = self.with_scope(|scope| scope.allowed.clone());
                let kept: Vec<Value> = match data.remove("rows") {
                    Some(Value::Array(all)) => all
                        .into_iter()
                        .filter(|row| {
                            row.get("owner").and_then(Value::as_str).unwrap_or("local") == "local"
                                && row.get("id").and_then(Value::as_str).is_some_and(|c| allowed.contains(c))
                        })
                        .collect(),
                    _ => Vec::new(),
                };
                match window {
                    None => {
                        data.insert("rows".into(), Value::Array(kept));
                    }
                    Some(window) => cut_window(data, kept, window),
                }
            }
        }
        serde_json::to_vec(&Value::Object(object)).ok()
    }

    /// Conversation events in scope pass; a conversation the owner announces
    /// (`change.kind:"conversation"`) joins or leaves the scope by its
    /// participants. Every other event (terminal, workspace, cloud) is dropped.
    fn filter_event(&self, event: &str, object: &Map<String, Value>) -> bool {
        // Missed events: the machine refetches. It carries no conversation data.
        if event == "overflow" {
            return true;
        }
        if !FORWARDED_EVENTS.contains(&event) {
            return false;
        }
        let Some(conversation) = object.get("conversation").and_then(Value::as_str) else { return false };
        // The person's own list state, never an agent's.
        if event == "conversation-inbox-changed"
            && object.get("participant").and_then(Value::as_str) != Some(OWNER)
        {
            return false;
        }
        let change = object.get("change");
        if change.and_then(|c| c.get("kind")).and_then(Value::as_str) == Some("conversation")
            && let Some(summary) = change.and_then(|c| c.get("conversation"))
        {
            let keep = in_scope(summary) && plain_id(conversation, "conv_");
            self.with_scope(|scope| {
                if keep {
                    scope.allowed.insert(conversation.to_owned());
                } else {
                    scope.allowed.remove(conversation);
                }
            });
            return keep;
        }
        self.with_scope(|scope| scope.allowed.contains(conversation))
    }
}

/// A plain owner-made id: `prefix` then 1-64 ASCII letters and digits (the
/// relay gate's rule; `agent_` ids also allow `_` and `-`).
fn plain_id(value: &str, prefix: &str) -> bool {
    value.strip_prefix(prefix).is_some_and(|rest| {
        !rest.is_empty()
            && rest.len() <= 64
            && rest
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || (prefix == "agent_" && matches!(b, b'_' | b'-')))
    })
}

fn check_fields(object: &Map<String, Value>, allowed: &[&str], always: &[&str]) -> Result<(), String> {
    for key in object.keys() {
        if COMMAND_PARAMS.contains(&key.as_str()) {
            return Err(format!("{key} is refused"));
        }
        if !allowed.contains(&key.as_str()) && !always.contains(&key.as_str()) {
            return Err(format!("{key} is not accepted from a machine"));
        }
    }
    Ok(())
}

fn check_op(value: &Value) -> Result<(), String> {
    let Value::Object(op) = value else { return Err("op is not an object".into()) };
    let Some(kind) = op.get("kind").and_then(Value::as_str) else { return Err("op has no kind".into()) };
    let Some((_, fields)) = ALLOWED_OPS.iter().find(|(name, _)| *name == kind) else {
        return Err(format!("op {kind} is not available to a machine"));
    };
    check_fields(op, fields, &["kind"])?;
    for key in ["message_id", "thread_root"] {
        if let Some(message) = op.get(key)
            && !message.as_str().is_some_and(|m| plain_id(m, "msg_"))
        {
            return Err(format!("{key} is not a plain id"));
        }
    }
    if let Some(reply_to) = op.get("reply_to") {
        let Value::Object(reply_to) = reply_to else { return Err("reply_to is not an object".into()) };
        check_fields(reply_to, REPLY_TO_FIELDS, &[])?;
        if !reply_to.get("message_id").and_then(Value::as_str).is_some_and(|m| plain_id(m, "msg_")) {
            return Err("reply_to.message_id is not a plain id".into());
        }
    }
    match op.get("parts") {
        Some(Value::Array(parts)) => parts.iter().try_for_each(check_part),
        Some(_) => Err("parts is not an array".into()),
        None => Ok(()),
    }
}

/// Text parts (with runs) and attachment parts by hash. `work`, `question`
/// and `link_preview` parts are agents' or refused by name.
fn check_part(part: &Value) -> Result<(), String> {
    let Value::Object(part) = part else { return Err("a part is not an object".into()) };
    match part.get("type").and_then(Value::as_str) {
        Some("text") => {
            check_fields(part, TEXT_PART_FIELDS, &[])?;
            match part.get("runs") {
                None | Some(Value::Null) => Ok(()),
                Some(Value::Array(runs)) => runs.iter().try_for_each(|run| match run {
                    Value::Object(run) => check_fields(run, TEXT_RUN_FIELDS, &[]),
                    _ => Err("a run is not an object".into()),
                }),
                Some(_) => Err("runs is not an array".into()),
            }
        }
        Some("attachment") => check_fields(part, ATTACHMENT_PART_FIELDS, &[]),
        Some(other) => Err(format!("{other} parts are not available to a machine")),
        None => Err("a part has no type".into()),
    }
}

/// `home-inbox` asks for the local owner's rows only: the person's Cloud
/// inbox never crosses the link. It may ask for a window of them
/// (`super::inbox_window`) whose `ids` are plain conversation ids.
fn check_home_inbox(object: &Map<String, Value>) -> Result<Option<InboxWindow>, String> {
    match object.get("owners").and_then(Value::as_array).map(Vec::as_slice) {
        Some([only]) if only.as_str() == Some("local") => {}
        _ => return Err("owners must be [\"local\"]".into()),
    }
    let window = inbox_window(object)?;
    if let Some(InboxWindow::Ids(ids)) = &window
        && !ids.iter().all(|id| plain_id(id, "conv_"))
    {
        return Err("ids must be plain conversation ids".into());
    }
    Ok(window)
}

/// A pin (with an optional position) or an unread mark, values typed.
fn check_inbox_op(value: Option<&Value>) -> Result<(), String> {
    let Some(Value::Object(op)) = value else { return Err("op is not an object".into()) };
    let Some(kind) = op.get("kind").and_then(Value::as_str) else { return Err("op has no kind".into()) };
    let Some((_, fields)) = ALLOWED_INBOX_OPS.iter().find(|(name, _)| *name == kind) else {
        return Err(format!("op {kind} is not available to a machine"));
    };
    check_fields(op, fields, &["kind"])?;
    for key in ["pinned", "unread"] {
        if op.get(key).is_some_and(|v| !v.is_boolean()) {
            return Err(format!("{key} is not a bool"));
        }
    }
    if op.get("position").is_some_and(|v| !v.is_u64()) {
        return Err("position is not an unsigned integer".into());
    }
    if kind == "inbox.pin" && !op.contains_key("pinned")
        || kind == "inbox.mark_unread" && !op.contains_key("unread")
    {
        return Err(format!("op {kind} is missing its value"));
    }
    Ok(())
}

/// An upload names a conversation (checked above) on `begin`; the other
/// steps name the upload the same connection began.
fn check_upload(object: &Map<String, Value>) -> Result<(), String> {
    match object.get("op").and_then(Value::as_str) {
        Some("begin") if object.contains_key("conversation") => Ok(()),
        Some("begin") => Err("begin names no conversation".into()),
        Some("chunk" | "commit" | "cancel") if !object.contains_key("conversation") => Ok(()),
        Some(step) => Err(format!("upload step {step} is not available to a machine")),
        None => Err("missing op".into()),
    }
}

fn check_resource(object: &Map<String, Value>) -> Result<(), String> {
    check_fields(object, RESOURCE_FIELDS, &[])?;
    if object.get("protocol").and_then(Value::as_str) != Some("cmux.protocol/2")
        || object.get("type").and_then(Value::as_str) != Some("request")
    {
        return Err("only cmux.protocol/2 requests".into());
    }
    let operation = object.get("operation").and_then(Value::as_str).unwrap_or_default();
    let Some((_, params)) = ALLOWED_RESOURCE_OPERATIONS.iter().find(|(name, _)| *name == operation) else {
        return Err(format!("{operation} is not available to a machine"));
    };
    let Some(Value::Object(fields)) = object.get("params") else {
        return Err("params is not an object".into());
    };
    check_fields(fields, params, &[])?;
    for key in ["machine", "session"] {
        if fields.get(key).is_some_and(|v| v.as_str() != Some("current")) {
            return Err(format!("{key} must be current"));
        }
    }
    if fields.iter().any(|(key, value)| key != "machine" && key != "session" && !value.is_string()) {
        return Err("engine fields are strings".into());
    }
    Ok(())
}

#[cfg(test)]
#[path = "machine_tests.rs"]
mod tests;
