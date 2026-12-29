//! Request and reply mapping between the daemon commands and the cloud's
//! Home routes (home-cloud-proxy.md sections 4 and 7). Pure: no I/O.

use serde::Deserialize;
use serde_json::{Map, Value, json};

use super::CloudError;
use super::service::HttpReply;
use cmux_json::JsonSet as _;

/// Op kinds `cloud-conversation-op` forwards. Every other kind is refused
/// before any network call (default deny).
pub const CLOUD_OP_KINDS: &[&str] = &[
    "dm.open",
    "conversation.create",
    "participants.add",
    "participants.remove",
    "participants.set_role",
    "participants.unban",
    "ownership.transfer",
    "grant.create",
    "grant.revoke",
    "message.send",
    "message.edit",
    "message.retract",
    "reaction.add",
    "reaction.remove",
    "read_cursor.set",
    "title.set",
    // A group's "Chiefs Reply" setting (wake_policy), owner only (chief-group-chats-DESIGN.md).
    "conversation.settings.set",
    "thread.update",
    "invite.create",
    // Message requests (home-messaging-invites DESIGN 2.3): the invited
    // address's verified owner accepts without the link, or dismisses (and
    // with `block`, blocks the sender).
    "invite.accept_verified",
    "request.dismiss",
];

/// Kinds that create or open a conversation and therefore name none.
const UNSCOPED_KINDS: &[&str] = &["dm.open", "conversation.create"];
const ORIGINS: &[&str] = &["user", "cli", "mcp", "script", "remote"];
/// The backend's `IdempotencyKey` (backend/packages/protocol/src/schemas.ts).
const MAX_KEY_CHARS: usize = 128;
pub(crate) const MAX_TAIL: u32 = 50;
pub(crate) const MAX_PAGE: u32 = 200;
/// home-core `TABLE_MSG` and `TABLE_INV`, inbox `TABLE_ENTRY`.
const TABLE_MSG: &str = "msg";
const TABLE_INV: &str = "inv";
/// MuxDO's wake rows (home-core mux/domain.ts `TABLE_WAKE`).
const TABLE_WAKE: &str = "wake";
const TABLE_ENTRY: &str = "entry";

/// An upstream stream the daemon can subscribe to.
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Target {
    Inbox,
    Conversation(String),
    /// The leased chief's MuxDO wake queue (`mux:<agent>`). The agent comes
    /// from the lease's chief token (`CloudSession::agent`), never from a
    /// request.
    Mux(String),
    /// The person's synced app storage (`appkv:<user>`, a UserDO stream): one
    /// row per (app, key). The daemon itself is its only subscriber
    /// (cmux-tui-core apps/synced.rs); its events never reach a client.
    AppKv,
}

impl Target {
    pub(crate) fn scope(&self) -> &'static str {
        match self {
            Self::Inbox => "inbox",
            Self::Conversation(_) => "conversation",
            Self::Mux(_) => "mux",
            Self::AppKv => "appkv",
        }
    }

    /// The upstream WebSocket path.
    pub(crate) fn wire_path(&self) -> String {
        match self {
            Self::Inbox | Self::AppKv => "/v1/wire/user".to_string(),
            Self::Conversation(id) => format!("/v1/wire/conv/{id}"),
            Self::Mux(agent) => format!("/v1/wire/mux/{agent}"),
        }
    }
}

/// A chief id as the Worker writes it: `agent_` and 1-64 characters of
/// `[A-Za-z0-9_-]`. Checked before an id enters a URL path.
pub fn valid_agent_id(id: &str) -> bool {
    id.strip_prefix("agent_").is_some_and(|rest| {
        !rest.is_empty()
            && rest.len() <= 64
            && rest.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
    })
}

/// One wake as the brain gets it: ids only (`conversation`, `seq`, `reason`),
/// never message text; the brain reads the message through its own
/// authorized conversation read.
pub(crate) fn wake_ids(row: &Value) -> Option<Value> {
    let conversation = row.get("conversation")?.as_str().filter(|c| valid_conversation_id(c))?;
    let seq = row.get("seq")?.as_u64()?;
    let reason = row.get("reason")?.as_str()?;
    Some(json!({"conversation": conversation, "seq": seq, "reason": reason}))
}

/// The wakes a MuxDO event frame wrote (`mux.wake` upserts of table `wake`).
pub(crate) fn mux_wakes(frame: &Value) -> Vec<Value> {
    frame
        .get("effects")
        .map(|effects| upserts(effects, TABLE_WAKE).filter_map(wake_ids).collect())
        .unwrap_or_default()
}

/// The pending wakes of a MuxDO snapshot frame (its `wake` rows).
pub(crate) fn mux_pending(frame: &Value) -> Vec<Value> {
    frame
        .get("rows")
        .filter(|rows| rows.get("table").and_then(Value::as_str) == Some(TABLE_WAKE))
        .and_then(|rows| rows.get("rows"))
        .and_then(Value::as_array)
        .map(|rows| rows.iter().filter_map(|row| row.get("row")).filter_map(wake_ids).collect())
        .unwrap_or_default()
}

/// `conv_<26>` or `conv_dm_<26>` in Crockford base32 (the Worker's
/// CONVERSATION_ID). Checked before an id enters a URL path.
pub fn valid_conversation_id(id: &str) -> bool {
    let suffix = id.strip_prefix("conv_dm_").or_else(|| id.strip_prefix("conv_"));
    suffix.is_some_and(|suffix| {
        suffix.len() == 26
            && suffix.bytes().all(|byte| {
                byte.is_ascii_digit()
                    || (byte.is_ascii_uppercase() && !matches!(byte, b'I' | b'L' | b'O' | b'U'))
            })
    })
}

pub(crate) fn require_conversation(id: &str) -> Result<(), CloudError> {
    if valid_conversation_id(id) {
        Ok(())
    } else {
        Err(CloudError::BadRequest(format!("conversation {id:?} is not a conversation id")))
    }
}

/// A Chief participant id (`agent_` and 1-64 letters or digits): the path
/// segment of the Chief brain's run reads.
pub(crate) fn require_agent(id: &str) -> Result<(), CloudError> {
    let valid = id.strip_prefix("agent_").is_some_and(|rest| {
        (1..=64).contains(&rest.len()) && rest.bytes().all(|b| b.is_ascii_alphanumeric())
    });
    if valid {
        Ok(())
    } else {
        Err(CloudError::BadRequest(format!("agent {id:?} is not a Chief id")))
    }
}

/// `cloud-conversation-op` params.
#[derive(Debug, Clone, Deserialize)]
pub struct OpRequest {
    #[serde(default)]
    pub conversation: Option<String>,
    pub idempotency_key: String,
    #[serde(default)]
    pub origin: Option<String>,
    pub op: Value,
}

/// The `POST /v1/ops` body for one op: `{op, params, idempotency_key, origin}`.
/// The op's fields go to the owner unchanged; only `kind` and `conversation`
/// move.
pub(crate) fn op_body(request: &OpRequest) -> Result<Value, CloudError> {
    let key = &request.idempotency_key;
    if key.is_empty() || key.chars().count() > MAX_KEY_CHARS {
        return Err(CloudError::BadRequest(format!(
            "idempotency_key must be 1-{MAX_KEY_CHARS} characters"
        )));
    }
    let origin = request.origin.as_deref().unwrap_or("cli");
    if !matches!(origin, "user" | "cli" | "mcp" | "script" | "remote") {
        return Err(CloudError::BadRequest(format!("origin must be one of {ORIGINS:?}")));
    }
    let Value::Object(fields) = &request.op else {
        return Err(CloudError::BadRequest("op must be an object tagged by kind".into()));
    };
    let Some(kind) = fields.get("kind").and_then(Value::as_str) else {
        return Err(CloudError::BadRequest("op.kind must be a string".into()));
    };
    let known_kind = matches!(
        kind,
        "dm.open"
            | "conversation.create"
            | "participants.add"
            | "participants.remove"
            | "participants.set_role"
            | "participants.unban"
            | "ownership.transfer"
            | "grant.create"
            | "grant.revoke"
            | "message.send"
            | "message.edit"
            | "message.retract"
            | "reaction.add"
            | "reaction.remove"
            | "read_cursor.set"
            | "title.set"
            | "conversation.settings.set"
            | "thread.update"
            | "invite.create"
            | "invite.accept_verified"
            | "request.dismiss"
    );
    if !known_kind {
        return Err(CloudError::daemon_reject(
            "unsupported_op",
            format!("{kind} is not a cloud conversation op"),
        ));
    }
    let mut params = Map::with_capacity(fields.len());
    for (k, v) in fields {
        if k.as_str() != "kind" {
            params.insert(k.clone(), v.clone());
        }
    }
    if params.contains_key("conversation") {
        return Err(CloudError::BadRequest(
            "name the conversation at the top level, not inside op".into(),
        ));
    }
    let unscoped = UNSCOPED_KINDS.contains(&kind);
    match (&request.conversation, unscoped) {
        (Some(_), true) => {
            return Err(CloudError::BadRequest(format!("{kind} does not name a conversation")));
        }
        (None, false) => {
            return Err(CloudError::BadRequest(format!("{kind} needs a conversation")));
        }
        (Some(conversation), false) => {
            require_conversation(conversation)?;
            params.insert("conversation".into(), Value::String(conversation.clone()));
        }
        (None, true) => {}
    }
    Ok(json!({"op": kind, "params": params, "idempotency_key": key, "origin": origin}))
}

/// Op kinds `cloud-inbox-op` forwards to the person's UserDO inbox (the
/// person's own list state: home-core `inbox.pin`, `inbox.mark_unread`,
/// `inbox.mute`). Every other kind is refused before any network call
/// (default deny).
pub const CLOUD_INBOX_OP_KINDS: &[&str] = &["inbox.pin", "inbox.mark_unread", "inbox.mute"];

/// `cloud-inbox-op` params: one inbox op on one conversation's entry.
#[derive(Debug, Clone, Deserialize)]
pub struct InboxOpRequest {
    pub conversation: String,
    pub idempotency_key: String,
    pub op: Value,
}

/// The `POST /v1/ops` body of one inbox op: `{op, params, idempotency_key}`
/// with the op's fields and the conversation as `params`.
pub(crate) fn inbox_op_body(request: &InboxOpRequest) -> Result<Value, CloudError> {
    let key = &request.idempotency_key;
    if key.is_empty() || key.chars().count() > MAX_KEY_CHARS {
        return Err(CloudError::BadRequest(format!(
            "idempotency_key must be 1-{MAX_KEY_CHARS} characters"
        )));
    }
    require_conversation(&request.conversation)?;
    let Value::Object(fields) = &request.op else {
        return Err(CloudError::BadRequest("op must be an object tagged by kind".into()));
    };
    let Some(kind) = fields.get("kind").and_then(Value::as_str) else {
        return Err(CloudError::BadRequest("op.kind must be a string".into()));
    };
    if !CLOUD_INBOX_OP_KINDS.contains(&kind) {
        return Err(CloudError::daemon_reject(
            "unsupported_op",
            format!("{kind} is not a cloud inbox op"),
        ));
    }
    if fields.contains_key("conversation") {
        return Err(CloudError::BadRequest(
            "name the conversation at the top level, not inside op".into(),
        ));
    }
    let mut params: Map<String, Value> = fields
        .iter()
        .filter(|(name, _)| name.as_str() != "kind")
        .map(|(k, v)| (k.clone(), v.clone()))
        .collect();
    params.insert("conversation".into(), Value::String(request.conversation.clone()));
    Ok(json!({"op": kind, "params": params, "idempotency_key": key}))
}

pub(crate) fn read_body(op: &str, params: Value) -> Value {
    json!({"op": op, "params": params})
}

/// `{code, message, retryable}` of an error body, top level or under `error`.
fn error_fields(body: &Value) -> Option<(String, String, bool)> {
    let error = body.get("error").filter(|error| error.is_object()).unwrap_or(body);
    let code = error.get("code")?.as_str()?.to_string();
    let message = error.get("message").and_then(Value::as_str).unwrap_or_default().to_string();
    let retryable = error.get("retryable").and_then(Value::as_bool).unwrap_or(false);
    Some((code, message, retryable))
}

/// HTTP status handling shared by reads and mutations.
pub(crate) fn classify(reply: &HttpReply) -> Result<(), CloudError> {
    match reply.status {
        200..=299 => Ok(()),
        401 => Err(CloudError::Unauthenticated),
        400..=499 => match error_fields(&reply.body) {
            Some((code, message, retryable)) => {
                Err(CloudError::Rejected { code, message, retryable })
            }
            // An edge or proxy answered without the owner's body: the
            // request was refused, not lost. Only 429 may succeed later.
            None if reply.status == 429 => Err(CloudError::Rejected {
                code: "rate_limited".into(),
                message: "HTTP 429 without an error body".into(),
                retryable: true,
            }),
            None => Err(CloudError::Rejected {
                code: format!("http_{}", reply.status),
                message: format!("HTTP {} without an error body", reply.status),
                retryable: false,
            }),
        },
        status => Err(CloudError::Unavailable(format!("HTTP {status}"))),
    }
}

/// A `POST /v1/ops` reply as `cloud-conversation-op` data, or the owner's
/// reject.
pub(crate) fn mutation_data(reply: HttpReply) -> Result<Value, CloudError> {
    classify(&reply)?;
    let body = reply.body;
    match body.get("ok").and_then(Value::as_bool) {
        Some(true) => {}
        Some(false) => {
            return Err(match error_fields(&body) {
                Some((code, message, retryable)) => {
                    CloudError::Rejected { code, message, retryable }
                }
                None => CloudError::Unavailable("a refused op without an error".into()),
            });
        }
        None => return Err(CloudError::Unavailable("malformed op reply".into())),
    }
    let Value::Object(mut body_map) = body else {
        return Err(CloudError::Unavailable("malformed op reply".into()));
    };
    let value = body_map.remove("value").unwrap_or(Value::Null);
    let mut data = Map::with_capacity(8);
    for lifted in ["rev", "seq", "change"] {
        if let Some(field) = value.get(lifted) {
            data.insert(lifted.into(), field.clone());
        }
    }
    data.insert("value".into(), value);
    data.insert("replayed".into(), body_map.remove("replayed").unwrap_or(Value::Bool(false)));
    for envelope in ["transaction", "stream"] {
        data.insert(
            envelope.into(),
            body_map.remove(envelope).unwrap_or_else(|| Value::String(String::new())),
        );
    }
    data.insert("sequence".into(), body_map.remove("sequence").unwrap_or(json!(0)));
    Ok(Value::Object(data))
}

/// A `POST /v1/read` reply: `(value, revision)`.
pub(crate) fn read_value(reply: HttpReply) -> Result<(Value, Value), CloudError> {
    classify(&reply)?;
    let Value::Object(mut map) = reply.body else {
        return Err(CloudError::Unavailable("malformed read reply".into()));
    };
    let Some(value) = map.remove("value") else {
        return Err(CloudError::Unavailable("malformed read reply".into()));
    };
    let revision = map.remove("revision").unwrap_or_else(|| Value::String(String::new()));
    Ok((value, revision))
}

pub(crate) fn inbox_list_data(value: Value, revision: Value) -> Result<Value, CloudError> {
    let Value::Object(mut map) = value else {
        return Err(CloudError::Unavailable("inbox.list without entries".into()));
    };
    let entries = map
        .remove("entries")
        .filter(Value::is_array)
        .ok_or_else(|| CloudError::Unavailable("inbox.list without entries".into()))?;
    // The owner's keyset cursor of the next page; null on the last page (and from an older owner).
    let next_cursor = map.remove("next_cursor").filter(Value::is_string).unwrap_or(Value::Null);
    let mut out = Map::with_capacity(3);
    out.insert("entries".into(), entries);
    out.insert("revision".into(), revision);
    out.insert("next_cursor".into(), next_cursor);
    Ok(Value::Object(out))
}

/// `home.requests.list` data: `{requests}` with only rows whose
/// `conversation` is a conversation id (nothing else names an id).
pub(crate) fn requests_list_data(value: Value) -> Result<Value, CloudError> {
    let Value::Object(mut map) = value else {
        return Err(CloudError::Unavailable("home.requests.list without requests".into()));
    };
    let Some(Value::Array(mut rows)) = map.remove("requests") else {
        return Err(CloudError::Unavailable("home.requests.list without requests".into()));
    };
    rows.retain(|row| {
        row.get("conversation").and_then(Value::as_str).is_some_and(valid_conversation_id)
    });
    let mut out = Map::with_capacity(1);
    out.insert("requests".into(), Value::Array(rows));
    Ok(Value::Object(out))
}

pub(crate) fn history_data(value: Value) -> Result<Value, CloudError> {
    let Value::Object(mut map) = value else {
        return Err(CloudError::Unavailable("conversation.history without messages".into()));
    };
    let messages = map
        .remove("messages")
        .filter(Value::is_array)
        .ok_or_else(|| CloudError::Unavailable("conversation.history without messages".into()))?;
    let has_more = map.get("has_more").and_then(Value::as_bool).unwrap_or(false);
    let mut out = Map::with_capacity(3);
    out.insert("messages".into(), messages);
    out.insert("has_more".into(), Value::Bool(has_more));
    if let Some(threads) = map.remove("threads").filter(Value::is_array) {
        out.insert("threads".into(), threads);
    }
    Ok(Value::Object(out))
}

/// An invite as subscribers see it: never its token hash.
fn public_invite(invite: &Value) -> Value {
    let mut invite = invite.clone();
    if let Value::Object(fields) = &mut invite {
        fields.remove("token_hash");
    }
    invite
}

/// home-core `summary(head, last)`: the head with owner `cloud`, without the
/// loop guard counters, import provenance or invite token hashes.
pub(crate) fn summary_from_head(head: &Value, last_message: Option<&Value>) -> Value {
    let mut summary = Map::new();
    summary.insert("owner".into(), Value::String("cloud".into()));
    for field in ["id", "title", "participants", "last_seq", "rev", "created_at", "updated_at"] {
        summary.insert(field.into(), head.get(field).cloned().unwrap_or(Value::Null));
    }
    if let Some(last) = last_message {
        summary.insert("last_message".into(), last.clone());
    }
    summary.insert(
        "read_cursors".into(),
        head.get("read_cursors").cloned().unwrap_or_else(|| json!({})),
    );
    for field in ["kind", "team", "created_by", "state", "settings", "retention_days"] {
        if let Some(value) = head.get(field).filter(|value| !value.is_null()) {
            summary.insert(field.into(), value.clone());
        }
    }
    if let Some(invites) = head.get("invites").and_then(Value::as_array) {
        summary.insert("invites".into(), Value::Array(invites.iter().map(public_invite).collect()));
    }
    Value::Object(summary)
}

fn seq_of(message: &Value) -> u64 {
    message.get("seq").and_then(Value::as_u64).unwrap_or(0)
}

/// Summary, messages, rev and stream seq of an owner snapshot frame
/// (`{t:"snapshot", stream, seq, state, rows:{table:"msg", rows:[{key, n, row}]}}`).
pub(crate) fn snapshot_parts(frame: &Value) -> Result<(Value, Vec<Value>, u64, u64), CloudError> {
    let head = frame.get("state").filter(|state| state.is_object()).ok_or_else(|| {
        CloudError::daemon_reject("unknown_conversation", "the conversation has no state")
    })?;
    let seq = frame
        .get("seq")
        .and_then(Value::as_u64)
        .ok_or_else(|| CloudError::Unavailable("snapshot without seq".into()))?;
    let mut messages: Vec<Value> = frame
        .get("rows")
        .filter(|rows| rows.get("table").and_then(Value::as_str) == Some(TABLE_MSG))
        .and_then(|rows| rows.get("rows"))
        .and_then(Value::as_array)
        .map(|rows| rows.iter().filter_map(|row| row.get("row").cloned()).collect())
        .unwrap_or_default();
    messages.sort_by_key(seq_of);
    let rev = head.get("rev").and_then(Value::as_u64).unwrap_or(0);
    let summary = summary_from_head(head, messages.last());
    Ok((summary, messages, rev, seq))
}

pub(crate) fn snapshot_data(frame: &Value) -> Result<Value, CloudError> {
    let (summary, messages, rev, seq) = snapshot_parts(frame)?;
    Ok(with_threads(
        json!({"conversation": summary, "messages": messages, "rev": rev, "seq": seq}),
        frame,
    ))
}

/// The owner's `threads` root stats (`conversation-thread-v1`), unchanged,
/// when the owner sent them (an older owner does not).
fn with_threads(mut data: Value, owner: &Value) -> Value {
    if let Some(threads) = owner.get("threads").filter(|threads| threads.is_array()) {
        data.set("threads", threads.clone());
    }
    data
}

/// The participant id of an event's public actor (home-core `actorOf`).
fn actor_participant(actor: &Value) -> Option<String> {
    let prefixed = |prefix: &str, id: &str| {
        if id.starts_with(prefix) { id.to_string() } else { format!("{prefix}{id}") }
    };
    if let Some(agent) = actor.get("agent").and_then(Value::as_str) {
        return Some(prefixed("agent_", agent));
    }
    actor.get("user").and_then(Value::as_str).map(|user| prefixed("user_", user))
}

fn upserts<'a>(effects: &'a Value, table: &'a str) -> impl Iterator<Item = &'a Value> + 'a {
    effects
        .get("writes")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(move |write| {
            write.get("table").and_then(Value::as_str) == Some(table)
                && write.get("op").and_then(Value::as_str) == Some("upsert")
        })
        .filter_map(|write| write.get("row"))
}

/// `(rev, change)` of a conversation event frame, in the local owner's
/// `Change` shapes. `None` when the frame carries no effects to map (the
/// daemon then resyncs with a snapshot).
pub(crate) fn conversation_change(frame: &Value) -> Option<(u64, Value)> {
    let op = frame.get("op")?.as_str()?;
    if op.starts_with("conversation.import") {
        return None;
    }
    let effects = frame.get("effects")?;
    let head = effects.get("state").filter(|state| state.is_object())?;
    let rev = head.get("rev").and_then(Value::as_u64)?;
    let change = if let Some(message) = upserts(effects, TABLE_MSG).last() {
        let kind = if op == "message.send" { "message" } else { "message-updated" };
        json!({"kind": kind, "message": message})
    } else if op == "read_cursor.set" {
        let participant = actor_participant(frame.get("actor")?)?;
        let seq = head
            .get("read_cursors")
            .and_then(|cursors| cursors.get(&participant))
            .and_then(Value::as_u64)
            .or_else(|| frame.get("params")?.get("seq")?.as_u64())?;
        json!({"kind": "read-cursor", "participant": participant, "seq": seq})
    } else if op == "invite.delivery.report"
        && let Some(invite) = upserts(effects, TABLE_INV).last()
    {
        json!({"kind": "invite", "conversation": head.get("id"), "invite": public_invite(invite)})
    } else {
        json!({"kind": "conversation", "conversation": summary_from_head(head, None)})
    };
    Some((rev, change))
}

/// The inbox entries an inbox event frame wrote; `None` without effects.
pub(crate) fn inbox_entries(frame: &Value) -> Option<Vec<Value>> {
    let effects = frame.get("effects")?;
    Some(upserts(effects, TABLE_ENTRY).cloned().collect())
}

/// One row of the `appkv:<user>` stream, `{app, key, value, revision,
/// updated_ms}`, under the owner's row key.
#[derive(Debug, Clone, PartialEq)]
pub struct AppKvRow {
    /// The owner's row key: a delete names only this.
    pub row_key: String,
    pub app: String,
    pub key: String,
    pub value: Value,
    pub revision: u64,
    pub updated_ms: u64,
}

/// One committed change of the `appkv:<user>` stream.
#[derive(Debug, Clone, PartialEq)]
pub enum AppKvWrite {
    Upsert(AppKvRow),
    /// The row is gone (a delete removes the row). `revision` is the head
    /// revision the delete committed at (the event's `effects.state`), which
    /// orders it against a local write still waiting for its answer.
    Delete {
        row_key: String,
        revision: Option<u64>,
    },
}

/// A stream row; `None` for a row of another shape (skipped, never fatal).
fn appkv_row(row_key: &str, row: &Value) -> Option<AppKvRow> {
    let text = |name: &str| row.get(name).and_then(Value::as_str).filter(|s| !s.is_empty());
    Some(AppKvRow {
        row_key: row_key.to_string(),
        app: text("app")?.to_string(),
        key: text("key")?.to_string(),
        value: row.get("value").cloned().unwrap_or(Value::Null),
        revision: row.get("revision").and_then(Value::as_u64).unwrap_or(0),
        updated_ms: row.get("updated_ms").and_then(Value::as_u64).unwrap_or(0),
    })
}

/// The rows of an `appkv` snapshot frame (`rows.rows[] = {key, row}`); `None`
/// when the snapshot carries no rows: the replica then keeps what it has.
pub(crate) fn appkv_snapshot_rows(frame: &Value) -> Option<Vec<AppKvRow>> {
    let rows = frame.get("rows")?.get("rows")?.as_array()?;
    Some(
        rows.iter()
            .filter_map(|stored| {
                let key = stored.get("key").and_then(Value::as_str)?;
                appkv_row(key, stored.get("row")?)
            })
            .collect(),
    )
}

/// An `appkv` snapshot's head: `(revision, complete)`. The owner sends only
/// its newest rows (by revision); the head's `apps[*].keys` count every row,
/// so a snapshot with fewer rows than that is a part and `appkv.list` pages
/// the rest. A head whose counts cannot be read (no `apps`, an app without a
/// numeric `keys`) is a part too: a complete snapshot removes absent rows.
pub(crate) fn appkv_snapshot_head(frame: &Value, rows: usize) -> (u64, bool) {
    let state = frame.get("state");
    let revision = state.and_then(|s| s.get("revision")).and_then(Value::as_u64).unwrap_or(0);
    let apps: Option<Vec<&Value>> = match state.and_then(|s| s.get("apps")) {
        Some(Value::Object(apps)) => Some(apps.values().collect()),
        Some(Value::Array(apps)) => Some(apps.iter().collect()),
        _ => None,
    };
    let keys: Option<u64> =
        apps.and_then(|apps| apps.iter().map(|app| app.get("keys")?.as_u64()).sum());
    (revision, keys.is_some_and(|keys| keys <= rows as u64))
}

/// One `appkv.list` page: its rows, the `after_revision` of the next page
/// (`None` on the last) and the head revision the page was read at. A row
/// without its row key has an empty one (the replica derives it).
pub fn appkv_list_page(value: &Value) -> Result<(Vec<AppKvRow>, Option<u64>, u64), CloudError> {
    let rows = value
        .get("rows")
        .and_then(Value::as_array)
        .ok_or_else(|| CloudError::Unavailable("appkv.list without rows".into()))?;
    let rows = rows
        .iter()
        .filter_map(|entry| {
            // `{key, row}` like a snapshot's, or the row itself.
            let row_key = entry.get("row").and(entry.get("key")).and_then(Value::as_str);
            appkv_row(row_key.unwrap_or_default(), entry.get("row").unwrap_or(entry))
        })
        .collect();
    // The last page says so with an explicit null: a page without the field
    // (cut short, malformed) is never read as the last one.
    let next = match value.get("next_after_revision") {
        Some(Value::Null) => None,
        Some(next) => Some(next.as_u64().ok_or_else(|| {
            CloudError::Unavailable("appkv.list with a bad next_after_revision".into())
        })?),
        None => {
            return Err(CloudError::Unavailable("appkv.list without next_after_revision".into()));
        }
    };
    let revision = value.get("revision").and_then(Value::as_u64).unwrap_or(0);
    Ok((rows, next, revision))
}

/// The row writes of an `appkv` event frame, in order; `None` without effects.
pub(crate) fn appkv_writes(frame: &Value) -> Option<Vec<AppKvWrite>> {
    let effects = frame.get("effects")?;
    let writes = effects.get("writes")?.as_array()?;
    let revision = effects.pointer("/state/revision").and_then(Value::as_u64);
    Some(
        writes
            .iter()
            .filter_map(|write| {
                let row_key = write.get("key").and_then(Value::as_str)?;
                match write.get("op").and_then(Value::as_str)? {
                    "upsert" => appkv_row(row_key, write.get("row")?).map(AppKvWrite::Upsert),
                    "delete" => Some(AppKvWrite::Delete { row_key: row_key.to_string(), revision }),
                    _ => None,
                }
            })
            .collect(),
    )
}

/// The `POST /v1/ops` body of one synced storage write: `appkv.set {app, key,
/// value}`, or `appkv.delete {app, key}` without a value.
pub fn appkv_op_body(
    app: &str,
    key: &str,
    value: Option<&Value>,
    idempotency_key: &str,
) -> Result<Value, CloudError> {
    if idempotency_key.is_empty() || idempotency_key.chars().count() > MAX_KEY_CHARS {
        return Err(CloudError::BadRequest(format!(
            "idempotency_key must be 1-{MAX_KEY_CHARS} characters"
        )));
    }
    if app.is_empty() || key.is_empty() {
        return Err(CloudError::BadRequest("app and key must not be empty".into()));
    }
    Ok(match value {
        Some(value) => json!({
            "op": "appkv.set",
            "params": {"app": app, "key": key, "value": value},
            "idempotency_key": idempotency_key,
        }),
        None => json!({
            "op": "appkv.delete",
            "params": {"app": app, "key": key},
            "idempotency_key": idempotency_key,
        }),
    })
}

#[cfg(test)]
mod appkv_tests {
    use super::*;

    #[test]
    fn appkv_frames_and_op_bodies() {
        let snapshot = json!({"t":"snapshot","stream":"appkv:u","seq":3,"rows":{"table":"kv","rows":[
            {"key":"r1","n":null,"row":{"app":"cmux/todo","key":"item:1","value":{"t":"a"},"revision":7,"updated_ms":5}},
            {"key":"r2","n":null,"row":{"app":"","key":"x"}}]}});
        let rows = appkv_snapshot_rows(&snapshot).expect("rows");
        assert_eq!(rows.len(), 1, "a malformed row is skipped");
        assert_eq!((rows[0].row_key.as_str(), rows[0].revision), ("r1", 7));
        assert_eq!(appkv_snapshot_rows(&json!({"t":"snapshot","seq":1})), None);
        let event = json!({"t":"event","effects":{"state":{"revision":4},"writes":[
            {"op":"upsert","table":"kv","key":"r1","row":{"app":"a","key":"k","value":1,"revision":2}},
            {"op":"delete","table":"kv","key":"r9"}]}});
        let writes = appkv_writes(&event).expect("writes");
        assert!(matches!(&writes[0], AppKvWrite::Upsert(row) if row.value == json!(1)));
        assert_eq!(writes[1], AppKvWrite::Delete { row_key: "r9".into(), revision: Some(4) });
        assert_eq!(appkv_writes(&json!({"t":"event"})), None);
        let set = appkv_op_body("a", "k", Some(&json!([1])), "key1").unwrap();
        assert_eq!(
            set,
            json!({"op":"appkv.set","params":{"app":"a","key":"k","value":[1]},"idempotency_key":"key1"})
        );
        let delete = appkv_op_body("a", "k", None, "key2").unwrap();
        assert_eq!(delete["op"], "appkv.delete");
        assert!(appkv_op_body("a", "k", None, "").is_err());
        // The head counts every row: a snapshot with fewer is a part.
        let head = json!({"state":{"revision":12,"apps":{"cmux/todo":{"bytes":9,"keys":2}}}});
        assert_eq!(appkv_snapshot_head(&head, 1), (12, false));
        assert_eq!(appkv_snapshot_head(&head, 2), (12, true));
        // Counts it cannot read never make a part look whole.
        let listed = json!({"state":{"revision":12,"apps":[{"app":"cmux/todo","keys":2}]}});
        assert_eq!(appkv_snapshot_head(&listed, 1), (12, false));
        assert_eq!(appkv_snapshot_head(&listed, 2), (12, true));
        for state in [json!({"revision":12}), json!({"revision":12,"apps":{"a":{"bytes":1}}})] {
            assert_eq!(appkv_snapshot_head(&json!({ "state": state }), 1), (12, false));
        }
        let empty = json!({"state":{"revision":0,"apps":{}}});
        assert_eq!(appkv_snapshot_head(&empty, 0), (0, true));
        let page = json!({"rows":[{"app":"a","key":"k","value":1,"revision":3}],
                          "next_after_revision":3,"revision":12});
        let (rows, next, revision) = appkv_list_page(&page).unwrap();
        assert_eq!((rows[0].row_key.as_str(), next, revision), ("", Some(3), 12));
        assert!(appkv_list_page(&json!({})).is_err());
        let last = json!({"rows":[],"next_after_revision":null,"revision":12});
        assert_eq!(appkv_list_page(&last).unwrap().1, None);
        // A page that does not name its next cursor is not the last one.
        assert!(appkv_list_page(&json!({"rows":[],"revision":12})).is_err());
        assert!(appkv_list_page(&json!({"rows":[],"next_after_revision":"3"})).is_err());
    }
}

#[cfg(test)]
#[path = "contract_chief_replies_tests.rs"]
mod chief_replies_tests;
