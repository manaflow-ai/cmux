//! The `chief` service's line filter: a phone of the Mac's owner talking to
//! the Chief's conversation owner (the cmux-tui session `cmux-chief-<hash>`
//! of `~/.cmux/chief/<account>`, plans/cmux-next/home-state-ownership.md).
//!
//! cmux-mobile-host reaches that daemon over its Unix socket, so the daemon treats
//! every line as the Mac owner's own trusted connection (`user_local`). This
//! filter is the only place a phone's authority over Chief is narrowed. It
//! follows the rules of the daemon's own remote relay gate
//! (`cmux-tui-core/src/server/remote_relay/gate.rs`): default deny, a
//! command passes only by its exact name with exactly the params listed,
//! command-bearing params are refused everywhere, ids must be plain
//! owner-made ids, and op kinds and message parts are allowlisted. Beyond
//! the relay it allows what Chief on the Mac does for its owner (attachments,
//! threads, search, rename, question answers and the brain's engine
//! controls), and it scopes every object: a phone sees and writes only
//! conversations between the owner (`user_local`) and agents (`agent_*`).
//! Events and list replies for any other conversation never reach the
//! phone. See cmux-next-ios/verify/relay-security.md, "Chief".

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, PoisonError};

use serde_json::{Map, Value};

use crate::policy::{MAXIMUM_LINE_BYTES, Verdict, error_line};

/// Params that carry a command to run. Refused on every command and op
/// (the relay gate's list).
const COMMAND_PARAMS: &[&str] = &["initial_command", "command", "tmux_start_command", "pane_start_command"];

/// The owner, as the daemon names the human on a trusted local connection.
const OWNER: &str = "user_local";

/// v12 commands a phone may send, with exactly the params each accepts.
/// Not listed (refused): `conversation-create` (the Mac creates Chief),
/// `conversation-import`, `conversation-bind`, `conversation-agent-token`
/// (would let the phone speak as Chief), `conversation-draft` (agents only),
/// `chief-inspect` (the memory inspector stays on the Mac), every `cloud-*`
/// and every non-conversation command.
pub const ALLOWED_COMMANDS: &[(&str, &[&str])] = &[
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
    // (``InboxWindow``); the owner never sees them. `since` (a revision) goes
    // to the owner, which answers the rows changed since (`home-inbox-since-v1`).
    ("home-inbox", &["owners", "offset", "limit", "ids", "since"]),
    // `op_id`: a resend after a lost reply runs once at an owner with
    // `conversation-inbox-op-once-v1`; an older owner ignores it.
    ("conversation-inbox-op", &["conversation", "op", "op_id"]),
];

/// `conversation-inbox-op` kinds a phone may send, with their exact fields
/// (`inbox.mute` is the Cloud owner's and is not here).
const ALLOWED_INBOX_OPS: &[(&str, &[&str])] =
    &[("inbox.pin", &["pinned", "position"]), ("inbox.mark_unread", &["unread"])];

/// Op kinds a phone may send, with their exact fields. Refused by omission:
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

/// `cmux.protocol/2` operations a phone may send: the brain's engine
/// controls the Mac's Chief settings use (ChiefControlClient). The daemon
/// answers them only on the owner's trusted connection, which this is.
const ALLOWED_RESOURCE_OPERATIONS: &[(&str, &[&str])] = &[
    ("chief.engine.get", &["machine", "session"]),
    ("chief.engine.set", &["machine", "session", "harness", "model", "effort", "speed", "compactor_speed"]),
    ("chief.stop", &["machine", "session", "name"]),
];
const RESOURCE_FIELDS: &[&str] = &["protocol", "type", "id", "operation", "params", "idempotency_key"];

/// Events a phone receives, for conversations in scope only.
const FORWARDED_EVENTS: &[&str] =
    &["conversation-changed", "conversation-typing", "conversation-inbox-changed"];

/// Requests a phone may have waiting for a reply at once.
pub const MAXIMUM_IN_FLIGHT: usize = 256;

/// What a forwarded request's reply needs.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Pending {
    /// `conversation-list`: keep only conversations in scope, and learn them.
    List,
    /// `conversation-search`: keep only hits in scope.
    Search,
    /// `home-inbox`: keep only the local owner's rows in scope, then the
    /// window the phone asked for, if any. A `since` read carries the scope
    /// generation it was judged under (see `Scope::delta_generation`).
    Inbox(Option<InboxWindow>, Option<u64>),
}

/// The most rows one windowed `home-inbox` reply carries.
pub const HOME_INBOX_WINDOW_MAX: u64 = 500;
/// The most conversations one `home-inbox` `ids` read names.
pub const HOME_INBOX_IDS_MAX: usize = 64;

/// A window of the phone's Home list, cut here after the scope narrowed the
/// owner's rows, so its positions and `total` are the phone's own list
/// (the owner's list holds conversations the phone never sees). The phone
/// reads its first screen with `limit` alone, and a row an event names with
/// `ids` (each row then carries its `index` in the whole list), instead of
/// every row on every change (cmux-next-ios/design/instant-perf.md,
/// `home_list_first_screen`, `home_list_one_row_update`). A host without
/// this refuses the params, and the phone falls back to the whole list.
#[derive(Debug, Clone, PartialEq, Eq)]
enum InboxWindow {
    Range { offset: usize, limit: usize },
    Ids(Vec<String>),
}

#[derive(Debug, Default)]
struct Scope {
    /// Conversations the phone may name: listed (or announced) by the owner
    /// and between the owner and agents only.
    allowed: HashSet<String>,
    /// Every forwarded request waiting for its reply, by `id` (as JSON
    /// text), with what its reply needs. An id is never reused while it
    /// waits, so a reply cannot be taken for another request's.
    in_flight: HashMap<String, Option<Pending>>,
    /// Bumped each time `allowed` changes. A `since` delta is narrowed by
    /// today's scope, so a conversation that left scope would stay on the
    /// phone and one that joined would never arrive: a `since` read goes to
    /// the owner as `since: 0` (the whole list) unless the scope is the one
    /// the phone's last `since` reply was narrowed by.
    generation: u64,
    /// The scope generation of the last `since` reply the phone got.
    delta_generation: Option<u64>,
}

/// The per-channel policy; clones share one scope (one per direction).
#[derive(Debug, Clone, Default)]
pub struct ChiefPolicy {
    scope: Arc<Mutex<Scope>>,
    /// Supervised: a `question.answer` counts only with this phone's signed
    /// approval (`chief_answers.rs`). None (unsupervised): no keys to check.
    answers: Option<crate::chief_answers::AnswerCheck>,
}

/// True for a conversation between the owner and agents only.
pub fn in_scope(summary: &Value) -> bool {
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

impl ChiefPolicy {
    pub fn new() -> Self {
        Self::default()
    }

    /// A paired link's policy: its `question.answer`s need the phone's signature.
    pub fn signed(answers: crate::chief_answers::AnswerCheck) -> Self {
        Self { answers: Some(answers), ..Self::default() }
    }

    fn with_scope<T>(&self, f: impl FnOnce(&mut Scope) -> T) -> T {
        f(&mut self.scope.lock().unwrap_or_else(PoisonError::into_inner))
    }

    /// Judge one newline-stripped phone request line.
    pub fn evaluate(&self, line: &[u8]) -> Verdict {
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
            return refuse(format!("{command} is not available to a phone"));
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
                    "{command}: {conversation} is not a Chief conversation of this phone"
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
                    // iPhone's Face ID signature only (chief_answers.rs).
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
        let mut delta_generation = None;
        if command == "home-inbox" {
            match check_home_inbox(&object) {
                Ok(asked) => window = asked,
                Err(why) => return refuse(format!("{command}: {why}")),
            }
            if object.contains_key("since") {
                let (generation, stale) = self
                    .with_scope(|scope| (scope.generation, scope.delta_generation != Some(scope.generation)));
                delta_generation = Some(generation);
                if stale && object.get("since").and_then(Value::as_u64) != Some(0) {
                    let mut whole = object.clone();
                    whole.insert("since".into(), Value::from(0u64));
                    rewrite = serde_json::to_vec(&Value::Object(whole)).ok();
                }
            }
            if window.is_some() {
                // Once a conversation-list taught the scope, the owner builds only the
                // window, over the phone's scope (`home-inbox-window-v1`, `scope: "agents"`:
                // exactly `in_scope`); its reply says `window: true`. Before that, or from an
                // owner without it (no `window`), the window is cut here from the narrowed
                // whole list.
                let listed = self.with_scope(|scope| scope.generation > 0);
                let mut sent = object.clone();
                if listed {
                    sent.insert("scope".into(), Value::from("agents"));
                } else {
                    for key in ["offset", "limit", "ids"] {
                        sent.remove(key);
                    }
                }
                rewrite = serde_json::to_vec(&Value::Object(sent)).ok();
            }
        }
        if command == "conversation-inbox-op" {
            if !object.contains_key("conversation") {
                return refuse(format!("{command}: missing conversation"));
            }
            if let Err(why) = check_inbox_op(object.get("op")) {
                return refuse(format!("{command}: {why}"));
            }
            if object
                .get("op_id")
                .is_some_and(|id| !id.as_str().is_some_and(|id| !id.is_empty() && id.len() <= 128))
            {
                return refuse(format!("{command}: op_id is not a short string"));
            }
        }
        let pending = match command {
            "conversation-list" => Some(Pending::List),
            "conversation-search" => Some(Pending::Search),
            "home-inbox" => Some(Pending::Inbox(window, delta_generation)),
            _ => None,
        };
        self.with_scope(|scope| scope.in_flight.insert(key, pending));
        match rewrite {
            Some(line) => Verdict::Rewrite(line),
            None => Verdict::Forward,
        }
    }

    /// Filter one newline-stripped line from the daemon: `None` drops it,
    /// `Some` is what the phone gets (the line itself, or a narrowed copy).
    pub fn filter_reply(&self, line: &[u8]) -> Option<Vec<u8>> {
        let Ok(Value::Object(mut object)) = serde_json::from_slice::<Value>(line) else {
            // Nothing the owner sends is not a JSON object; drop it.
            return None;
        };
        if let Some(event) = object.get("event").and_then(Value::as_str) {
            return self.filter_event(event, &object).then(|| line.to_vec());
        }
        let Some(id) = object.get("id").map(Value::to_string) else {
            // A v2 response carries an id; anything else is not for the phone.
            return None;
        };
        // Only replies to requests this phone sent, each once.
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
                    let allowed: HashSet<String> = kept
                        .iter()
                        .filter_map(|summary| summary.get("id").and_then(Value::as_str))
                        .filter(|conversation| plain_id(conversation, "conv_"))
                        .map(str::to_owned)
                        .collect();
                    if allowed != scope.allowed {
                        scope.allowed = allowed;
                        scope.generation += 1;
                    }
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
            Pending::Inbox(window, delta_generation) => {
                if let Some(generation) = delta_generation {
                    self.with_scope(|scope| scope.delta_generation = Some(generation));
                }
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
                let total = kept.len();
                // The owner built the window over the phone's scope: its positions,
                // `total` and `order` are the phone's list already.
                let owner_cut = data.remove("window").and_then(|cut| cut.as_bool()) == Some(true);
                let rows = match window {
                    None => kept,
                    Some(_) if owner_cut => kept,
                    Some(InboxWindow::Range { offset, limit }) => {
                        data.insert("offset".into(), Value::from(offset));
                        data.insert("total".into(), Value::from(total));
                        kept.into_iter().skip(offset).take(limit).collect()
                    }
                    Some(InboxWindow::Ids(ids)) => {
                        data.insert("total".into(), Value::from(total));
                        data.insert("order".into(), Value::from(order_digest(&kept)));
                        kept.into_iter()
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
                // A `since` delta (`full: false`): `rows` are the changed rows,
                // narrowed above. The owner's `index` and `total` count rows the
                // phone never sees, so they go; removed ids keep only the scope's.
                let rows = if data.get("full").and_then(Value::as_bool) == Some(false) {
                    data.remove("total");
                    if let Some(Value::Array(removed)) = data.remove("removed") {
                        let removed: Vec<Value> = removed
                            .into_iter()
                            .filter(|id| id.as_str().is_some_and(|c| allowed.contains(c)))
                            .collect();
                        data.insert("removed".into(), Value::Array(removed));
                    }
                    rows.into_iter()
                        .map(|mut row| {
                            if let Value::Object(fields) = &mut row {
                                fields.remove("index");
                            }
                            row
                        })
                        .collect()
                } else {
                    rows
                };
                data.insert("rows".into(), Value::Array(rows));
            }
        }
        serde_json::to_vec(&Value::Object(object)).ok()
    }

    /// Conversation events in scope pass; a conversation the owner announces
    /// (`change.kind:"conversation"`) joins or leaves the scope by its
    /// participants. Every other event (terminal, workspace, cloud) is dropped.
    fn filter_event(&self, event: &str, object: &Map<String, Value>) -> bool {
        // Missed events: the phone refetches. It carries no conversation data.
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
                let changed = if keep {
                    scope.allowed.insert(conversation.to_owned())
                } else {
                    scope.allowed.remove(conversation)
                };
                if changed {
                    scope.generation += 1;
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
            return Err(format!("{key} is not accepted from a phone"));
        }
    }
    Ok(())
}

fn check_op(value: &Value) -> Result<(), String> {
    let Value::Object(op) = value else { return Err("op is not an object".into()) };
    let Some(kind) = op.get("kind").and_then(Value::as_str) else { return Err("op has no kind".into()) };
    let Some((_, fields)) = ALLOWED_OPS.iter().find(|(name, _)| *name == kind) else {
        return Err(format!("op {kind} is not available to a phone"));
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
        Some(other) => Err(format!("{other} parts are not available to a phone")),
        None => Err("a part has no type".into()),
    }
}

/// The phone's whole-list order as one digest (FNV-1a 64 over each row id and a newline,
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

/// `home-inbox` asks for the local owner's rows only: the person's Cloud
/// inbox never crosses the link. It may ask for a window of them: `limit`
/// (1-500) rows from `offset` (default 0), or the rows of up to 64 plain
/// conversation ids (`ids`), never both.
fn check_home_inbox(object: &Map<String, Value>) -> Result<Option<InboxWindow>, String> {
    match object.get("owners").and_then(Value::as_array).map(Vec::as_slice) {
        Some([only]) if only.as_str() == Some("local") => {}
        _ => return Err("owners must be [\"local\"]".into()),
    }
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
    if number("since")?.is_some() {
        // A delta is the owner's, over its whole list; no window is cut from it.
        if offset.is_some() || limit.is_some() || object.contains_key("ids") {
            return Err("since takes no offset, limit or ids".into());
        }
        return Ok(None);
    }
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
            .map(|id| id.as_str().filter(|id| plain_id(id, "conv_")).map(str::to_owned))
            .collect::<Option<Vec<_>>>()
            .ok_or("ids must be plain conversation ids")?;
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

/// A pin (with an optional position) or an unread mark, values typed.
fn check_inbox_op(value: Option<&Value>) -> Result<(), String> {
    let Some(Value::Object(op)) = value else { return Err("op is not an object".into()) };
    let Some(kind) = op.get("kind").and_then(Value::as_str) else { return Err("op has no kind".into()) };
    let Some((_, fields)) = ALLOWED_INBOX_OPS.iter().find(|(name, _)| *name == kind) else {
        return Err(format!("op {kind} is not available to a phone"));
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
        Some(step) => Err(format!("upload step {step} is not available to a phone")),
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
        return Err(format!("{operation} is not available to a phone"));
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
#[path = "chief_policy_tests.rs"]
mod tests;
