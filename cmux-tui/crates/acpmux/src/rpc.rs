//! Minimal JSON-RPC 2.0 framing over newline-delimited JSON.
//!
//! acpmux keeps every message as a `serde_json::Value` so that unknown
//! methods, `_meta` blocks, and vendor extensions pass through untouched.

use crate::no_panic::JsonExt;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// A [`Message`] borrowed for serializing ([`Message::to_line`]): its keys in the sorted order
/// `to_value().to_string()` writes.
#[derive(Serialize)]
struct Line<'a> {
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<ErrorLine<'a>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    id: Option<&'a Value>,
    jsonrpc: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    method: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    params: Option<&'a Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    result: Option<&'a Value>,
}

/// [`RpcError`] with its keys sorted, as `to_value` writes it.
#[derive(Serialize)]
struct ErrorLine<'a> {
    code: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    data: Option<&'a Value>,
    message: &'a str,
}

/// `value`'s line (with its newline) when it is at most `cap` bytes, Ok(None) past it having
/// written no more than `cap` bytes, Err when it does not serialize.
fn serialized_within<T: Serialize + ?Sized>(value: &T, cap: usize) -> Result<Option<String>, ()> {
    /// A writer that refuses the write that would take it past `cap`.
    struct Capped {
        buf: Vec<u8>,
        cap: usize,
    }
    impl std::io::Write for Capped {
        fn write(&mut self, data: &[u8]) -> std::io::Result<usize> {
            if self.buf.len().saturating_add(data.len()) > self.cap {
                return Err(std::io::Error::other("past the cap"));
            }
            self.buf.extend_from_slice(data);
            Ok(data.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }
    // One byte of the cap is the newline.
    let mut out = Capped { buf: Vec::new(), cap: cap.saturating_sub(1) };
    match serde_json::to_writer(&mut out, value) {
        Ok(()) => {
            out.buf.push(b'\n');
            // serde_json writes UTF-8 only; a failure here would be a serde_json bug.
            Ok(String::from_utf8(out.buf).ok())
        }
        Err(error) if error.is_io() => Ok(None),
        Err(_) => Err(()),
    }
}

/// A notification's line from params borrowed in any form that serializes as their `Value`
/// would (its keys sorted): the bytes `Message::notification(method, params).to_line()` writes,
/// with no `Value` built or copied for it. None past [`MAX_MESSAGE_BYTES`] (having written no
/// more than that) or when it does not serialize: the caller sends the `Message`, whose
/// [`Message::bounded_line_replying`] reports it. The size watch is the sender's to tell.
pub fn notification_line_within<P: Serialize + ?Sized>(method: &str, params: &P) -> Option<String> {
    #[derive(Serialize)]
    struct NotificationLine<'a, P: ?Sized> {
        jsonrpc: &'static str,
        method: &'a str,
        params: &'a P,
    }
    serialized_within(&NotificationLine { jsonrpc: "2.0", method, params }, MAX_MESSAGE_BYTES)
        .ok()
        .flatten()
}

/// An object's params with one key set, serialized as `params.set(key, value)` would leave them
/// (a map's keys sorted): a connection's own field (`prev`, its stream cursor) on params every
/// connection shares, written in place instead of copying the whole tree to set it.
pub struct WithKey<'a> {
    pub params: &'a serde_json::Map<String, Value>,
    pub key: &'a str,
    pub value: &'a Value,
}

impl Serialize for WithKey<'_> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use serde::ser::SerializeMap;
        let replaced = self.params.contains_key(self.key);
        let len = self.params.len() + usize::from(!replaced);
        let mut map = serializer.serialize_map(Some(len))?;
        let mut pending = true;
        for (k, v) in self.params {
            if pending && k.as_str() >= self.key {
                map.serialize_entry(self.key, self.value)?;
                pending = false;
                if k == self.key {
                    continue;
                }
            }
            map.serialize_entry(k, v)?;
        }
        if pending {
            map.serialize_entry(self.key, self.value)?;
        }
        map.end()
    }
}

/// A request id. ACP peers use integers or strings.
pub type Id = Value;

#[derive(Debug, Clone, PartialEq)]
pub enum Message {
    Request { id: Id, method: String, params: Option<Value> },
    Notification { method: String, params: Option<Value> },
    Response { id: Id, result: Option<Value>, error: Option<RpcError> },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RpcError {
    pub code: i64,
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data: Option<Value>,
}

/// `data.reason` of [`RpcError::no_peer`].
pub const NO_PEER: &str = "no_peer";

/// A temporary refusal. The reason in `data` identifies the resource.
pub(crate) const BUSY_CODE: i64 = -32031;

impl RpcError {
    pub fn new(code: i64, message: impl Into<String>) -> Self {
        Self { code, message: message.into(), data: None }
    }
    pub fn with_data(mut self, data: Value) -> Self {
        self.data = Some(data);
        self
    }
    pub fn invalid_params(message: impl Into<String>) -> Self {
        Self::new(-32602, message)
    }
    pub fn method_not_found(method: &str) -> Self {
        Self::new(-32601, format!("Method not found: {method}"))
    }
    pub fn internal(message: impl Into<String>) -> Self {
        Self::new(-32603, message)
    }
    pub fn not_found(message: impl Into<String>) -> Self {
        Self::new(-32002, message)
    }
    /// A request for a machine `name` that names no peer of this daemon. `data.reason` is
    /// [`NO_PEER`] and `data.peer` the name, so a client tells it from a peer that is only down
    /// (`cli/new_relay.rs`).
    pub fn no_peer(name: &str) -> Self {
        Self::not_found(format!("no peer {name:?}"))
            .with_data(serde_json::json!({"reason": NO_PEER, "peer": name}))
    }
    /// A request whose handler waited on an agent past its deadline
    /// (cx-m5up). `data.reason` is `deadline_exceeded`, `data.wait` names
    /// the wait, and the request may be retried.
    pub fn deadline_exceeded(wait: &str, timeout: std::time::Duration) -> Self {
        Self::new(-32000, format!("{wait} did not finish within {timeout:?}")).with_data(
            serde_json::json!({
                "reason": "deadline_exceeded",
                "wait": wait,
                "timeoutMs": u64::try_from(timeout.as_millis()).unwrap_or(u64::MAX),
                "retryable": true,
            }),
        )
    }
}

/// The most one JSON-RPC message takes on any acpmux transport. The app accepts 32 MiB frames and
/// the daemon accepts 64 MiB WebSocket frames, so 31 MiB leaves room for the envelope and a peer
/// relay's metadata without falling back to a connection-reset failure.
pub const MAX_MESSAGE_BYTES: usize = 31 << 20;

/// How long a request waits for the answer of a daemon, host or helper that took it (it is
/// connected, so alive): long enough that a busy machine's slow answer still arrives. A dead one
/// ends the wait sooner, on its closed connection.
pub const ANSWER_WAIT: std::time::Duration = std::time::Duration::from_secs(30);

/// The size a message past [`MAX_MESSAGE_BYTES`] is counted at when it was not serialized whole
/// ([`Message::line_within`]): one byte past the cap.
pub const OVER_CAP: usize = MAX_MESSAGE_BYTES + 1;

/// The most one reply line on a client path takes: a session list, a process list or any page a
/// client reads in a loop goes in pages of at most this many bytes, each with the cursor of the
/// rest. A connection sends its replies in order, so every small reply behind a large one (a
/// prompt's acknowledgement) waits for it to be written and parsed: a 31 MB watch list near the
/// frame cap made a prompt acpmux took in milliseconds read "Not sent yet" (2026-11-11). The
/// detector is `server/reply_size_tests.rs`.
pub const REPLY_PAGE_BYTES: usize = 1 << 20;

impl RpcError {
    /// A message past [`MAX_MESSAGE_BYTES`], not serialized whole to learn its size
    /// ([`Message::line_within`]).
    pub fn too_large_past_cap() -> Self {
        Self::new(
            -32000,
            format!("message too large to send: more than the limit of {MAX_MESSAGE_BYTES} bytes"),
        )
        // `bytes`: at least this many (readers that size the refused reply read it).
        .with_data(json!({"reason": "message.too_large", "bytes": OVER_CAP, "atLeast": true,
            "limit": MAX_MESSAGE_BYTES}))
    }

    /// A message over [`MAX_MESSAGE_BYTES`]: it fails alone, the connection stays.
    pub fn too_large(bytes: usize) -> Self {
        Self::new(
            -32000,
            format!("message too large to send: {bytes} bytes, the limit is {MAX_MESSAGE_BYTES}"),
        )
        .with_data(
            json!({"reason": "message.too_large", "bytes": bytes, "limit": MAX_MESSAGE_BYTES}),
        )
    }
}

impl std::fmt::Display for RpcError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{} (code {})", self.message, self.code)
    }
}

impl std::error::Error for RpcError {}

impl Message {
    pub fn parse(line: &str) -> Result<Self, RpcError> {
        let value: Value = serde_json::from_str(line)
            .map_err(|e| RpcError::new(-32700, format!("Parse error: {e}")))?;
        Self::from_value(value)
    }

    /// Moves the fields out of `value`: no part of it is copied (perf100: the copy of
    /// each streamed delta's params ran on every message, in the host and the daemon).
    pub fn from_value(value: Value) -> Result<Self, RpcError> {
        let Value::Object(mut obj) = value else {
            return Err(RpcError::new(-32600, "Invalid request: not an object"));
        };
        let method = match obj.remove("method") {
            Some(Value::String(m)) => Some(m),
            _ => None,
        };
        let id = obj.remove("id").filter(|v| !v.is_null());
        match (method, id) {
            (Some(method), Some(id)) => {
                Ok(Message::Request { id, method, params: obj.remove("params") })
            }
            (Some(method), None) => {
                Ok(Message::Notification { method, params: obj.remove("params") })
            }
            (None, Some(id)) => {
                let error = match obj.remove("error") {
                    Some(e) if !e.is_null() => Some(
                        serde_json::from_value::<RpcError>(e.clone())
                            .unwrap_or_else(|_| RpcError::internal(e.to_string())),
                    ),
                    _ => None,
                };
                Ok(Message::Response { id, result: obj.remove("result"), error })
            }
            (None, None) => Err(RpcError::new(-32600, "Invalid request: no method or id")),
        }
    }

    /// `to_value`, moving the params and result instead of copying them.
    pub fn into_value(self) -> Value {
        let mut obj = serde_json::Map::new();
        obj.insert("jsonrpc".into(), Value::from("2.0"));
        match self {
            Message::Request { id, method, params } => {
                obj.insert("id".into(), id);
                obj.insert("method".into(), Value::String(method));
                if let Some(p) = params {
                    obj.insert("params".into(), p);
                }
            }
            Message::Notification { method, params } => {
                obj.insert("method".into(), Value::String(method));
                if let Some(p) = params {
                    obj.insert("params".into(), p);
                }
            }
            Message::Response { id, result, error } => {
                obj.insert("id".into(), id);
                match error {
                    Some(e) => {
                        obj.insert("error".into(), json!(e));
                    }
                    None => {
                        obj.insert("result".into(), result.unwrap_or(Value::Null));
                    }
                }
            }
        }
        Value::Object(obj)
    }

    pub fn to_value(&self) -> Value {
        match self {
            Message::Request { id, method, params } => {
                let mut v = json!({"jsonrpc": "2.0", "id": id, "method": method});
                if let Some(p) = params {
                    v.set("params", p.clone());
                }
                v
            }
            Message::Notification { method, params } => {
                let mut v = json!({"jsonrpc": "2.0", "method": method});
                if let Some(p) = params {
                    v.set("params", p.clone());
                }
                v
            }
            Message::Response { id, result, error } => match error {
                Some(e) => json!({"jsonrpc": "2.0", "id": id, "error": e}),
                None => {
                    json!({"jsonrpc": "2.0", "id": id, "result": result.clone().unwrap_or(Value::Null)})
                }
            },
        }
    }

    /// The message as one JSON line, serialized from the borrowed fields (`to_value`
    /// copied every param first; each client got one copy per streamed update).
    /// The fields are in the sorted key order `to_value().to_string()` writes, so
    /// the bytes are the same as before: `server/list_reply.rs` writes reply lines
    /// itself and relies on that.
    pub fn to_line(&self) -> String {
        let mut s =
            serde_json::to_string(&self.line()).unwrap_or_else(|_| self.to_value().to_string());
        s.push('\n');
        s
    }

    /// [`Self::to_line`] when the line is at most `cap` bytes; else None, having written no more
    /// than `cap` bytes of it: a message too large to send is never serialized whole (a 34 MB
    /// `_acpmux/process/list` reply was, only to be refused, 2026-11-11).
    pub fn line_within(&self, cap: usize) -> Option<String> {
        match serialized_within(&self.line(), cap) {
            Ok(line) => line,
            // Not an I/O error: the borrowed form failed to serialize; the value's form decides.
            Err(()) => Some(self.to_line()).filter(|line| line.len() <= cap),
        }
    }

    /// The borrowed form [`Self::to_line`] and [`Self::line_within`] serialize.
    fn line(&self) -> Line<'_> {
        static NULL: Value = Value::Null;
        match self {
            Message::Request { id, method, params } => Line {
                jsonrpc: "2.0",
                id: Some(id),
                method: Some(method),
                params: params.as_ref(),
                result: None,
                error: None,
            },
            Message::Notification { method, params } => Line {
                jsonrpc: "2.0",
                id: None,
                method: Some(method),
                params: params.as_ref(),
                result: None,
                error: None,
            },
            Message::Response { id, result, error } => Line {
                jsonrpc: "2.0",
                id: Some(id),
                method: None,
                params: None,
                result: if error.is_some() { None } else { Some(result.as_ref().unwrap_or(&NULL)) },
                error: error.as_ref().map(|error| ErrorLine {
                    code: error.code,
                    data: error.data.as_ref(),
                    message: &error.message,
                }),
            },
        }
    }

    /// The line to send when it fits in [`MAX_MESSAGE_BYTES`]. A reply that does not is sent as
    /// the error reply for its id instead; a request or notification that does not is `Err`, with
    /// its size, for its sender to fail alone. A line near the cap or over it is counted and
    /// warned of (`wire_size.rs`).
    pub fn bounded_line(&self) -> Result<String, usize> {
        self.bounded_line_replying(None)
    }

    /// [`Self::bounded_line`] for a reply whose request's method the sender knows: the size
    /// watch names it (`reply to <method>`).
    /// The line is serialized only up to the cap ([`Self::line_within`]): one past it is refused
    /// as [`OVER_CAP`] bytes, never written whole first.
    pub fn bounded_line_replying(&self, reply_to: Option<&str>) -> Result<String, usize> {
        let what = crate::wire_size::What::of(self, reply_to);
        if let Some(line) = self.line_within(MAX_MESSAGE_BYTES) {
            crate::wire_size::observe(what, line.len());
            return Ok(line);
        }
        crate::wire_size::observe(what, OVER_CAP);
        match self {
            Message::Response { id, .. } => {
                Ok(Message::err(id.clone(), RpcError::too_large_past_cap()).to_line())
            }
            _ => Err(OVER_CAP),
        }
    }

    pub fn request(id: impl Into<Id>, method: &str, params: Value) -> Self {
        Message::Request { id: id.into(), method: method.to_owned(), params: Some(params) }
    }

    pub fn notification(method: &str, params: Value) -> Self {
        Message::Notification { method: method.to_owned(), params: Some(params) }
    }

    pub fn ok(id: Id, result: Value) -> Self {
        Message::Response { id, result: Some(result), error: None }
    }

    pub fn err(id: Id, error: RpcError) -> Self {
        Message::Response { id, result: None, error: Some(error) }
    }

    pub fn method(&self) -> Option<&str> {
        match self {
            Message::Request { method, .. } | Message::Notification { method, .. } => Some(method),
            Message::Response { .. } => None,
        }
    }

    pub fn params(&self) -> Option<&Value> {
        match self {
            Message::Request { params, .. } | Message::Notification { params, .. } => {
                params.as_ref()
            }
            Message::Response { .. } => None,
        }
    }
}

/// ACP method names used by acpmux. Kept as constants so the wire is explicit.
/// `_acpmux/status` with this `true` answers only the listing's counts and peers
/// (`Hub::list_counts`); a daemon before it ignores it and sends the full status.
pub const LIST_COUNTS: &str = "listCounts";

pub mod method {
    pub const INITIALIZE: &str = "initialize";
    pub const AUTHENTICATE: &str = "authenticate";
    pub const SESSION_NEW: &str = "session/new";
    pub const SESSION_LOAD: &str = "session/load";
    pub const SESSION_RESUME: &str = "session/resume";
    pub const SESSION_LIST: &str = "session/list";
    pub const SESSION_FORK: &str = "session/fork";
    pub const SESSION_CLOSE: &str = "session/close";
    pub const SESSION_DELETE: &str = "session/delete";
    pub const SESSION_PROMPT: &str = "session/prompt";
    pub const SESSION_CANCEL: &str = "session/cancel";
    /// Each named session's dot glyph, a pure function of its id (`server/requests/signature.rs`):
    /// `{sessionIds}` (at most 512) to `{signatures: {<id>: Glyph}}`.
    pub const SESSION_SIGNATURE: &str = "session/signature";
    /// Dedicated, scoped Cloud trigger chat operations. These never fall
    /// through to the ordinary session/new, session/prompt or info paths.
    pub const TRIGGER_CHAT_ENSURE: &str = "trigger/chat.ensure";
    pub const TRIGGER_CHAT_SEND: &str = "trigger/chat.send";
    pub const TRIGGER_CHAT_STATUS: &str = "trigger/chat.status";
    pub const SESSION_SET_MODE: &str = "session/set_mode";
    pub const SESSION_SET_MODEL: &str = "session/set_model";
    pub const SESSION_SET_CONFIG_OPTION: &str = "session/set_config_option";
    /// Turn one of a chat's tools on or off (`hub/tools.rs`): `{sessionId,
    /// id, enabled}`.
    pub const MUX_SET_TOOLS: &str = "_acpmux/set_tools";
    /// Replace the folders a chat sees beside its own (`hub/additional_dirs.rs`):
    /// `{sessionId, additionalDirectories}`; its agent restarts on them.
    pub const MUX_SET_DIRECTORIES: &str = "_acpmux/set_directories";
    /// Make a new project folder with an empty git repository for a chat to start in
    /// (`server/project_new.rs`): `{name}` -> `{cwd, name, git}`.
    pub const MUX_PROJECT_NEW: &str = "_acpmux/project_new";
    /// Where a new chat whose Where menu says Auto runs (`server/place.rs`,
    /// `cmux_host_budget::place::decide`): `{where?, targets: [{place, headroom}]}` ->
    /// `{placement, reason, why, targets}`.
    pub const MUX_PLACE_CHAT: &str = "_acpmux/place_chat";
    /// Reconnect one of a Claude Code chat's MCP servers (`hub/tools.rs`):
    /// `{sessionId, server}`.
    pub const MUX_MCP_RECONNECT: &str = "_acpmux/mcp/reconnect";
    pub const SESSION_UPDATE: &str = "session/update";
    pub const SESSION_REQUEST_PERMISSION: &str = "session/request_permission";
    pub const CANCEL_REQUEST: &str = "$/cancel_request";
    /// Which of this connection's requests the daemon still runs, and which it answered lately
    /// (`server/in_flight.rs` `states`): `{}` -> `{running: [id], answered: [id]}`. A client's
    /// proof, per request, that a slow answer is still being worked on (webviews `direct.ts`
    /// `checkRequests`). Answered in order with the connection's requests, never queued for a slot.
    pub const MUX_REQUEST_STATE: &str = "_acpmux/request_state";

    // acpmux extension namespace. Everything a plain ACP client does not need.
    pub const MUX_STATUS: &str = "_acpmux/status";
    /// The live perf commentator (`perf_watch.rs`): `{op: on|off|status|read|snapshot|report|
    /// budgets}`, and the always-on frame tally (`frame_tally.rs`): `{op: frames|tally}`; local app
    /// and unix socket only.
    pub const MUX_PERF: &str = "_acpmux/perf";
    /// Each caller's requests and bytes over a recent window (`caller_stats.rs`):
    /// `{sinceSecs?, top?}`; local app and unix socket only.
    pub const MUX_CALLERS: &str = "_acpmux/callers";
    /// The felt-latency histograms (`cmux-felt`, the net graph): p50/p90/p99, count and max of what
    /// a person feels, over the last minute and since start. No params; numbers and names only;
    /// local app and unix socket only.
    pub const MUX_FELT_SNAPSHOT: &str = "_acpmux/felt_snapshot";
    /// One-request v2 upgrade. The JSON-RPC reply is the last v1 message; the
    /// transport hands the same stream to the framed v2 connection afterward.
    pub const MUX_V2: &str = "_acpmux/v2";
    /// The unix socket's first line that turns the connection into a pipe to a machine's cmux-tui
    /// remote daemon over the hub carrier (`cmux_tui_service.rs`); the reply is the last line.
    pub const MUX_REMOTE_PIPE: &str = "_acpmux/remote.pipe";
    pub const MUX_SESSIONS: &str = "_acpmux/sessions";
    /// Every listed chat's `usageStats` by its list id, and nothing else, kept by list position
    /// (`hub/usage_answer.rs`): Session Info's Usage.
    pub const MUX_USAGE: &str = "_acpmux/usage";
    /// The asking-mode table and the remote guard's lists, for the native
    /// relay; unix socket only.
    pub const MUX_WEB_MODES: &str = "_acpmux/web_modes";
    /// A new dashboard token, served at once (`hub/web_token.rs`); unix
    /// socket only.
    pub const MUX_WEB_TOKEN_ROTATE: &str = "_acpmux/web_token_rotate";
    pub const MUX_HARNESSES: &str = "_acpmux/harnesses";
    /// Reload catalog configuration without touching existing sessions.
    pub const MUX_RELOAD_CONFIG: &str = "_acpmux/reload_config";
    pub const MUX_DEFAULTS: &str = "_acpmux/defaults";
    /// Client-side only: the reader puts this on the notification stream
    /// when the daemon closes the socket, so stream consumers notice.
    pub const MUX_DISCONNECTED: &str = "_acpmux/disconnected";
    pub const MUX_PRESETS: &str = "_acpmux/presets";
    /// Read or update the effective prompt context for a session.
    pub const MUX_CONTEXT: &str = "_acpmux/context";
    /// Persist a cmux-added context override for the user or current project.
    pub const MUX_CONTEXT_OVERRIDE: &str = "_acpmux/context_override";
    pub const MUX_ATTACH: &str = "_acpmux/attach";
    pub const MUX_VIEW: &str = "_acpmux/view";
    pub const MUX_MARK_UNREAD: &str = "_acpmux/markUnread";
    /// The person marks a chat read without showing it (`hub/seen.rs`, cmux's `chat.mark_read`).
    pub const MUX_MARK_READ: &str = "_acpmux/markRead";
    /// The person saw a chat through a log seq (`hub/seen.rs` `read_through`): moves their seen
    /// cursor forward only.
    pub const MUX_SEEN: &str = "_acpmux/seen";
    /// The person pins or unpins a chat (`hub/synced.rs`): one synced `pin/<id>` edit.
    pub const MUX_PIN: &str = "_acpmux/pin";
    /// A person in an attached chat starts or stops typing (`hub/presence.rs`).
    pub const MUX_TYPING: &str = "_acpmux/typing";
    /// The owner's Live on or off (`hub/presence.rs`, RFD 0141 phase 1).
    pub const MUX_LIVE: &str = "_acpmux/live";
    /// Everyone Live on this daemon, as `cmux-presence` records.
    pub const MUX_LIVE_LIST: &str = "_acpmux/live_list";
    /// Who has a chat open and who types in it, to its attached connections.
    pub const MUX_PRESENCE: &str = "_acpmux/presence";
    /// The rooms (chats, workspaces) a client shows now; replaces its set (`hub/presence.rs`,
    /// RFD 0141 phase 2).
    pub const MUX_ROOMS: &str = "_acpmux/rooms";
    /// One watched room's snapshot or change, as `cmux-presence` records and deltas.
    pub const MUX_ROOM: &str = "_acpmux/room";
    /// Whom the caller follows, or nobody; rides its rooms' records (RFD 0141 phase 3).
    pub const MUX_FOLLOW: &str = "_acpmux/follow";
    /// A client's heartbeat for its person on one device (`hub/here.rs`).
    pub const MUX_HERE_BEAT: &str = "_acpmux/here/beat";
    /// Every person and agent on this machine now, across devices (`hub/here.rs`).
    pub const MUX_HERE: &str = "_acpmux/here";
    /// The chat titles, read marks, pins and drafts a replica lacks since its version vector
    /// (`hub/synced.rs`).
    pub const MUX_SYNC_PULL: &str = "_acpmux/sync/pull";
    /// Another replica's title, read-mark, pin and draft edits, merged here (`hub/synced.rs`).
    pub const MUX_SYNC_PUSH: &str = "_acpmux/sync/push";
    pub const MUX_DETACH: &str = "_acpmux/detach";
    pub const MUX_WATCH: &str = "_acpmux/watch";
    pub const MUX_RENAME: &str = "_acpmux/rename";
    /// `acpmux succeed OLD...`: a session takes over sessions that died or moved; a message to
    /// one of them reaches it (`hub/successors.rs`).
    pub const MUX_SUCCEED: &str = "_acpmux/succeed";
    /// `acpmux role claim|release|ls`: role addresses (`goal:SLUG`, `area:NAME`, `topic:NAME`)
    /// a session answers to (`hub/successors.rs`).
    pub const MUX_ROLE: &str = "_acpmux/role";
    /// `acpmux register NAME`: the session the caller's shell runs in takes a stable name
    /// (`hub/register.rs`). Local unix socket only.
    pub const MUX_REGISTER: &str = "_acpmux/register";
    /// A Claude Code session's own MCP server polls for the deliveries into that session's inbox
    /// and writes them itself (`claude_inbox_relay.rs`). Local unix socket only.
    pub const MUX_INBOX_RELAY: &str = "_acpmux/inbox_relay";
    pub const MUX_KILL: &str = "_acpmux/kill";
    /// Hibernate an idle session now: its harness exits, its conversation stays resumable
    /// (`hub/pause.rs`): `{sessionId}`.
    pub const MUX_PAUSE: &str = "_acpmux/pause";
    /// Start a hibernated session's agent now, on its conversation (`hub/pause.rs`):
    /// `{sessionId}`.
    pub const MUX_WAKE: &str = "_acpmux/wake";
    /// Hold or release a chat (`hub/session_hold.rs`).
    pub const MUX_SESSION_HOLD: &str = "_acpmux/session_hold";
    /// Set or read the fleet hold (`hub/session_hold.rs`).
    pub const MUX_FLEET_HOLD: &str = "_acpmux/fleet_hold";
    pub const MUX_KEEP: &str = "_acpmux/keep";
    pub const MUX_WATCH_TAKE_OVER: &str = "_acpmux/watch_take_over";
    /// A chat hands its Claude Code or Codex conversation to a terminal: once idle, its harness
    /// stops and it watches its own transcript (`hub/release_to_watch.rs`): `{sessionId}`.
    pub const MUX_RELEASE_TO_WATCH: &str = "_acpmux/release_to_watch";
    /// Stop one of a session's background subagents (a Claude background
    /// agent or workflow): `{sessionId, subagentSessionId}`.
    pub const MUX_SUBAGENT_STOP: &str = "_acpmux/subagent_stop";
    /// One of a session's subagents' transcripts, a page at a time, from the
    /// files Claude Code writes (a workflow agent's, a background agent's):
    /// `{sessionId, runId?, agentId, before?, after?, limit?}`
    /// (`claude_stdio/agent_transcript.rs`).
    pub const MUX_SUBAGENT_TRANSCRIPT: &str = "_acpmux/subagent_transcript";
    /// Every running subagent of a session and its latest ended ones, from the hub's subagent
    /// tree, whatever a client's page of the chat holds: `{sessionId, ended?}` →
    /// `{running, ended, endedOmitted, seen}` (`hub/subagent_list.rs`).
    pub const MUX_SUBAGENT_LIST: &str = "_acpmux/subagents";
    /// A chat's older turns, read from its Claude Code transcript a page at a time:
    /// `{sessionId, before}` → `{events, before, turns, read}`, `before` a `native_history`
    /// cursor (`hub/native_history.rs`).
    pub const MUX_NATIVE_HISTORY: &str = "_acpmux/native_history";
    /// Every Claude workflow of this daemon's chats: `{includeEnded?}` →
    /// `{workflows}` (`hub/workflow_index.rs`).
    pub const MUX_WORKFLOWS: &str = "_acpmux/workflows";
    /// The app pane's reply in place, checked and signed (`server/app_reply.rs`).
    pub const MUX_APP_REPLY: &str = "_acpmux/app_reply";
    pub const MUX_QUEUE_REMOVE: &str = "_acpmux/queue_remove";
    pub const MUX_QUEUE_EDIT: &str = "_acpmux/queue_edit";
    /// The owner lets a person's prompt that waits for them run, `{sessionId, promptId}`
    /// (`hub/queue_approve.rs`): `{sessionId, promptId, turnId, revision, approved}`.
    pub const MUX_QUEUE_APPROVE: &str = "_acpmux/queue_approve";
    /// The owner drops a person's prompt that waits for them, `{sessionId, promptId}`: its
    /// `session/prompt` answers `queue.declined`. `{sessionId, promptId, declined}`.
    pub const MUX_QUEUE_DECLINE: &str = "_acpmux/queue_decline";
    /// One queued prompt's whole text and blocks, `{sessionId, promptId}` →
    /// `{sessionId, promptId, turnId, text, prompt, fromAgent, fromSessionId, fromHarness}`
    /// (`hub/queue_text.rs`); the queue list carries a 200-character preview only.
    pub const MUX_QUEUE_TEXT: &str = "_acpmux/queue_text";
    /// One page of a chat's transcript rows, folded in the daemon (`rows/`),
    /// `{sessionId, afterSeq | beforeSeq, maxBytes, follow}` → `{rows, hasMore, version, count,
    /// lastSeq, cut}`. `follow` (on an attached chat) sends the rows' later changes as
    /// `_acpmux/rows_patch`.
    pub const MUX_ROWS: &str = "_acpmux/rows";
    /// The owner reads a queued prompt whole before answering it, `{sessionId, promptId}`
    /// (`hub/queue_approve.rs`): `{promptId, turnId, revision, text, prompt, inlineParts, author,
    /// provenance, awaitingOwner}`.
    pub const MUX_QUEUE_GET: &str = "_acpmux/queue_get";
    /// To the agent adapter, `{sessionId}`: stop the agent's current step so it reads the steers
    /// that wait for it, and keep the turn (Send now on a steer, `hub/queue_edit.rs`). Answers
    /// `{interrupted}`, false when no steer waits; an agent without it answers an error.
    pub const MUX_STEP_NOW: &str = "_acpmux/step_now";
    /// To the agent adapter, `{sessionId, promptId}`: take back that prompt's steer while the
    /// agent has not read it (the X on a waiting steer, `hub/queue_edit.rs` `withdraw`). Answers
    /// `{withdrawn}`, false once it was read; an agent without it answers an error.
    pub const MUX_STEER_WITHDRAW: &str = "_acpmux/steer_withdraw";
    /// An agent message's sender takes it back (`hub/withdraw.rs`).
    pub const MUX_PROMPT_WITHDRAW: &str = "_acpmux/prompt_withdraw";
    /// `acpmux session inbox NAME --digest`: the agent messages waiting go in as one digest
    /// (`hub/inbox_digest.rs`).
    pub const MUX_INBOX_DIGEST: &str = "_acpmux/inbox_digest";
    /// `acpmux send --no-wait`: queue a prompt for this daemon to deliver (`hub/outbox.rs`).
    pub const MUX_SEND_QUEUE: &str = "_acpmux/send_queue";
    pub const MUX_SEND_STATUS: &str = "_acpmux/send_status";
    /// A peer daemon's one-hop send to a host this daemon peers (`server/send_hop.rs`).
    pub const MUX_SEND_HOP: &str = "_acpmux/send_hop";
    /// Local socket: enqueue or read a mesh lifecycle control receipt.
    pub const MUX_MESH_CONTROL: &str = "_acpmux/mesh_control";
    /// Resume agent message pairs the runaway guard paused (`hub/agent_pairs.rs`).
    pub const MUX_AGENT_PAIR_RESUME: &str = "_acpmux/agent_pair_resume";
    /// The person takes a managed chat over, or hands it back (`hub/agent_hold.rs`).
    pub const MUX_AGENT_HOLD: &str = "_acpmux/agent_hold";
    /// Retry a chat's failed last turn now (`hub/auto_resume/retry_turn.rs`).
    pub const MUX_RETRY: &str = "_acpmux/retry";
    /// What this daemon knows of a chat's sign-in (`hub/session_auth.rs`).
    pub const MUX_SESSION_AUTH: &str = "_acpmux/session/auth";
    pub const MUX_CONTROLS: &str = "_acpmux/controls";
    pub const MUX_CONTROL: &str = "_acpmux/control";
    pub const MUX_INFO: &str = "_acpmux/info";
    /// The safe machine/workspace capability snapshot for the calling agent.
    pub const MUX_MACHINE_INFO: &str = "_acpmux/machine_info";
    /// Sign a daemon-owned proof for the currently live turn.
    pub const MUX_TURN_ATTESTATION: &str = "_acpmux/turn_attestation";
    /// Metadata-only paths for a session's config and state files; local Unix socket only.
    pub const MUX_SESSION_FILES: &str = "_acpmux/session_files";
    pub const MUX_EVENTS: &str = "_acpmux/events";
    /// One GitHub action for an agent on a machine the person added, run by the Mac that lends it
    /// its `gh` login; never a credential (`github_broker.rs`).
    pub const MUX_GITHUB_ACTION: &str = "_acpmux/github_action";
    /// The app lends this daemon its cmux sign-in for GitHub App tokens, or takes it back
    /// (`github_app_token.rs`); the unix socket only.
    pub const MUX_GITHUB_APP_LEASE: &str = "_acpmux/github_app_lease";
    /// The app's own GitHub calls (its PR page, checks, merge, re-run, chip, Create PR), with a
    /// minted App token or the person's `gh` (`github_rest_op.rs`); the person over the unix
    /// socket only.
    pub const MUX_GITHUB_REST: &str = "_acpmux/github_rest";
    /// Durable inter-session mailbox: send, page/wait, and recipient-only ack.
    pub const MUX_MAIL_SEND: &str = "_acpmux/mail/send";
    pub const MUX_MAIL_READ: &str = "_acpmux/mail/read";
    pub const MUX_MAIL_WAIT: &str = "_acpmux/mail/wait";
    pub const MUX_MAIL_ACK: &str = "_acpmux/mail/ack";
    /// Team-scoped relay messaging (on wherever a hub is configured): send and inspect durable inbox entries.
    pub const MUX_TEAM_SEND: &str = "_acpmux/team/send";
    pub const MUX_TEAM_INBOX: &str = "_acpmux/team/inbox";
    pub const MUX_TEAM_READ: &str = "_acpmux/team/read";
    pub const MUX_TEAM_ACK: &str = "_acpmux/team/ack";
    /// Open, list and close a listen on another member's agent address, and read what it receives.
    pub const MUX_TEAM_LISTEN: &str = "_acpmux/team/listen";
    /// RFD 0170 phase 1 views of the team directory (`server/team_directory.rs`): the navigator,
    /// the recipient picker and a session's Session Info, each for the calling principal.
    pub const MUX_TEAM_NAVIGATOR: &str = "_acpmux/team/navigator";
    pub const MUX_TEAM_PICK: &str = "_acpmux/team/pick";
    pub const MUX_TEAM_SESSION_INFO: &str = "_acpmux/team/session_info";
    /// RFD 0170 phase 4 (`server/team_settings.rs`): the calling principal's customization page,
    /// a person's write of their own or (as an admin) the team's choices, and `Open in cmux`.
    pub const MUX_TEAM_CUSTOMIZATION: &str = "_acpmux/team/customization";
    pub const MUX_TEAM_CUSTOMIZE: &str = "_acpmux/team/customize";
    pub const MUX_TEAM_HANDOFF: &str = "_acpmux/team/handoff";
    /// An image a session's prompt sent, by its id (`hub/prompt_images.rs`).
    pub const MUX_ATTACHMENT: &str = "_acpmux/attachment";
    /// A turn's before and after picture of the chat's page (`hub/turn_shots.rs`).
    pub const MUX_TURN_SHOTS: &str = "_acpmux/turn_shots";
    /// A turn's frames of the chat's page as it formed, the newest since a seq, or a look now
    /// (`hub/turn_frames.rs`).
    pub const MUX_TURN_FRAMES: &str = "_acpmux/turn_frames";
    /// A wrap-up card's Try it on, Keep or Revert: `cmux customize` run from a typed, allowlisted
    /// request (`customize_run.rs`).
    pub const MUX_CUSTOMIZE_RUN: &str = "_acpmux/customize_run";
    pub const MUX_PERMISSION_RESPOND: &str = "_acpmux/permission_respond";
    /// The signed app gives this launch's person key (`hub/person.rs`).
    pub const MUX_PERSON_ENROLL: &str = "_acpmux/person_enroll";
    /// One Computer Use call on another of the person's machines, over the
    /// peer link (`server/computer_use_relay.rs`).
    pub const MUX_COMPUTER_USE_CALL: &str = "_acpmux/computer_use_call";
    /// The person's other machines and whether Computer Use is on there (local only).
    pub const MUX_COMPUTER_USE_MACHINES: &str = "_acpmux/computer_use_machines";
    /// Whether Computer Use is on here (asked by a peer for its machine list).
    pub const MUX_COMPUTER_USE_STATE: &str = "_acpmux/computer_use_state";
    /// One file or command action on another of the person's machines, from this machine's
    /// own socket only (`server/machine_files_relay.rs`).
    pub const MUX_MACHINE_FILES_CALL: &str = "_acpmux/machine_files_call";
    /// The TCP ports listening on another of the person's machines, from this machine's own
    /// socket only (`server/machine_ports_relay.rs`).
    pub const MUX_MACHINE_PORTS_CALL: &str = "_acpmux/machine_ports_call";
    /// A scoped key minted by another of the person's machines, which keeps the provider's
    /// bootstrap token (`server/keys_relay.rs`).
    pub const MUX_KEYS_MINT: &str = "_acpmux/keys_mint";
    /// The person proof for this connection's challenge (`hub/person.rs`).
    pub const MUX_PERSON_PROVE: &str = "_acpmux/person_prove";
    pub const MUX_PERSON_HOLDS: &str = "_acpmux/person_holds";
    /// Explicit person-only controls for the daemon-owned embedded tailnet.
    pub const MUX_TAILNET_START: &str = "_acpmux/tailnet/start";
    pub const MUX_TAILNET_LOGIN: &str = "_acpmux/tailnet/login";
    pub const MUX_TAILNET_STATE: &str = "_acpmux/tailnet/state";
    pub const MUX_TAILNET_LOGOUT: &str = "_acpmux/tailnet/logout";
    /// One placement update (`cmux_tailnet_front::PlacementMessage`: set, moved, removed) for
    /// the stable tailnet node's front; answers a `PlacementReply`. Local clients only.
    pub const MUX_TAILNET_PLACEMENT: &str = "_acpmux/tailnet/placement";
    /// Join the embedded node to the person's own tailnet with a one-time key
    /// (`tailnet/embedded_join.rs`, `JoinParams` v1).
    pub const MUX_TAILNET_JOIN: &str = "_acpmux/tailnet/join";
    /// The person's phones that may sign an allow (`hub/approvers.rs`).
    pub const MUX_APPROVERS_SET: &str = "_acpmux/approvers_set";
    /// The person's app: the folders of the workspaces its daemon lists now,
    /// which a remote (Web) connection may also start sessions in.
    pub const MUX_WORKSPACE_ROOTS_SET: &str = "_acpmux/workspace_roots_set";
    /// The person's app: the cmux-tui daemon socket and agent tab host whose workspaces a
    /// browser's NEXT sidebar groups its chats by (`server/browser_workspaces.rs`).
    pub const MUX_BROWSER_WORKSPACE_SOURCE_SET: &str = "_acpmux/browser_workspace_source_set";
    /// A browser that presented its enrolled device: the app's workspaces and their chats
    /// (`server/browser_workspaces.rs`).
    pub const MUX_BROWSER_WORKSPACES: &str = "_acpmux/browser_workspaces";
    /// The person's app: the agent and model its New Tab page picked last,
    /// anywhere and per folder (`newTab.lastPicks`), which `_acpmux/harnesses`
    /// shows a remote device so its New Agent Chat starts where the app's does.
    pub const MUX_NEW_CHAT_PICKS_SET: &str = "_acpmux/new_chat_picks_set";
    pub const MUX_APPROVERS: &str = "_acpmux/approvers";
    /// The person's app: this machine's own approver key, which `host enroll`
    /// enrolls on a peer (`hub/mac_approvers.rs`).
    pub const MUX_MAC_APPROVER_SET: &str = "_acpmux/mac_approver_set";
    /// The Macs enrolled here and this machine's own key; `reload` reads the file again.
    pub const MUX_MAC_APPROVERS: &str = "_acpmux/mac_approvers";
    pub const MUX_PERMISSION_GROUPS: &str = "_acpmux/permission_groups";
    pub const MUX_PERMISSION_GROUP_RESPOND: &str = "_acpmux/permission_group_respond";
    pub const MUX_PERMISSION_CHAT_REVOKE: &str = "_acpmux/permission_chat_revoke";
    pub const MUX_SET_POLICY: &str = "_acpmux/set_policy";
    pub const MUX_SET_RULES: &str = "_acpmux/set_rules";
    /// A session's turn cap (`hub/turn_cap.rs`): `{sessionId, turnCapMs?}`, a number sets it
    /// (0 turns it off), null clears it, absent reads it.
    pub const MUX_SET_TURN_CAP: &str = "_acpmux/set_turn_cap";
    pub const AGENT_SESSION_TURN_PREPARE: &str = "agent-session-turn-prepare";
    pub const AGENT_SESSION_TURN_ABANDON: &str = "agent-session-turn-abandon";
    /// A chat's inbox threads (`hub/inbox.rs`): `{sessionId}`.
    pub const MUX_INBOX_THREADS: &str = "_acpmux/inbox_threads";
    /// One inbox thread's messages: `{sessionId, threadId, markRead?}`.
    pub const MUX_INBOX_THREAD: &str = "_acpmux/inbox_thread";
    /// An answer in an inbox thread, to its sender's inbox: `{sessionId, threadId, text}`.
    pub const MUX_INBOX_REPLY: &str = "_acpmux/inbox_reply";
    /// Bind a surge thread to its resolved recipient session: `{sessionId, threadId}`.
    pub const MUX_INBOX_SUBSCRIPTION_SET: &str = "_acpmux/inbox_subscription_set";
    /// Remove a surge thread binding: `{sessionId, threadId}`.
    pub const MUX_INBOX_SUBSCRIPTION_REMOVE: &str = "_acpmux/inbox_subscription_remove";
    /// List active surge thread bindings: `{sessionId}`.
    pub const MUX_INBOX_SUBSCRIPTIONS: &str = "_acpmux/inbox_subscriptions";
    pub const MUX_TAG: &str = "_acpmux/tag";
    /// Ends a session's link to the session that started it (`acpmux session detach`,
    /// `hub/lane_reports.rs`): `{sessionId}` -> `{sessionId, detached}`. Its turns no longer go
    /// to that session's chat, and its tag `lane.reportsTo` is removed.
    pub const MUX_DETACH_PARENT: &str = "_acpmux/detach_parent";
    /// The chat menu's Archive (`archived: true`) or Unarchive of one session:
    /// the `archived` tag, valued with when (milliseconds), set or removed.
    pub const MUX_ARCHIVE: &str = "_acpmux/archive";
    /// A deleted chat back inside its grace (`hub/soft_delete.rs`): `{sessionId}` (its id, or
    /// its name) -> its summary with `undeleted: true`.
    pub const MUX_UNDELETE: &str = "_acpmux/undelete";
    /// The deleted chats inside their grace (`hub/soft_delete.rs`): `{}` -> `{sessions:
    /// [{sessionId, name, title, deletedAt, restorableUntil}]}`.
    pub const MUX_DELETED: &str = "_acpmux/deleted";
    /// New side chat: tags the fork `sessionId` as a side chat of `chat` (the
    /// `side` tag, valued with that session), which keeps it off the lists.
    pub const MUX_SIDE: &str = "_acpmux/side";
    pub const MUX_WAIT: &str = "_acpmux/wait";
    pub const MUX_WATCH_ADD: &str = "_acpmux/watch_add";
    pub const MUX_WATCH_LS: &str = "_acpmux/watch_ls";
    pub const MUX_WATCH_RM: &str = "_acpmux/watch_rm";
    /// Start the agent children for the most recent project sessions.
    pub const MUX_WARM: &str = "_acpmux/warm";
    /// The harness the pane is about to switch to: a hidden session for it
    /// starts (debounced), so the switch takes a ready session.
    pub const MUX_PREWARM: &str = "_acpmux/prewarm";
    /// The permission mode a plain new chat on a harness would start in
    /// (`hub/start_mode.rs`), for the pane's pending chat. Read only.
    pub const MUX_START_MODE: &str = "_acpmux/start_mode";
    pub const MUX_HISTORY: &str = "_acpmux/history";
    /// A session's last replies, built where its log is (`server/requests/last.rs`): one
    /// answer for `acpmux last`, never a page of its turn per round trip.
    pub const MUX_LAST: &str = "_acpmux/last";
    /// One session's messages holding every word of a query, newest first (`session_search.rs`).
    pub const MUX_SESSION_SEARCH: &str = "_acpmux/session_search";
    /// CPU time and memory of one chat's agent process tree, read on request
    /// (`server/requests/session_resources.rs`): the app's hover cards' Memory.
    pub const MUX_SESSION_RESOURCES: &str = "_acpmux/session_resources";
    /// Read-only pages and find for a terminal pane's exact provider session.
    pub const MUX_CHAT_TRANSCRIPT_PAGE: &str = "_acpmux/chat_transcript_page";
    pub const MUX_CHAT_TRANSCRIPT_FIND: &str = "_acpmux/chat_transcript_find";
    /// Personal stats over every session log (`stats.rs`); the local unix
    /// socket only (the app reaches it there), never a WebSocket origin.
    pub const MUX_STATS: &str = "_acpmux/stats";
    /// The harness-magic scorecard over every session log (`scorecard.rs`): tokens and leo-units
    /// per settled pull request, steering rate, time to the first useful result, by feature;
    /// the local unix socket only, like `MUX_STATS`.
    pub const MUX_SCORECARD: &str = "_acpmux/scorecard";
    /// Replays recorded session logs against RFD 0161's cache-prefix invariants with no model
    /// call (`scorecard_replay.rs`); local only, like `MUX_SCORECARD`.
    pub const MUX_SCORECARD_REPLAY: &str = "_acpmux/scorecard_replay";
    /// What turns cost, per session, workspace, repository, pull request, day, person, vendor,
    /// model and account (`hub/ledger`); the local unix socket and the local app only.
    pub const MUX_LEDGER: &str = "_acpmux/ledger";
    /// The team's agent spend from cmux-platform's `GET /v1/usage/audit`, read with this daemon's
    /// cmux sign-in (`server/chats/team_audit.rs`); the local unix socket and the local app only.
    pub const MUX_TEAM_AUDIT: &str = "_acpmux/team_audit";
    /// Stop and delete every chat of one cmux workspace, an incognito one when its window
    /// closes (`server/chats/workspace_purge.rs`); the local unix socket only.
    pub const MUX_WORKSPACE_PURGE: &str = "_acpmux/workspace_purge";
    /// Every ask waiting on the person and the pull requests without a review verdict, here and
    /// on each peer (`hub/review_queue.rs`); the local socket and the app, a peer its own only.
    pub const MUX_REVIEW_QUEUE: &str = "_acpmux/review_queue";
    /// A chat's review brief: what it set out to do, what it dropped, where it was unsure
    /// (`review_brief.rs`), kept beside its log; the local socket and the app only.
    pub const MUX_REVIEW_BRIEF: &str = "_acpmux/review_brief";
    /// A paused machine's file tree and search from its replica and journal, with no wake
    /// (`server/paused_files.rs`, RFD 0144); the person only.
    pub const MUX_PAUSED_FILES: &str = "_acpmux/paused_files";
    /// A review verdict on a session's pull request, written to the audit trail
    /// (`hub/audit_entries.rs`); the person's local socket or app only.
    pub const MUX_REVIEW_VERDICT: &str = "_acpmux/review_verdict";
    /// The approvals audit trail (`hub/audit_log.rs`); the local socket and the app only.
    pub const MUX_AUDIT: &str = "_acpmux/audit";
    /// Read or replace the unsent composer text for one session.
    pub const MUX_DRAFT_GET: &str = "_acpmux/draft_get";
    pub const MUX_DRAFT_SET: &str = "_acpmux/draft_set";
    pub const MUX_COMPOSER_SET: &str = "_acpmux/composer_set";
    pub const MUX_COMPOSERS: &str = "_acpmux/composers";
    pub const MUX_BOOKMARK_GET: &str = "_acpmux/bookmark_get";
    pub const MUX_BOOKMARK_SET: &str = "_acpmux/bookmark_set";
    /// The person's saved prompts: list them (with the read-only ones the settings file names),
    /// save one, or delete one (`prompts.rs`).
    pub const MUX_PROMPTS_LIST: &str = "_acpmux/prompts_list";
    pub const MUX_PROMPTS_SAVE: &str = "_acpmux/prompts_save";
    pub const MUX_PROMPTS_DELETE: &str = "_acpmux/prompts_delete";
    /// The composer's stashed drafts, a short stack per chat (`stash.rs`): list a chat's, push one,
    /// read one whole, and drop one once the composer holds it again.
    pub const MUX_STASH_LIST: &str = "_acpmux/stash_list";
    pub const MUX_STASH_PUSH: &str = "_acpmux/stash_push";
    pub const MUX_STASH_GET: &str = "_acpmux/stash_get";
    pub const MUX_STASH_DROP: &str = "_acpmux/stash_drop";
    pub const MUX_STASH_MOVE: &str = "_acpmux/stash_move";
    /// The person's Accept or Dismiss on a chat's memory offer (`server/memory_inbox.rs`).
    pub const MUX_MEMORY_RESOLVE: &str = "_acpmux/memory_resolve";
    /// Session Info's carried agent memory: the head's files and the proposals waiting (`agent_home.rs`).
    pub const MUX_AGENT_HOME: &str = "_acpmux/agent_home";
    /// The person's Accept or Drop of carried-memory proposals, one or a batch.
    pub const MUX_AGENT_HOME_RESOLVE: &str = "_acpmux/agent_home_resolve";
    /// The rewrite of a chat's prompt coach offer, made once (`server/prompt_coach.rs`).
    pub const MUX_PROMPT_COACH: &str = "_acpmux/prompt_coach";
    /// Person-facing PR chip reads, scoped to the session's checked-out branch.
    pub const MUX_PULL_REQUEST_ACTION: &str = "_acpmux/pull_request_action";
    pub const MUX_ASK: &str = "_acpmux/ask";
    /// A side session about a chat (`/btw`, `hub/btw.rs`): read-only, on a
    /// cheap model, sent the question; answers with its session id at once.
    pub const MUX_BTW: &str = "_acpmux/btw";
    pub const MUX_SCHEMA: &str = "_acpmux/schema";
    /// The protocol IR this daemon was built with (`protocol::ir()`).
    pub const MUX_PROTOCOL: &str = "_acpmux/protocol";
    pub const MUX_EXPORT: &str = "_acpmux/export";
    pub const MUX_IMPORT: &str = "_acpmux/import";
    /// A file the person dropped into a chat, saved on the machine that runs it
    /// (`hub/file_uploads.rs`).
    pub const MUX_FILE_PUT: &str = "_acpmux/file_put";
    pub const MUX_FILE_PUT_BEGIN: &str = "_acpmux/file_put_begin";
    pub const MUX_FILE_PUT_CHUNK: &str = "_acpmux/file_put_chunk";
    pub const MUX_FILE_PUT_FINISH: &str = "_acpmux/file_put_finish";
    pub const MUX_FILE_PUT_CANCEL: &str = "_acpmux/file_put_cancel";
    pub const MUX_FILE_PUT_STATUS: &str = "_acpmux/file_put_status";
    /// `{sessionId, keep}`: keep a chat's uploads past the age cap while it is pinned or starred,
    /// or stop keeping them (`hub/file_uploads/store.rs`).
    pub const MUX_UPLOADS_KEEP: &str = "_acpmux/uploads_keep";
    /// A binary data frame's method (`server/upload_frames.rs`); never a text request.
    pub const MUX_FILE_PUT_DATA: &str = "_acpmux/file_put_data";
    pub const MUX_DISPATCH: &str = "_acpmux/dispatch";
    pub const MUX_STEER: &str = "_acpmux/steer";
    pub const MUX_BRIEFS: &str = "_acpmux/briefs";
    pub const MUX_REPORT: &str = "_acpmux/report";
    /// A brief for a session already on this daemon, and a session's tasks (`hub/tasks.rs`).
    pub const MUX_TASK_NEW: &str = "_acpmux/task_new";
    pub const MUX_TASKS: &str = "_acpmux/tasks";
    /// The session an agent link, id or name names, here or on a peer (`hub/locate.rs`).
    pub const MUX_RESOLVE: &str = "_acpmux/resolve";
    /// The other sessions, here and on peers, that work on the files, topic, branch or folder
    /// a query names (`hub/touched.rs`, `touched_files.rs`).
    pub const MUX_WHO_ELSE: &str = "_acpmux/who_else";
    /// A send noted: the daemon answers when one caller sent the same prompt to many sessions
    /// within a minute (`send_fanout.rs`). It refuses nothing.
    pub const MUX_SEND_FANOUT: &str = "_acpmux/send_fanout";
    /// A chat's image or video, read on the machine that runs it (`hub/media_read.rs`).
    pub const MUX_MEDIA_OPEN: &str = "_acpmux/media_open";
    pub const MUX_MEDIA_RANGE: &str = "_acpmux/media_range";
    pub const MUX_SHUTDOWN: &str = "_acpmux/shutdown";
    /// Hold this daemon's systemd watchdog until the machine resumes: the platform asks it just
    /// before it pauses the VM (`daemon/watchdog.rs`). This machine's own clients only.
    pub const MUX_WATCHDOG_HOLD: &str = "_acpmux/watchdog_hold";
    /// A `dhat-heap` build writes its heap profile now and answers its bytes (`heap_profile.rs`;
    /// `available: false` in every other build). With `sample` in the params, any build starts,
    /// stops or reports its sampled profile by allocation site (`heap_sample.rs`,
    /// `acpmux daemon heap-dump`). This machine's own clients only.
    pub const MUX_HEAP_PROFILE: &str = "_acpmux/heap_profile";
    /// Fork a session through its latest completed turn (`server/fork_through.rs`).
    pub const ACP_SESSION_FORK: &str = "acp.session.fork";
    /// Folder trust (`crate::trust`): the agents' levels for a folder and
    /// acpmux's own decision; `set` records the decision, never the agents' files.
    pub const ACP_TRUST_GET: &str = "acp.trust.get";
    pub const ACP_TRUST_SET: &str = "acp.trust.set";
    /// A folder harness profile's "Enable harness" prompt (no `sha256`), or
    /// the user's confirmation of exactly the bytes it showed (`sha256`).
    /// The unix socket and the local app only (BRING-YOUR-OWN-HARNESS H4).
    pub const MUX_HARNESS_ENABLE: &str = "_acpmux/harness_enable";
    /// Forgets a folder harness profile's confirmations (`cmux harness
    /// disable`): the undo of `_acpmux/harness_enable`, from the same callers.
    pub const MUX_HARNESS_DISABLE: &str = "_acpmux/harness_disable";
    // Your own harness from the app, the CLI and MCP (BRING-YOUR-OWN-HARNESS
    // H2; harness_admin.rs). add and doctor: the unix socket only; remove,
    // restore and registry: also the local app. Never Web or peer.
    pub const MUX_HARNESS_ADD: &str = "_acpmux/harness/add";
    pub const MUX_HARNESS_REMOVE: &str = "_acpmux/harness/remove";
    pub const MUX_HARNESS_RESTORE: &str = "_acpmux/harness/restore";
    pub const MUX_HARNESS_DOCTOR: &str = "_acpmux/harness/doctor";
    /// Store a harness env key's secret in the system secret store and point
    /// the profile at it (`{id, key, value}`; the value is never echoed).
    /// The unix socket only.
    pub const MUX_HARNESS_SECRET_SET: &str = "_acpmux/harness/secret/set";
    /// Set the icon of a profile in the user's harness folder (`{id, icon}`,
    /// `{id, data, ext}` for image bytes, or `{id, clear: true}`); the unix
    /// socket and the local app (Settings), never Web or peer.
    pub const MUX_HARNESS_ICON: &str = "_acpmux/harness/icon";
    /// The ACP Registry's agents and how each can start here.
    pub const MUX_REGISTRY: &str = "_acpmux/registry";
    /// Agent CLI health (hq #1875; `hub/health_view.rs`): the unix socket
    /// and the local app.
    pub const MUX_HARNESS_HEALTH: &str = "_acpmux/harness/health";
    /// An agent CLI's own sign-in on this machine (`agent_login.rs`): the
    /// unix socket, the local app and the owner's own peer daemon.
    pub const MUX_AGENT_LOGIN_START: &str = "_acpmux/agent_login/start";
    pub const MUX_AGENT_LOGIN_FINISH: &str = "_acpmux/agent_login/finish";
    pub const MUX_AGENT_LOGIN_RECOVER_START: &str = "_acpmux/agent_login/recover_start";
    pub const MUX_AGENT_LOGIN_RECOVER_FINISH: &str = "_acpmux/agent_login/recover_finish";
    pub const MUX_AGENT_LOGIN_CANCEL: &str = "_acpmux/agent_login/cancel";
    pub const MUX_AGENT_LOGIN_STATUS: &str = "_acpmux/agent_login/status";
    pub const MUX_AGENT_LOGIN_LOGOUT: &str = "_acpmux/agent_login/logout";
    pub const MUX_AGENT_LOGIN_API_KEY: &str = "_acpmux/agent_login/api_key";
    /// Local socket only: bounded, cached inventory snapshots; no health control.
    pub const MUX_HARNESS_INVENTORY_WATCH: &str = "_acpmux/harness/inventory/watch";
    /// Local socket only: refresh registries for cached installs, never run CLIs or updates.
    pub const MUX_HARNESS_INVENTORY_REFRESH: &str = "_acpmux/harness/inventory/refresh";
    pub const MUX_HARNESS_UPDATE_PLAN: &str = "_acpmux/harness/update/plan";
    pub const MUX_HARNESS_UPDATE_PREPARE: &str = "_acpmux/harness/update/prepare";
    /// A complete partial-cache replacement on an explicitly subscribed local connection.
    pub const MUX_HARNESS_INVENTORY: &str = "_acpmux/harness_inventory";
    /// One cheap completion through the user's own harness login, for
    /// naming chats and workspaces (hq#1957, `crate::complete`): no chat
    /// session, tools, MCP, hooks or session file. The unix socket only.
    pub const MUX_COMPLETE: &str = "_acpmux/complete";
    /// One plain sentence for one diff hunk (`crate::hunk_summary`), kept by the hunk's content
    /// hash; a `_acpmux/complete` run on a miss. The unix socket only.
    pub const MUX_HUNK_SUMMARY: &str = "_acpmux/hunk_summary";
    /// Update Everything (cx-1mbnu; `hub/health_view.rs`): run now the
    /// no-sudo updater of the named outdated harnesses. The unix socket only.
    pub const MUX_HARNESS_UPDATE: &str = "_acpmux/harness/update";
    /// Update Everything: restart the live sessions' harness processes on
    /// the installed version and resume them (`hub/route_switch.rs`). The
    /// unix socket only.
    pub const MUX_SESSIONS_RESTART_HARNESS: &str = "_acpmux/sessions/restart_harness";
    // Routes: how a harness reaches its model provider (ROUTES R1-R3;
    // server/routes.rs). add, edit, remove, restore: the unix socket only;
    // the rest also the local app. Never Web or peer.
    pub const MUX_ROUTE_LIST: &str = "_acpmux/route/list";
    pub const MUX_ROUTE_SHOW: &str = "_acpmux/route/show";
    pub const MUX_ROUTE_ADD: &str = "_acpmux/route/add";
    pub const MUX_ROUTE_EDIT: &str = "_acpmux/route/edit";
    pub const MUX_ROUTE_REMOVE: &str = "_acpmux/route/remove";
    pub const MUX_ROUTE_RESTORE: &str = "_acpmux/route/restore";
    pub const MUX_ROUTE_TEST: &str = "_acpmux/route/test";
    pub const MUX_ROUTE_DEFAULT_SET: &str = "_acpmux/route/default.set";
    pub const MUX_CHAT_ROUTE_SET: &str = "_acpmux/chat/route.set";
    // Accounts: the subscription logins and whether routing may move a chat
    // onto each (server/accounts.rs). list: also the local app; set: the
    // unix socket only. Never Web or peer.
    pub const MUX_ACCOUNTS: &str = "_acpmux/accounts";
    pub const MUX_ACCOUNT_SET: &str = "_acpmux/account/set";
    pub const MUX_ACCOUNT_USAGE: &str = "_acpmux/account/usage";
    // Signing an account in, adding one, switching and removing, for Codex, Claude and GitHub
    // (server/account_sign_in.rs): the unix socket and the local app. Never Web or peer.
    pub const MUX_ACCOUNT_SIGN_IN: &str = "_acpmux/account/sign_in";
    pub const MUX_ACCOUNT_SIGN_IN_FINISH: &str = "_acpmux/account/sign_in.finish";
    pub const MUX_ACCOUNT_SIGN_IN_CANCEL: &str = "_acpmux/account/sign_in.cancel";
    pub const MUX_ACCOUNT_SWITCH: &str = "_acpmux/account/switch";
    pub const MUX_ACCOUNT_REMOVE: &str = "_acpmux/account/remove";
    /// Signs an account out with its CLI's own logout (GitHub: `gh auth logout`); its row stays.
    pub const MUX_ACCOUNT_SIGN_OUT: &str = "_acpmux/account/sign_out";
    /// Whether GitHub, Codex and Claude are each installed and signed in, for onboarding.
    pub const MUX_ACCOUNT_READINESS: &str = "_acpmux/account/readiness";
    // Model connections: the person's ordered ways to pay for a model, for Settings > Models and
    // the inference gateway (server/connections.rs, cmux-tui/docs/model-connections.md). The list:
    // also the local app; every change and every ChatGPT call: the unix socket only.
    pub const MUX_CONNECTIONS: &str = "_acpmux/connections";
    pub const MUX_CONNECTIONS_ORDER_SET: &str = "_acpmux/connections/order.set";
    pub const MUX_CONNECTIONS_SPREAD_SET: &str = "_acpmux/connections/spread.set";
    pub const MUX_CONNECTIONS_REMOVE: &str = "_acpmux/connections/remove";
    pub const MUX_CONNECTIONS_KEY_ADD: &str = "_acpmux/connections/key.add";
    /// Asks a provider whether a pasted API key (by its reference) is good, before `key.add`.
    pub const MUX_CONNECTIONS_KEY_CHECK: &str = "_acpmux/connections/key.check";
    /// `{account, label, secret}`: the daemon writes a pasted key or token into the login Keychain
    /// (`cmux-model-key`/ACCOUNT) itself, so the item trusts acpmux and not `/usr/bin/security`;
    /// answers `{secret: "keychain:cmux-model-key/ACCOUNT"}`. The unix socket only.
    pub const MUX_CONNECTIONS_SECRET_STORE: &str = "_acpmux/connections/secret.store";
    /// `{account}`: removes a `cmux-model-key` item `secret.store` wrote (a refused add's rollback).
    pub const MUX_CONNECTIONS_SECRET_DELETE: &str = "_acpmux/connections/secret.delete";
    pub const MUX_CONNECTIONS_CHATGPT_BEGIN: &str = "_acpmux/connections/chatgpt.begin";
    pub const MUX_CONNECTIONS_CHATGPT_WAIT: &str = "_acpmux/connections/chatgpt.wait";
    pub const MUX_CONNECTIONS_CHATGPT_CANCEL: &str = "_acpmux/connections/chatgpt.cancel";
    pub const MUX_CONNECTIONS_CHATGPT_DEVICE_BEGIN: &str =
        "_acpmux/connections/chatgpt.device.begin";
    pub const MUX_CONNECTIONS_CHATGPT_DEVICE_WAIT: &str = "_acpmux/connections/chatgpt.device.wait";
    pub const MUX_CONNECTIONS_CHATGPT_DEVICE_CANCEL: &str =
        "_acpmux/connections/chatgpt.device.cancel";
    pub const MUX_CONNECTIONS_SUBSCRIPTION_BEGIN: &str = "_acpmux/connections/subscription.begin";
    pub const MUX_CONNECTIONS_SUBSCRIPTION_WAIT: &str = "_acpmux/connections/subscription.wait";
    pub const MUX_CONNECTIONS_SUBSCRIPTION_CANCEL: &str = "_acpmux/connections/subscription.cancel";
    pub const MUX_CONNECTIONS_GROK_HOOK: &str = "_acpmux/connections/grok.hook";
    pub const MUX_CONNECTIONS_CHATGPT_TOKEN: &str = "_acpmux/connections/chatgpt.token";
    /// CI only: a Codex auth.json as a `chatgpt-plan` connection, local socket and an env switch.
    pub const MUX_CONNECTIONS_CHATGPT_IMPORT: &str = "_acpmux/connections/chatgpt.import";
    pub const MUX_CONNECTIONS_CLAUDE_TOKEN_ADD: &str = "_acpmux/connections/claude_token.add";
    /// One-click Claude Code token: the daemon runs `claude setup-token` itself (`claude_token`).
    pub const MUX_CONNECTIONS_CLAUDE_TOKEN_BEGIN: &str = "_acpmux/connections/claude_token.begin";
    pub const MUX_CONNECTIONS_CLAUDE_TOKEN_WAIT: &str = "_acpmux/connections/claude_token.wait";
    pub const MUX_CONNECTIONS_CLAUDE_TOKEN_CODE: &str = "_acpmux/connections/claude_token.code";
    pub const MUX_CONNECTIONS_CLAUDE_TOKEN_CANCEL: &str = "_acpmux/connections/claude_token.cancel";
    /// A Cloud-serving connection's credential for one machine agent launch (Revision 2).
    pub const MUX_CONNECTIONS_CREDENTIAL: &str = "_acpmux/connections/credential";
    /// Sent to watching unix-socket and local-app connections with the `ConnectionsState`.
    pub const MUX_CONNECTIONS_CHANGED: &str = "_acpmux/connections.changed";
    /// Create a fix chat from a GitHub issue URL (`{url, cwd?}`).
    pub const CHAT_FIX_FROM_LINK: &str = "chat.fix_from_link";
    pub const CHAT_FIX_FROM_LINK_PREPARE: &str = "chat.fix_from_link.prepare";
    // Cross-harness handoff: a reviewed first message from one session to a
    // new session on another harness (see hub/handoff.rs).
    pub const MUX_HANDOFF_PREPARE: &str = "_acpmux/handoff_prepare";
    pub const MUX_HANDOFF_GET: &str = "_acpmux/handoff_get";
    pub const MUX_HANDOFF_DRAFT: &str = "_acpmux/handoff_draft";
    pub const MUX_HANDOFF_START: &str = "_acpmux/handoff_start";
    pub const MUX_HANDOFF_DISCARD: &str = "_acpmux/handoff_discard";
    /// An agent asks the person for a secret (`hub/secrets.rs`); the
    /// person's card answers with `secret_submit`, and `secret_run` spends
    /// the ref the agent got.
    pub const MUX_SECRET_REQUEST: &str = "_acpmux/secret_request";
    pub const MUX_SECRET_SUBMIT: &str = "_acpmux/secret_submit";
    pub const MUX_SECRET_RUN: &str = "_acpmux/secret_run";
    /// Secrets for one chat only (`chat_secrets.rs`): the person's connection sets them,
    /// `{sessionId, secrets: {NAME: value}, ttlSeconds?}` -> `{sessionId, names, applied}`; its
    /// agent restarts on them. Held in memory only, never written, never answered back.
    pub const MUX_CHAT_SECRETS_SET: &str = "_acpmux/chat_secrets_set";
    /// Drops a chat's secrets: `{sessionId}` -> `{sessionId, cleared, applied}`; the person's.
    pub const MUX_CHAT_SECRETS_CLEAR: &str = "_acpmux/chat_secrets_clear";
    /// A chat's secret names and seconds left, never a value: `{sessionId}` ->
    /// `{sessionId, secrets: [{name, expiresInSeconds}]}`.
    pub const MUX_CHAT_SECRETS_LIST: &str = "_acpmux/chat_secrets_list";
    /// An agent asks to run one command as root (`hub/elevation.rs`); the person's card
    /// answers with `secret_submit`, the password, and the daemon runs sudo itself.
    pub const MUX_ELEVATION_REQUEST: &str = "_acpmux/elevation_request";
    /// An agent asks to connect an MCP server (`hub/mcp_connect.rs`); only the person's card
    /// answers, with `mcp_connect_answer`.
    pub const MUX_MCP_CONNECT_REQUEST: &str = "_acpmux/mcp_connect_request";
    pub const MUX_MCP_CONNECT_ANSWER: &str = "_acpmux/mcp_connect_answer";
    /// An agent offers the person a parallel chat (`hub/offers.rs`): a chip
    /// the person accepts or dismisses with `offer_respond`.
    pub const MUX_OFFER_SESSION: &str = "_acpmux/offer_session";
    pub const MUX_OFFER_RESPOND: &str = "_acpmux/offer_respond";
    /// Parallel model races owned by the parent session.
    pub const MUX_RACE_START: &str = "_acpmux/race/start";
    pub const MUX_RACE_LIST: &str = "_acpmux/race/list";
    pub const MUX_RACE_GET: &str = "_acpmux/race/get";
    pub const MUX_RACE_CANCEL: &str = "_acpmux/race/cancel";
    pub const MUX_RACE_STATS: &str = "_acpmux/race/stats";
    /// Sub-sessions (`hub/subsessions.rs`, `server/subsessions.rs`): an agent
    /// session's own children, with the caller proven by its token.
    pub const MUX_SUBSESSION_START: &str = "_acpmux/subsession/start";
    pub const MUX_SUBSESSION_LIST: &str = "_acpmux/subsession/list";
    pub const MUX_SUBSESSION_GET: &str = "_acpmux/subsession/get";
    pub const MUX_SUBSESSION_SEND: &str = "_acpmux/subsession/send";
    pub const MUX_SUBSESSION_STOP: &str = "_acpmux/subsession/stop";
    /// Answers a descendant's pending question (never a permission prompt).
    pub const MUX_SUBSESSION_ANSWER: &str = "_acpmux/subsession/answer";
    /// Sets a session's limits: the person, or an ancestor session.
    pub const MUX_SUBSESSION_LIMITS: &str = "_acpmux/subsession/limits";
    /// Retries a descendant's failed last turn, as `_acpmux/retry` does.
    pub const MUX_SUBSESSION_RETRY: &str = "_acpmux/subsession/retry";
    /// Forum announcements (`forum.rs`, `hub/forum.rs`, `server/forum.rs`):
    /// post a rule by key, read the current rules, ack one.
    pub const MUX_FORUM_ANNOUNCE: &str = "_acpmux/forum/announce";
    pub const MUX_FORUM_RULES: &str = "_acpmux/forum/rules";
    pub const MUX_FORUM_ACK: &str = "_acpmux/forum/ack";
    /// The team's hosted forum (`hub/forum_hosted.rs`): a calling session opens a thread,
    /// replies on one, or searches them.
    pub const MUX_FORUM_POST: &str = "_acpmux/forum/post";
    pub const MUX_FORUM_REPLY: &str = "_acpmux/forum/reply";
    pub const MUX_FORUM_SEARCH: &str = "_acpmux/forum/search";
    /// The background-process registry (`hub/processes.rs`): list a chat's
    /// (or every chat's) background processes, read one's output, and stop
    /// one.
    pub const MUX_PROCESS_LIST: &str = "_acpmux/process/list";
    pub const MUX_PROCESS_TAIL: &str = "_acpmux/process/tail";
    pub const MUX_PROCESS_KILL: &str = "_acpmux/process/kill";
    /// Ctrl-B: move a chat's running work to the background, `{sessionId,
    /// toolCallId?}` -> `{backgrounded}`. Claude Code only.
    pub const MUX_PROCESS_BACKGROUND: &str = "_acpmux/process/background";
    /// Every process and lock acpmux owns on this machine, `{callerSession?}` -> what `acpmux ps
    /// --json` prints (`cli/process_census.rs`, `server/processes.rs`). Read-only; this machine's
    /// clients only.
    pub const MUX_PROCESS_CENSUS: &str = "_acpmux/process/census";
    /// Background tasks the daemon owns (`hub/bg_tasks.rs`): start one for a chat, list a
    /// chat's, read one's output, stop one.
    pub const MUX_BG_START: &str = "_acpmux/bg/start";
    pub const MUX_BG_LIST: &str = "_acpmux/bg/list";
    pub const MUX_BG_OUTPUT: &str = "_acpmux/bg/output";
    pub const MUX_BG_STOP: &str = "_acpmux/bg/stop";
    /// Parked waits (`parked_wait.rs`): a chat's own tool call hands its wait to the platform,
    /// `{sessionId, toolCallId, wakeAt}`, and takes it back, `{sessionId, toolCallId}`.
    pub const MUX_WAIT_PARK: &str = "_acpmux/wait/park";
    pub const MUX_WAIT_UNPARK: &str = "_acpmux/wait/unpark";
    /// A session move's wait handoff (`server/bg_rearm.rs`, `rearm.rs`), versioned:
    /// `{version: 1, sessionId, waits: [Wait]}` starts each wait again here with its remaining
    /// deadline, `{version: 1, sessionId, release: [id]}` stops those of the chat's tasks that are
    /// re-armable waits. The person and a peer reach it; it is forwarded to the chat's host.
    pub const MUX_BG_REARM: &str = "_acpmux/bg/rearm";
    /// "Run on a bigger machine" (`server/run_elsewhere.rs`): what a chat's command would send
    /// to a connected machine, and its start there as a background task of the chat.
    pub const MUX_RUN_ELSEWHERE_PLAN: &str = "_acpmux/run_elsewhere/plan";
    pub const MUX_RUN_ELSEWHERE_START: &str = "_acpmux/run_elsewhere/start";
    /// A chat's goal on any harness (`hub/goal_tools.rs`, `generic_goal.rs`): its own agent
    /// sets it, reports on it and reads it.
    pub const MUX_GOAL_SET: &str = "_acpmux/goal/set";
    pub const MUX_GOAL_UPDATE: &str = "_acpmux/goal/update";
    pub const MUX_GOAL_GET: &str = "_acpmux/goal/get";
    /// A chat's packed history read back: an outline, a range's digest or one record by seq
    /// (`server/history.rs`, `hub/compaction_outline.rs`).
    pub const MUX_HISTORY_READ: &str = "_acpmux/history/read";
    /// Context surgery (`hub/surgery.rs`): mask a Claude chat's old tool output and resume it
    /// on the masked copy, with no model call.
    pub const MUX_SURGERY: &str = "_acpmux/surgery";
    /// Building an approved plan here, in a new worktree, or on two agents to compare
    /// (`server/plan_build.rs`, `hub/plan_build.rs`).
    pub const MUX_PLAN_BUILD: &str = "_acpmux/plan/build";
    pub const MUX_PLAN_COMPARE: &str = "_acpmux/plan/compare";
    pub const MUX_PLAN_KEEP: &str = "_acpmux/plan/keep";
    /// The machine's one GitHub poller for a pull request's state (`server/github_prs.rs`,
    /// `pr_poller.rs`): `{repo, pr}` -> `{pr, poller}`, and the same after a wait
    /// `{repo, pr, timeoutSecs?, until?}` until it is settled or changed.
    pub const MUX_GITHUB_PR_STATE: &str = "_acpmux/github/pr_state";
    pub const MUX_GITHUB_PR_WAIT: &str = "_acpmux/github/pr_wait";
    /// The same poller's cached GET of any repository path (`pr_poller::Poller::get`):
    /// `{path, freshSecs?}` -> `{data, poller}`.
    pub const MUX_GITHUB_READ: &str = "_acpmux/github/read";
    /// One `gh` write run for a caller on this daemon's local socket with the caller's own token,
    /// metered against GitHub's secondary write limits (`server/github_write.rs`):
    /// `{args, env, cwd?}` -> `{exitCode, stdout, stderr, class}`.
    pub const MUX_GITHUB_WRITE: &str = "_acpmux/github/write";
    /// Worktree cleanup (`server/worktrees.rs`).
    pub const MUX_WORKTREE_REPORT: &str = "_acpmux/worktree/report";
    pub const MUX_WORKTREE_CLEAN: &str = "_acpmux/worktree/clean";
    pub const MUX_WORKTREE_RESTORE: &str = "_acpmux/worktree/restore";
    /// Compact closed chats' event logs (`hub/retention.rs`): `{dryRun?, archive?,
    /// olderThanDays?, only?, unreadOnly?}` -> the pass's report.
    pub const MUX_RETENTION: &str = "_acpmux/retention";
    /// Delete old chats' history (`hub/history_delete.rs`): `{dryRun?, olderThanDays?, export?}`
    /// -> the chats deleted (hidden for the undo window) and purged, or with `dryRun` the preview
    /// of those a pass would delete. `{deleted: true}` -> Recently deleted; `{restore: id}` ->
    /// `{sessionId, restored}`, the undo.
    pub const MUX_HISTORY_DELETE: &str = "_acpmux/history_delete";
    /// Offload old cold-archived chats to cloud history (`hub/cloud_offload.rs`): `{dryRun?,
    /// olderThanDays?}` -> the chats offloaded, or those a pass would offload.
    pub const MUX_HISTORY_OFFLOAD: &str = "_acpmux/history_offload";
    /// One lifecycle pass now (`hub/session_lifecycle.rs`): `{dryRun?}` -> `{archived, offloaded,
    /// bytesBefore, bytesAfter, bytesFreed, chats, skipped}`; or `{restore: ID}` -> `{sessionId,
    /// unarchived, rehydrated}`, the chat back in the lists and its log on this disk.
    pub const MUX_LIFECYCLE: &str = "_acpmux/lifecycle";
    /// Read-only cloud copies of Claude's and Codex's transcripts (`hub/transcript_offload.rs`):
    /// `{dryRun?, olderThanDays?, restoreAll?}` -> the pass's report, or `{restored}`.
    pub const MUX_TRANSCRIPT_OFFLOAD: &str = "_acpmux/transcript_offload";
    /// Cold archive of one chat (`hub/cold_archive.rs`): `{sessionId, archived}` -> its summary,
    /// with `coldArchive` while archived. `archived: false` brings its log back.
    pub const MUX_COLD_ARCHIVE: &str = "_acpmux/cold_archive";
    /// Auto mode for one chat (`auto_session/surface.rs`): `{sessionId, mode}` with `local`,
    /// `auto` or `cloud`, or `{sessionId, auto, keepInCloud?}` -> `{autoSession}`, the chat's
    /// row field after the switch.
    pub const MUX_AUTO_SESSION_SET: &str = "_acpmux/auto_session/set";
    /// Moves an Auto chat now: `{sessionId, to}` with `cloud` or `local` -> `{autoSession}`. A
    /// move the Cloud refuses is the request's error, in plain words.
    pub const MUX_AUTO_SESSION_MOVE: &str = "_acpmux/auto_session/move";
    /// Move one chat between Local, Cloud and AutoCloud (`chat_place.rs`): `{sessionId, on,
    /// reason?}` -> `{status: moved|moving|already|needs_person, from, to, autoSession?, command?,
    /// why?}`. `moving`: the Cloud took the move and the chat is on its way (`autoSession.moving`).
    /// The person may make any move; a chat's own agent only the ones `chat_place::consent` allows.
    pub const MUX_CHAT_MOVE: &str = "_acpmux/chat_move";
    /// The changes kept aside when the Cloud took a chat: `{sessionId, action}` with `show` ->
    /// `{files, patch?}`, `apply` or `discard` -> `{autoSession}`.
    pub const MUX_AUTO_SESSION_LEFTOVER: &str = "_acpmux/auto_session/leftover";
    /// The system woke from sleep (no params): every Auto chat stops and asks the Cloud first.
    pub const MUX_AUTO_SESSION_WAKE: &str = "_acpmux/auto_session/wake";
    /// The Cloud's events of a chat another holder runs, read only: `{sessionId, after?,
    /// version?}` -> `{version, projection, events, more}` (`auto_session/runtime/projection.rs`).
    pub const MUX_AUTO_SESSION_TRANSCRIPT: &str = "_acpmux/auto_session/transcript";
    // Pairing (`crate::pairing`, `server/pairing.rs`).
    pub const MUX_PAIR_TICKET_NEW: &str = "_acpmux/pair_ticket_new";
    pub const MUX_PAIR_LIST: &str = "_acpmux/pair_list";
    pub const MUX_PAIR_REVOKE: &str = "_acpmux/pair_revoke";
    pub const MUX_PAIR_ISSUE: &str = "_acpmux/pair_issue";
    pub const MUX_MACHINE_CONSENT_SET: &str = "_acpmux/machine_consent_set";
    pub const MUX_MACHINE_CONSENT_REFUSED: &str = "_acpmux/machine_consent_refused";
    /// Another machine's Control and Screen through the carrier (`server/consent_grant.rs`):
    /// `{daemonId}` -> its status plus `self`. The person's local connection only.
    pub const MUX_CONSENT_REMOTE_STATUS: &str = "_acpmux/consent_remote_status";
    /// `{daemonId, grant}`: a grant the app signed, carried to that machine; its answer.
    pub const MUX_CONSENT_REMOTE_SET: &str = "_acpmux/consent_remote_set";
    /// `{id, trusted}` on the machine a grant reached: pins the pending ask's key, or unpins.
    pub const MUX_CONSENT_GRANTOR_TRUST: &str = "_acpmux/consent_grantor_trust";
    /// `{grant}`: an account-wide (`*`) grant this machine's own app key signed, applied here and
    /// handed to every listed machine of the account.
    pub const MUX_CONSENT_ACCOUNT_SET: &str = "_acpmux/consent_account_set";
    /// `{}`: opens this machine's enrollment window and collects its app's and its peers' keys.
    pub const MUX_CONSENT_TRUST_REFRESH: &str = "_acpmux/consent_trust_refresh";
    /// `{surface, viewerId, viewerName?, hubUser?}` -> `{allowed, source, reason?}`: whether the app
    /// may skip its per-connect prompt for a device hub viewer of this account.
    pub const MUX_CONSENT_SCREEN_AUTO: &str = "_acpmux/consent_screen_auto";
    pub const MUX_MACHINE_CONSENT_GET: &str = "_acpmux/machine_consent_get";
    /// The share host's status (`share_host/`): `{}` -> `acpmux.share-host.status/1`, what
    /// `acpmux share-host status` prints. Local socket only.
    pub const MUX_SHARE_HOST_STATUS: &str = "_acpmux/share_host_status";
    /// The person's other machines' workspace routes (`machine_routes.rs`): `{}` ->
    /// `{machines: [{host, daemonId, via, route, socket, state, refusal}]}`. Local socket only.
    pub const MUX_MACHINE_ROUTES: &str = "_acpmux/machine_routes";
    /// One session circuit to a listed machine, opened and closed: `{daemonId}` -> `{ok}` or the
    /// refusal (`reason`). What New Workspace asks first: the far machine asks its person once.
    pub const MUX_MACHINE_ROUTE_PROBE: &str = "_acpmux/machine_route_probe";
    /// Signing in enrolls this machine (`server/machine_enroll.rs`): `{accessToken, hub?, userId?,
    /// buildTag?}` -> `{outcome, relay?}`. Local socket only.
    pub const MUX_MACHINE_ENROLL: &str = "_acpmux/machine_enroll";
    /// Adds a machine this computer reaches by key-only ssh through the hub join
    /// (`server/machine_join_ssh.rs`, `cli/ssh_join.rs`): `{host, name?, accessToken, hub?,
    /// joinId?, confirmed?}` -> `{ok, joinId, host, machine?, platform?, seconds, failure?}`, with
    /// [`MUX_MACHINE_JOIN_PROGRESS`] while it runs. A host that is not a tailnet node
    /// this person owns needs `confirmed: true` (else `needs_confirmation`). Local socket and the
    /// person only.
    pub const MUX_MACHINE_JOIN_SSH: &str = "_acpmux/machine_join_ssh";
    /// One step of a [`MUX_MACHINE_JOIN_SSH`]: `{joinId, host, step, state, detail, seconds}`.
    pub const MUX_MACHINE_JOIN_PROGRESS: &str = "_acpmux/machine_join_progress";
    /// An Auto `session/new` found no room on any machine and waits while the fleet adds one
    /// (`hub/admission.rs`): `{warning, live, maxLanes, scalingUp: true, waitSecs}`, to the
    /// creating connection only, once, when the wait begins. Its reply follows on its own.
    pub const MUX_ADMISSION_WAITING: &str = "_acpmux/admission_waiting";
    /// The machines this computer reaches and has not added (its tailnet, `~/.ssh/config`): `{}`
    /// -> `{candidates: [{name, address, os, found, online, mine}], tailnet?}`. Local socket and
    /// the person only.
    pub const MUX_MACHINE_CANDIDATES: &str = "_acpmux/machine_candidates";
    /// Signing out leaves the hub only when signing in joined this machine for the account signing
    /// out: `{userId?}` -> `{left, kept?, hub?}`. Local socket only.
    pub const MUX_MACHINE_LEAVE_IF_AUTO: &str = "_acpmux/machine_leave_if_auto";
    /// The app's signed-in person changed (`server/sign_in_follow.rs`): `{userId|null, previous?,
    /// accessToken?, hub?, buildTag?}` -> `{accepted, recorded?, leave, enroll}`. acpmux records the
    /// account signing out, leaves its sign-in join and enrolls the next person, with its retry.
    /// Local socket only.
    pub const MUX_MACHINE_SIGNED_IN: &str = "_acpmux/machine_signed_in";
    /// A browser on the web listener presents its own enrolled device credential
    /// (`server/web_device.rs`): `{credential, nonce?, signature?}` -> `{auth: "webDevice"}`. Once per connection;
    /// the connection's hub reads and prompts then go with that credential only. Web only.
    pub const MUX_DEVICE_HELLO: &str = "_acpmux/device_hello";
    /// A bound web device's challenge (`server/web_device.rs`, RFD 0083): `{credential}` ->
    /// `{machineId, nonce, binding}`, a single-use hub nonce for the browser's key to sign and
    /// this connection's binding; `device_hello {credential, nonce, signature}` then presents the
    /// proof. Web only.
    pub const MUX_DEVICE_CHALLENGE: &str = "_acpmux/device_challenge";
    /// A browser on the web listener enrolls as its own device on the mesh hub, as a new machine
    /// joins (`server/web_device.rs`): `{accessToken, publicKey}` -> `{credential, machineId,
    /// userId}`, to that connection only. Nothing is written to disk. Web only.
    pub const MUX_DEVICE_ENROLL: &str = "_acpmux/device_enroll";
    /// A browser on the web listener starts its own email-code sign-in for this daemon's owner
    /// (`server/web_device.rs`): `{email, publicKey}` -> `{expiresIn: 300}`. One pending sign-in
    /// per connection; a new start replaces it. Web only.
    pub const MUX_BROWSER_SIGN_IN_START: &str = "_acpmux/browser_sign_in_start";
    /// Completes it with the emailed code: `{code}` -> `{accessToken, publicKey}`, the browser's
    /// own credential for `_acpmux/device_enroll`, to that connection only. Single-use. Web only.
    pub const MUX_BROWSER_SIGN_IN_COMPLETE: &str = "_acpmux/browser_sign_in_complete";
    // This Mac's Cloud tunnel on the team mesh (`crate::machine_tunnel`,
    // `server/machine_tunnel.rs`): the app's person-proved connection only, with the person's
    // cmux access token in `token`. `attach|detach {token, networkId?}` -> the platform's
    // answer; `rekey {token}` -> `{machineId, wgPublicKey, restarted}`.
    pub const MUX_MACHINE_TUNNEL_ATTACH: &str = "_acpmux/machine.tunnel.attach";
    pub const MUX_MACHINE_TUNNEL_DETACH: &str = "_acpmux/machine.tunnel.detach";
    pub const MUX_MACHINE_TUNNEL_REKEY: &str = "_acpmux/machine.tunnel.rekey";
    /// Agent byte channels (`server/channels.rs`, capability `agent-channels-v1`).
    pub const MUX_CHANNEL_LISTEN: &str = "_acpmux/channel/listen";
    pub const MUX_CHANNEL_UNLISTEN: &str = "_acpmux/channel/unlisten";
    pub const MUX_CHANNEL_OPEN: &str = "_acpmux/channel/open";
    pub const MUX_CHANNEL_SEND: &str = "_acpmux/channel/send";
    pub const MUX_CHANNEL_CLOSE: &str = "_acpmux/channel/close";
    /// The peer leg of `open`: the opening daemon to the listening one.
    pub const MUX_CHANNEL_CONNECT: &str = "_acpmux/channel/connect";
    pub const MUX_CHANNEL_OPENED: &str = "_acpmux/channel/opened";
    pub const MUX_CHANNEL_DATA: &str = "_acpmux/channel/data";
    pub const MUX_CHANNEL_CLOSED: &str = "_acpmux/channel/closed";
    pub const MUX_PAIR_SET: &str = "_acpmux/pair_set";
    // From the owner's peer daemon only: a phone it vouched for (`_meta.acpmux.ownerPhone`) had
    // its Full-access setting turned off or was removed (`server/remote_guard.rs`).
    pub const MUX_OWNER_PHONE_CHANGED: &str = "_acpmux/owner_phone_changed";
    pub const MUX_PAIR_REDEEM: &str = "_acpmux/pair_redeem";
    // The person's vault on this machine (`crate::vault`, `server/vault.rs`).
    pub const MUX_VAULT_PULL: &str = "_acpmux/vault_pull";
    pub const MUX_VAULT_FORGET: &str = "_acpmux/vault_forget";
    pub const MUX_VAULT_STATUS: &str = "_acpmux/vault_status";
    // Notifications from acpmux to attached clients.
    pub const MUX_EVENT: &str = "_acpmux/event";
    /// A text chunk as a delta of the chat's last chunk event, to a client that asked
    /// (`initialize` `_meta.acpmux.chunkDeltas`, `server/chunk_deltas.rs`).
    pub const MUX_CHUNK: &str = "_acpmux/chunk";
    /// A followed chat's row changes since the last, `{sessionId, version, lastSeq, patches}`
    /// (`rows/`).
    pub const MUX_ROWS_PATCH: &str = "_acpmux/rows_patch";
    /// A followed chat's row changes went past what acpmux keeps: read a page again,
    /// `{sessionId, version, lastSeq}`.
    pub const MUX_ROWS_LAGGED: &str = "_acpmux/rows_lagged";
    /// A persisted session-to-session message, projected separately so chat clients can render
    /// incoming and outgoing bubbles without decoding the generic event stream.
    pub const MUX_MESSAGE: &str = "_acpmux/message";
    pub const MUX_SESSION_CHANGED: &str = "_acpmux/session_changed";
    /// A chat's row change as only what changed, to a connection that asked for it
    /// (`server/session_patch.rs`).
    pub const MUX_SESSION_PATCH: &str = "_acpmux/session_patch";
    /// A client that missed a chat's row asks for it whole again (`server/session_patch.rs`,
    /// version 2).
    pub const MUX_SESSION_RESYNC: &str = "_acpmux/session_resync";
    /// One peer's burst of row changes, to a watcher that asked for batches (`hub/list_guard.rs`
    /// `send_remote_batch`).
    pub const MUX_PEER_ROWS_CHANGED: &str = "_acpmux/peer_rows_changed";
    pub const MUX_PERMISSION_PENDING: &str = "_acpmux/permission_pending";
    /// To watchers when a harness profile source changed and the catalog
    /// reloaded: `{harnesses: string[], diagnostics}`.
    pub const MUX_HARNESSES_CHANGED: &str = "_acpmux/harnesses_changed";
    /// To local watchers when a new chat's start mode may have changed (a
    /// mode pick, a config reload): ask `_acpmux/start_mode` again. `{}`.
    pub const MUX_START_MODE_CHANGED: &str = "_acpmux/start_mode_changed";
    /// To a connection whose `_acpmux/attach` said `fill: true` (capability `autocloud-fill-v1`) for a chat whose folder is still
    /// filling (a Cloud seed's head-first checkout): `{sessionId, fill, _meta: {acpmux: {fill}}}`,
    /// 0..=100, on each change and a last 100 when it is whole (`server/fill.rs`, RFD 0139).
    pub const MUX_FILL: &str = "_acpmux/fill";
    /// To watchers on each change of a peer link's state: `{peer, state, lastSeen, error, at}`
    /// (`protocol/peer_state.rs`).
    pub const MUX_PEER_STATE_CHANGED: &str = "_acpmux/peer_state_changed";
    /// Sent to the prompting connection as soon as a `session/prompt` is
    /// recorded, before the turn ends: `{sessionId, promptId, turnId, queued}`.
    pub const MUX_PROMPT_ACCEPTED: &str = "_acpmux/prompt_accepted";
    /// Sent to the prompting connection when a `session/prompt` that asked to wait for its
    /// chat's link (`_meta.acpmux.waitForLink`) is held or kept for the link because the peer it
    /// lives on is down: `{sessionId, promptId, peer}`. It goes once the link is back
    /// (`server/peer_forward.rs` `wait_for_prompt_link`, `LinkWait`).
    pub const MUX_PROMPT_HELD: &str = "_acpmux/prompt_held";
    /// To a peer daemon's link, for a record of an attached session it is not sent live (an
    /// agent request or answer, `server/delivery.rs` `deliver`): `{sessionId, seq}`, so the owner's
    /// copy (`hub/peer_snapshot.rs`) continues past that seq instead of stopping there.
    pub const MUX_UNSENT: &str = "_acpmux/unsent";
    /// To the connection whose `session/cancel` notification was refused, which has no answer to
    /// read: `{sessionId, message, reason?, peer?}` (`server/requests/cancel_refused.rs`).
    pub const MUX_CANCEL_REFUSED: &str = "_acpmux/cancel_refused";
    /// To attached and watching clients when a background process starts or
    /// ends: `{process}` (`server/processes.rs`).
    pub const MUX_PROCESS_UPDATE: &str = "_acpmux/process_update";
}

#[cfg(test)]
mod bounded_tests {
    use super::*;

    /// A reply too large for one frame goes as the error reply for its id; a request or a
    /// notification that large is its sender's to fail. Neither goes out whole.
    #[test]
    fn a_message_too_large_for_one_frame_never_goes_out_whole() {
        let big = json!({"text": "x".repeat(MAX_MESSAGE_BYTES)});
        let reply = Message::ok(json!(7), big.clone()).bounded_line().unwrap();
        assert!(reply.len() < 1024, "{} bytes", reply.len());
        let Message::Response { id, error: Some(e), .. } = Message::parse(&reply).unwrap() else {
            panic!("not an error reply: {reply}");
        };
        assert_eq!(id, json!(7));
        assert_eq!(e.data.unwrap()["reason"], "message.too_large");
        assert!(Message::request(8, "session/prompt", big.clone()).bounded_line().is_err());
        assert!(Message::notification("_acpmux/event", big).bounded_line().is_err());
        let small = Message::ok(json!(9), json!({"ok": true}));
        assert_eq!(small.bounded_line().unwrap(), small.to_line());
    }

    /// `line_within` is `to_line` up to its cap, byte for byte, and nothing past it: a line one
    /// byte over is refused, and one of a frame and more is refused without being written whole.
    #[test]
    fn a_line_is_written_only_up_to_its_cap() {
        let reply = Message::ok(json!(1), json!({"text": "x".repeat(1000), "n": [1, 2, 3]}));
        let line = reply.to_line();
        assert_eq!(reply.line_within(line.len()).as_deref(), Some(line.as_str()));
        assert_eq!(reply.line_within(line.len() - 1), None);
        let big = Message::ok(json!(2), json!({"text": "x".repeat(2 * MAX_MESSAGE_BYTES)}));
        assert_eq!(big.line_within(MAX_MESSAGE_BYTES), None);
        let refused = big.bounded_line().unwrap();
        assert!(refused.contains("message.too_large"), "{refused}");
        assert!(refused.len() < 1024, "{} bytes", refused.len());
    }
}

#[cfg(test)]
mod borrowed_line_tests {
    use super::*;

    /// A notification written from borrowed params is the line its `Message` writes, byte for
    /// byte, and `WithKey` writes the params `set` would leave, keys sorted wherever it lands.
    #[test]
    fn a_borrowed_notification_line_is_the_messages_line() {
        let params =
            json!({"sessionId": "s", "seq": 4, "record": {"z": 1, "a": [1, 2]}, "zz": null});
        let line = notification_line_within("_acpmux/event", &params).unwrap();
        assert_eq!(line, Message::notification("_acpmux/event", params.clone()).to_line());
        let obj = params.as_object().unwrap();
        for key in ["a", "prev", "seq", "zzz", "sessionId"] {
            let value = json!(9);
            let mut set = params.clone();
            set[key] = value.clone();
            let with = WithKey { params: obj, key, value: &value };
            assert_eq!(
                notification_line_within("_acpmux/event", &with).unwrap(),
                Message::notification("_acpmux/event", set).to_line(),
                "{key}"
            );
        }
        let big = json!({"text": "x".repeat(MAX_MESSAGE_BYTES)});
        assert_eq!(notification_line_within("_acpmux/event", &big), None);
    }
}

#[cfg(test)]
mod line_tests {
    use super::*;
    use serde_json::json;

    /// `to_line` writes from borrowed fields the bytes `to_value` wrote, keys in
    /// the same order, so readers that compare lines byte for byte
    /// (`server/list_reply.rs`) see no change.
    #[test]
    fn a_line_is_the_bytes_of_the_value() {
        let error =
            RpcError { code: -32000, message: "no".into(), data: Some(json!({"b": 1, "a": 2})) };
        for message in [
            Message::request(1, "session/prompt", json!({"z": 1, "a": [1, 2]})),
            Message::notification("_acpmux/event", json!({"kind": "x"})),
            Message::Request { id: json!(5), method: "session/cancel".into(), params: None },
            Message::Notification { method: "_acpmux/ping".into(), params: None },
            Message::Response { id: json!(6), result: None, error: None },
            Message::ok(json!("id"), json!({"ok": true})),
            Message::ok(json!(2), Value::Null),
            Message::err(json!(3), error),
            Message::err(json!(4), RpcError::new(-1, "bare")),
        ] {
            assert_eq!(message.to_line(), format!("{}\n", message.to_value()), "{message:?}");
        }
    }
}
