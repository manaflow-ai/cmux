//! JSON-RPC 2.0 over NDJSON; messages stay `serde_json::Value` so extensions pass through.

use crate::no_panic::JsonExt;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// [`Message`] borrowed for [`Message::to_line`], keys sorted.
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
    /// Unknown peer: `data.reason` [`NO_PEER`] tells it from a down peer (`cli/new_relay.rs`).
    pub fn no_peer(name: &str) -> Self {
        Self::not_found(format!("no peer {name:?}"))
            .with_data(serde_json::json!({"reason": NO_PEER, "peer": name}))
    }
    /// Agent wait past deadline (cx-m5up); `data.wait` names it; retryable.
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

/// Per-message cap on every transport: app takes 32 MiB, daemon 64 MiB WS frames; 31 MiB
/// leaves envelope/relay room.
pub const MAX_MESSAGE_BYTES: usize = 31 << 20;

/// Answer wait on a connected (alive) peer, long enough for a busy one; a dead one closes sooner.
pub const ANSWER_WAIT: std::time::Duration = std::time::Duration::from_secs(30);

/// Counted size of a message cut off past the cap: cap + 1.
pub const OVER_CAP: usize = MAX_MESSAGE_BYTES + 1;

/// Max client reply line; lists page at this size with a cursor. Replies go in order, so
/// a big one stalls small ones: a 31 MB watch list made a prompt read "Not sent yet"
/// (2026-11-11). Detector: `server/reply_size_tests.rs`.
pub const REPLY_PAGE_BYTES: usize = 1 << 20;

impl RpcError {
    /// Over-cap message, not serialized whole to size it.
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

    /// Moves `value`'s fields, no copy (perf100: a copy per streamed delta).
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

    /// One JSON line from borrowed fields (no per-client param copy), keys sorted so bytes
    /// match `to_value().to_string()`; `server/list_reply.rs` relies on that.
    pub fn to_line(&self) -> String {
        let mut s =
            serde_json::to_string(&self.line()).unwrap_or_else(|_| self.to_value().to_string());
        s.push('\n');
        s
    }

    /// [`Self::to_line`] if ≤ `cap` bytes, else None, never serializing past `cap` (34 MB
    /// waste, 2026-11-11).
    pub fn line_within(&self, cap: usize) -> Option<String> {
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
        match serde_json::to_writer(&mut out, &self.line()) {
            Ok(()) => {
                out.buf.push(b'\n');
                // The buffer grew by doubling, so a big line holds up to twice its length, and the
                // outbound queue counts its length while it waits for a slow reader: 100 stalled
                // readers of a big chat held their 1 MB pages in 2 MiB blocks (the bigchat duress
                // leg's heap profile). Give the slack back before it is queued.
                if out.buf.capacity() - out.buf.len() > out.buf.len() / 8 {
                    out.buf.shrink_to_fit();
                }
                // serde_json writes UTF-8 only; a failure here would be a serde_json bug.
                String::from_utf8(out.buf).ok()
            }
            Err(error) if error.is_io() => None,
            // Borrowed form failed; try the value.
            Err(_) => Some(self.to_line()).filter(|line| line.len() <= cap),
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

    /// Line within [`MAX_MESSAGE_BYTES`]; else replies become their id's error, others `Err`(size).
    /// Near-cap counted (`wire_size.rs`).
    pub fn bounded_line(&self) -> Result<String, usize> {
        self.bounded_line_replying(None)
    }

    /// [`Self::bounded_line`] naming the request's method (`reply to <method>`); serialized
    /// only to the cap, past it [`OVER_CAP`].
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

/// `_acpmux/status` flag: counts and peers only (`Hub::list_counts`); old daemons ignore it.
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
    /// Session dot glyphs by id (`server/requests/signature.rs`), ≤512 `{sessionIds}`.
    pub const SESSION_SIGNATURE: &str = "session/signature";
    /// Scoped Cloud trigger chat ops; never the ordinary paths.
    pub const TRIGGER_CHAT_ENSURE: &str = "trigger/chat.ensure";
    pub const TRIGGER_CHAT_SEND: &str = "trigger/chat.send";
    pub const TRIGGER_CHAT_STATUS: &str = "trigger/chat.status";
    pub const SESSION_SET_MODE: &str = "session/set_mode";
    pub const SESSION_SET_MODEL: &str = "session/set_model";
    pub const SESSION_SET_CONFIG_OPTION: &str = "session/set_config_option";
    /// Toggle a chat tool (`hub/tools.rs`).
    pub const MUX_SET_TOOLS: &str = "_acpmux/set_tools";
    /// Set a chat's extra dirs (`hub/additional_dirs.rs`); agent restarts.
    pub const MUX_SET_DIRECTORIES: &str = "_acpmux/set_directories";
    /// New git project dir for a chat (`server/project_new.rs`).
    pub const MUX_PROJECT_NEW: &str = "_acpmux/project_new";
    /// Auto placement for a new chat (`server/place.rs`, `cmux_host_budget::place::decide`).
    pub const MUX_PLACE_CHAT: &str = "_acpmux/place_chat";
    /// Merge-back of a fork's work into its parent's checkout (`server/fork_merge.rs`, RFD 0168
    /// row 7): `{op: base|pack|apply, sessionId, ...}`.
    pub const MUX_FORK_MERGE: &str = "_acpmux/fork_merge";
    /// Reconnect one of a Claude Code chat's MCP servers (`hub/tools.rs`):
    /// `{sessionId, server}`.
    pub const MUX_MCP_RECONNECT: &str = "_acpmux/mcp/reconnect";
    pub const SESSION_UPDATE: &str = "session/update";
    pub const SESSION_REQUEST_PERMISSION: &str = "session/request_permission";
    pub const CANCEL_REQUEST: &str = "$/cancel_request";
    /// This connection's running and lately answered ids (`server/in_flight.rs` `states`),
    /// proving a slow answer is live (`direct.ts` `checkRequests`); never queued.
    pub const MUX_REQUEST_STATE: &str = "_acpmux/request_state";

    // acpmux extension namespace. Everything a plain ACP client does not need.
    pub const MUX_STATUS: &str = "_acpmux/status";
    /// Perf commentator (`perf_watch.rs`) and frame tally (`frame_tally.rs`) ops; local only.
    pub const MUX_PERF: &str = "_acpmux/perf";
    /// Caller request/byte stats (`caller_stats.rs`); local only.
    pub const MUX_CALLERS: &str = "_acpmux/callers";
    /// Felt-latency histograms (`cmux-felt`), last minute and since start; local only.
    pub const MUX_FELT_SNAPSHOT: &str = "_acpmux/felt_snapshot";
    /// v2 upgrade; its reply ends v1 and the stream turns framed v2.
    pub const MUX_V2: &str = "_acpmux/v2";
    /// Turns the unix connection into a hub-carrier pipe (`cmux_tui_service.rs`).
    pub const MUX_REMOTE_PIPE: &str = "_acpmux/remote.pipe";
    pub const MUX_SESSIONS: &str = "_acpmux/sessions";
    /// Only `usageStats` per chat (`hub/usage_answer.rs`), for Session Info.
    pub const MUX_USAGE: &str = "_acpmux/usage";
    /// Native relay's mode/guard tables; unix only.
    pub const MUX_WEB_MODES: &str = "_acpmux/web_modes";
    /// Rotate token (`hub/web_token.rs`); unix.
    pub const MUX_WEB_TOKEN_ROTATE: &str = "_acpmux/web_token_rotate";
    pub const MUX_HARNESSES: &str = "_acpmux/harnesses";
    /// Reload catalog configuration without touching existing sessions.
    pub const MUX_RELOAD_CONFIG: &str = "_acpmux/reload_config";
    pub const MUX_DEFAULTS: &str = "_acpmux/defaults";
    /// Client-only: emitted on the stream when the daemon closes.
    pub const MUX_DISCONNECTED: &str = "_acpmux/disconnected";
    /// `{sessionId, lastSeq, peer?}`: the chat's journal on its machine now ends at `lastSeq`,
    /// below records this daemon relayed before (a Cloud machine back from a hard stop lost what
    /// it had not synced yet, `store/durability.rs`). A client drops its records above `lastSeq`
    /// and reads the chat from there: the new records reuse those seqs (`peer.rs` `replay_chat`).
    pub const MUX_REWOUND: &str = "_acpmux/rewound";
    pub const MUX_PRESETS: &str = "_acpmux/presets";
    /// Read or update the effective prompt context for a session.
    pub const MUX_CONTEXT: &str = "_acpmux/context";
    /// Persist a cmux-added context override for the user or current project.
    pub const MUX_CONTEXT_OVERRIDE: &str = "_acpmux/context_override";
    pub const MUX_ATTACH: &str = "_acpmux/attach";
    pub const MUX_VIEW: &str = "_acpmux/view";
    pub const MUX_MARK_UNREAD: &str = "_acpmux/markUnread";
    /// Mark a chat read unshown (`hub/seen.rs`).
    pub const MUX_MARK_READ: &str = "_acpmux/markRead";
    /// Seen through a seq, forward only (`hub/seen.rs`).
    pub const MUX_SEEN: &str = "_acpmux/seen";
    /// Pin/unpin: synced `pin/<id>` edit.
    pub const MUX_PIN: &str = "_acpmux/pin";
    /// A person in an attached chat starts or stops typing (`hub/presence.rs`).
    pub const MUX_TYPING: &str = "_acpmux/typing";
    /// The owner's Live on or off (`hub/presence.rs`, RFD 0141 phase 1).
    pub const MUX_LIVE: &str = "_acpmux/live";
    /// Everyone Live on this daemon, as `cmux-presence` records.
    pub const MUX_LIVE_LIST: &str = "_acpmux/live_list";
    /// Who has a chat open and who types in it, to its attached connections.
    pub const MUX_PRESENCE: &str = "_acpmux/presence";
    /// Set shown rooms (`hub/presence.rs`, RFD 0141 phase 2).
    pub const MUX_ROOMS: &str = "_acpmux/rooms";
    /// A watched room's snapshot or delta.
    pub const MUX_ROOM: &str = "_acpmux/room";
    /// Followee or none (RFD 0141 phase 3).
    pub const MUX_FOLLOW: &str = "_acpmux/follow";
    /// A client's heartbeat for its person on one device (`hub/here.rs`).
    pub const MUX_HERE_BEAT: &str = "_acpmux/here/beat";
    /// Every person and agent on this machine now, across devices (`hub/here.rs`).
    pub const MUX_HERE: &str = "_acpmux/here";
    /// Synced edits a replica lacks (`hub/synced.rs`).
    pub const MUX_SYNC_PULL: &str = "_acpmux/sync/pull";
    /// Merge replica edits (`hub/synced.rs`).
    pub const MUX_SYNC_PUSH: &str = "_acpmux/sync/push";
    pub const MUX_DETACH: &str = "_acpmux/detach";
    pub const MUX_WATCH: &str = "_acpmux/watch";
    pub const MUX_RENAME: &str = "_acpmux/rename";
    /// Inherit dead/moved sessions (`hub/successors.rs`).
    pub const MUX_SUCCEED: &str = "_acpmux/succeed";
    /// Role addresses like `goal:SLUG` (`hub/successors.rs`).
    pub const MUX_ROLE: &str = "_acpmux/role";
    /// Name the caller's session (`hub/register.rs`); unix only.
    pub const MUX_REGISTER: &str = "_acpmux/register";
    /// Claude MCP polls its inbox deliveries (`claude_inbox_relay.rs`); unix only.
    pub const MUX_INBOX_RELAY: &str = "_acpmux/inbox_relay";
    pub const MUX_KILL: &str = "_acpmux/kill";
    /// Hibernate idle session; stays resumable (`hub/pause.rs`).
    pub const MUX_PAUSE: &str = "_acpmux/pause";
    /// Wake a hibernated session (`hub/pause.rs`).
    pub const MUX_WAKE: &str = "_acpmux/wake";
    /// Hold or release a chat (`hub/session_hold.rs`).
    pub const MUX_SESSION_HOLD: &str = "_acpmux/session_hold";
    /// Set or read the fleet hold (`hub/session_hold.rs`).
    pub const MUX_FLEET_HOLD: &str = "_acpmux/fleet_hold";
    pub const MUX_KEEP: &str = "_acpmux/keep";
    pub const MUX_WATCH_TAKE_OVER: &str = "_acpmux/watch_take_over";
    /// Hand off to a terminal; idle, it watches (`hub/release_to_watch.rs`).
    pub const MUX_RELEASE_TO_WATCH: &str = "_acpmux/release_to_watch";
    /// Stop a background subagent or workflow.
    pub const MUX_SUBAGENT_STOP: &str = "_acpmux/subagent_stop";
    /// A subagent's transcript page from Claude's files (`claude_stdio/agent_transcript.rs`).
    pub const MUX_SUBAGENT_TRANSCRIPT: &str = "_acpmux/subagent_transcript";
    /// Running and latest ended subagents from the hub tree (`hub/subagent_list.rs`).
    pub const MUX_SUBAGENT_LIST: &str = "_acpmux/subagents";
    /// Older turns paged from the Claude transcript (`hub/native_history.rs`).
    pub const MUX_NATIVE_HISTORY: &str = "_acpmux/native_history";
    /// All Claude workflows (`hub/workflow_index.rs`).
    pub const MUX_WORKFLOWS: &str = "_acpmux/workflows";
    /// The app pane's reply in place, checked and signed (`server/app_reply.rs`).
    pub const MUX_APP_REPLY: &str = "_acpmux/app_reply";
    pub const MUX_QUEUE_REMOVE: &str = "_acpmux/queue_remove";
    pub const MUX_QUEUE_EDIT: &str = "_acpmux/queue_edit";
    /// Owner runs a prompt awaiting them (`hub/queue_approve.rs`).
    pub const MUX_QUEUE_APPROVE: &str = "_acpmux/queue_approve";
    /// Owner drops a waiting prompt; it answers `queue.declined`.
    pub const MUX_QUEUE_DECLINE: &str = "_acpmux/queue_decline";
    /// A queued prompt's full text and blocks (`hub/queue_text.rs`); the list has 200-char previews.
    pub const MUX_QUEUE_TEXT: &str = "_acpmux/queue_text";
    /// A page of daemon-folded rows (`rows/`); `follow` streams `_acpmux/rows_patch`.
    pub const MUX_ROWS: &str = "_acpmux/rows";
    /// Owner reads a queued prompt whole before answering (`hub/queue_approve.rs`).
    pub const MUX_QUEUE_GET: &str = "_acpmux/queue_get";
    /// Adapter: stop the step to read waiting steers, keep the turn (`hub/queue_edit.rs`);
    /// `{interrupted}`.
    pub const MUX_STEP_NOW: &str = "_acpmux/step_now";
    /// Adapter: `{sessionId, promptId}` withdraws an unread steer (`hub/queue_edit.rs`
    /// `withdraw`) -> `{withdrawn}`; else an error.
    pub const MUX_STEER_WITHDRAW: &str = "_acpmux/steer_withdraw";
    /// An agent message's sender takes it back (`hub/withdraw.rs`).
    pub const MUX_PROMPT_WITHDRAW: &str = "_acpmux/prompt_withdraw";
    /// Inbox as one digest (`hub/inbox_digest.rs`).
    pub const MUX_INBOX_DIGEST: &str = "_acpmux/inbox_digest";
    /// `send --no-wait` (`hub/outbox.rs`).
    pub const MUX_SEND_QUEUE: &str = "_acpmux/send_queue";
    pub const MUX_SEND_STATUS: &str = "_acpmux/send_status";
    /// One-hop: `server/send_hop.rs`.
    pub const MUX_SEND_HOP: &str = "_acpmux/send_hop";
    /// Local socket: enqueue or read a mesh lifecycle control receipt.
    pub const MUX_MESH_CONTROL: &str = "_acpmux/mesh_control";
    /// Resume agent message pairs the runaway guard paused (`hub/agent_pairs.rs`).
    pub const MUX_AGENT_PAIR_RESUME: &str = "_acpmux/agent_pair_resume";
    /// Takeover (`hub/agent_hold.rs`).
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
    /// Config/state paths; Unix socket only.
    pub const MUX_SESSION_FILES: &str = "_acpmux/session_files";
    pub const MUX_EVENTS: &str = "_acpmux/events";
    /// A chat's newest agent replies, from its O(1) slot (`hub/reply_slot.rs`).
    pub const MUX_LAST_REPLIES: &str = "_acpmux/last_replies";
    /// Mac-lent `gh` runs a GitHub action; no credential (`github_broker.rs`).
    pub const MUX_GITHUB_ACTION: &str = "_acpmux/github_action";
    /// Lend/revoke cmux sign-in (`github_app_token.rs`); unix only.
    pub const MUX_GITHUB_APP_LEASE: &str = "_acpmux/github_app_lease";
    /// App's GitHub calls via App token or `gh` (`github_rest_op.rs`); person, unix only.
    pub const MUX_GITHUB_REST: &str = "_acpmux/github_rest";
    /// Durable inter-session mailbox: send, page/wait, and recipient-only ack.
    pub const MUX_MAIL_SEND: &str = "_acpmux/mail/send";
    pub const MUX_MAIL_READ: &str = "_acpmux/mail/read";
    pub const MUX_MAIL_WAIT: &str = "_acpmux/mail/wait";
    pub const MUX_MAIL_ACK: &str = "_acpmux/mail/ack";
    /// Durable team relay inbox (needs a hub).
    pub const MUX_TEAM_SEND: &str = "_acpmux/team/send";
    pub const MUX_TEAM_INBOX: &str = "_acpmux/team/inbox";
    pub const MUX_TEAM_READ: &str = "_acpmux/team/read";
    pub const MUX_TEAM_ACK: &str = "_acpmux/team/ack";
    /// Listen on another member's agent address.
    pub const MUX_TEAM_LISTEN: &str = "_acpmux/team/listen";
    /// RFD 0170 phase 1 directory views (`server/team_directory.rs`), per caller.
    pub const MUX_TEAM_NAVIGATOR: &str = "_acpmux/team/navigator";
    pub const MUX_TEAM_PICK: &str = "_acpmux/team/pick";
    pub const MUX_TEAM_SESSION_INFO: &str = "_acpmux/team/session_info";
    /// RFD 0170 phase 4 (`server/team_settings.rs`): customize (own/admin), `Open in cmux`.
    pub const MUX_TEAM_CUSTOMIZATION: &str = "_acpmux/team/customization";
    pub const MUX_TEAM_CUSTOMIZE: &str = "_acpmux/team/customize";
    pub const MUX_TEAM_HANDOFF: &str = "_acpmux/team/handoff";
    /// An image a session's prompt sent, by its id (`hub/prompt_images.rs`).
    pub const MUX_ATTACHMENT: &str = "_acpmux/attachment";
    /// A turn's before and after picture of the chat's page (`hub/turn_shots.rs`).
    pub const MUX_TURN_SHOTS: &str = "_acpmux/turn_shots";
    /// Page frames since a seq or now (`hub/turn_frames.rs`).
    pub const MUX_TURN_FRAMES: &str = "_acpmux/turn_frames";
    /// Wrap-up's allowlisted `cmux customize` (`customize_run.rs`).
    pub const MUX_CUSTOMIZE_RUN: &str = "_acpmux/customize_run";
    pub const MUX_PERMISSION_RESPOND: &str = "_acpmux/permission_respond";
    /// The signed app gives this launch's person key (`hub/person.rs`).
    pub const MUX_PERSON_ENROLL: &str = "_acpmux/person_enroll";
    /// Computer Use on a peer (`server/computer_use_relay.rs`).
    pub const MUX_COMPUTER_USE_CALL: &str = "_acpmux/computer_use_call";
    /// Other machines' Computer Use; local.
    pub const MUX_COMPUTER_USE_MACHINES: &str = "_acpmux/computer_use_machines";
    /// Whether Computer Use is on here (asked by a peer for its machine list).
    pub const MUX_COMPUTER_USE_STATE: &str = "_acpmux/computer_use_state";
    /// Remote file/command, local only (`server/machine_files_relay.rs`).
    pub const MUX_MACHINE_FILES_CALL: &str = "_acpmux/machine_files_call";
    /// Remote TCP ports, local only (`server/machine_ports_relay.rs`).
    pub const MUX_MACHINE_PORTS_CALL: &str = "_acpmux/machine_ports_call";
    /// Scoped key from the token's machine (`server/keys_relay.rs`).
    pub const MUX_KEYS_MINT: &str = "_acpmux/keys_mint";
    /// The person proof for this connection's challenge (`hub/person.rs`).
    pub const MUX_PERSON_PROVE: &str = "_acpmux/person_prove";
    pub const MUX_PERSON_HOLDS: &str = "_acpmux/person_holds";
    /// Explicit person-only controls for the daemon-owned embedded tailnet.
    pub const MUX_TAILNET_START: &str = "_acpmux/tailnet/start";
    pub const MUX_TAILNET_LOGIN: &str = "_acpmux/tailnet/login";
    pub const MUX_TAILNET_STATE: &str = "_acpmux/tailnet/state";
    pub const MUX_TAILNET_LOGOUT: &str = "_acpmux/tailnet/logout";
    /// Front's `cmux_tailnet_front::PlacementMessage` -> `PlacementReply`; local.
    pub const MUX_TAILNET_PLACEMENT: &str = "_acpmux/tailnet/placement";
    /// Key join (`tailnet/embedded_join.rs`, `JoinParams` v1).
    pub const MUX_TAILNET_JOIN: &str = "_acpmux/tailnet/join";
    /// The person's phones that may sign an allow (`hub/approvers.rs`).
    pub const MUX_APPROVERS_SET: &str = "_acpmux/approvers_set";
    /// App's workspace folders, where Web may also start sessions.
    pub const MUX_WORKSPACE_ROOTS_SET: &str = "_acpmux/workspace_roots_set";
    /// App: the NEXT sidebar's workspace source (`server/browser_workspaces.rs`).
    pub const MUX_BROWSER_WORKSPACE_SOURCE_SET: &str = "_acpmux/browser_workspace_source_set";
    /// Enrolled browser's view: `server/browser_workspaces.rs`.
    pub const MUX_BROWSER_WORKSPACES: &str = "_acpmux/browser_workspaces";
    /// App's last New Tab agent/model per folder (`newTab.lastPicks`); `_acpmux/harnesses` shares it.
    pub const MUX_NEW_CHAT_PICKS_SET: &str = "_acpmux/new_chat_picks_set";
    pub const MUX_APPROVERS: &str = "_acpmux/approvers";
    /// Own key for `host enroll` (`hub/mac_approvers.rs`).
    pub const MUX_MAC_APPROVER_SET: &str = "_acpmux/mac_approver_set";
    /// Macs here, own key; `reload` rereads.
    pub const MUX_MAC_APPROVERS: &str = "_acpmux/mac_approvers";
    pub const MUX_PERMISSION_GROUPS: &str = "_acpmux/permission_groups";
    pub const MUX_PERMISSION_GROUP_RESPOND: &str = "_acpmux/permission_group_respond";
    pub const MUX_PERMISSION_CHAT_REVOKE: &str = "_acpmux/permission_chat_revoke";
    pub const MUX_SET_POLICY: &str = "_acpmux/set_policy";
    pub const MUX_SET_RULES: &str = "_acpmux/set_rules";
    /// `hub/turn_cap.rs`: `turnCapMs` set (0 off), null clear, none read.
    pub const MUX_SET_TURN_CAP: &str = "_acpmux/set_turn_cap";
    pub const AGENT_SESSION_TURN_PREPARE: &str = "agent-session-turn-prepare";
    pub const AGENT_SESSION_TURN_ABANDON: &str = "agent-session-turn-abandon";
    /// A chat's inbox threads (`hub/inbox.rs`): `{sessionId}`.
    pub const MUX_INBOX_THREADS: &str = "_acpmux/inbox_threads";
    /// One inbox thread's messages: `{sessionId, threadId, markRead?}`.
    pub const MUX_INBOX_THREAD: &str = "_acpmux/inbox_thread";
    /// Reply `{sessionId, threadId, text}`.
    pub const MUX_INBOX_REPLY: &str = "_acpmux/inbox_reply";
    /// Bind a surge thread to its recipient.
    pub const MUX_INBOX_SUBSCRIPTION_SET: &str = "_acpmux/inbox_subscription_set";
    /// Remove a surge thread binding: `{sessionId, threadId}`.
    pub const MUX_INBOX_SUBSCRIPTION_REMOVE: &str = "_acpmux/inbox_subscription_remove";
    /// List active surge thread bindings: `{sessionId}`.
    pub const MUX_INBOX_SUBSCRIPTIONS: &str = "_acpmux/inbox_subscriptions";
    pub const MUX_TAG: &str = "_acpmux/tag";
    /// `acpmux session detach` (`hub/lane_reports.rs`): stop reporting turns to the starter
    /// and drop `lane.reportsTo`.
    pub const MUX_DETACH_PARENT: &str = "_acpmux/detach_parent";
    /// Archive (`archived: true`)/Unarchive: the `archived` tag, ms-valued.
    pub const MUX_ARCHIVE: &str = "_acpmux/archive";
    /// In grace (`hub/soft_delete.rs`): id or name -> `undeleted: true`.
    pub const MUX_UNDELETE: &str = "_acpmux/undelete";
    /// In grace (`hub/soft_delete.rs`): `deletedAt`, `restorableUntil`.
    pub const MUX_DELETED: &str = "_acpmux/deleted";
    /// New side chat: `side` tag on fork `sessionId` = `chat`; off lists.
    pub const MUX_SIDE: &str = "_acpmux/side";
    pub const MUX_WAIT: &str = "_acpmux/wait";
    pub const MUX_WATCH_ADD: &str = "_acpmux/watch_add";
    pub const MUX_WATCH_LS: &str = "_acpmux/watch_ls";
    pub const MUX_WATCH_RM: &str = "_acpmux/watch_rm";
    /// Start the agent children for the most recent project sessions.
    pub const MUX_WARM: &str = "_acpmux/warm";
    /// Debounced hidden session for the pane's next harness.
    pub const MUX_PREWARM: &str = "_acpmux/prewarm";
    /// A new chat's permission mode (`hub/start_mode.rs`); read only.
    pub const MUX_START_MODE: &str = "_acpmux/start_mode";
    pub const MUX_HISTORY: &str = "_acpmux/history";
    /// `acpmux last`, one reply built at the log (`server/requests/last.rs`).
    pub const MUX_LAST: &str = "_acpmux/last";
    /// AND, newest first (`session_search.rs`).
    pub const MUX_SESSION_SEARCH: &str = "_acpmux/session_search";
    /// Agent tree CPU/memory (`server/requests/session_resources.rs`).
    pub const MUX_SESSION_RESOURCES: &str = "_acpmux/session_resources";
    /// Read-only pages and find for a terminal pane's exact provider session.
    pub const MUX_CHAT_TRANSCRIPT_PAGE: &str = "_acpmux/chat_transcript_page";
    pub const MUX_CHAT_TRANSCRIPT_FIND: &str = "_acpmux/chat_transcript_find";
    /// All-log stats (`stats.rs`); unix socket only, never WebSocket.
    pub const MUX_STATS: &str = "_acpmux/stats";
    /// Scorecard (`scorecard.rs`): leo-units per settled PR, steering, first-result time by feature; local.
    pub const MUX_SCORECARD: &str = "_acpmux/scorecard";
    /// RFD 0161 cache-prefix replay, no model (`scorecard_replay.rs`); local.
    pub const MUX_SCORECARD_REPLAY: &str = "_acpmux/scorecard_replay";
    /// Cost per session/ws/repo/PR/day/person/vendor/model/account (`hub/ledger`); local.
    pub const MUX_LEDGER: &str = "_acpmux/ledger";
    /// Team spend via `GET /v1/usage/audit` (`server/chats/team_audit.rs`); local only.
    pub const MUX_TEAM_AUDIT: &str = "_acpmux/team_audit";
    /// Stop+delete a workspace's chats; unix (`server/chats/workspace_purge.rs`).
    pub const MUX_WORKSPACE_PURGE: &str = "_acpmux/workspace_purge";
    /// Pending asks, unreviewed PRs, all hosts (`hub/review_queue.rs`); local/app, peer: own.
    pub const MUX_REVIEW_QUEUE: &str = "_acpmux/review_queue";
    /// Review brief: aims, drops, doubts, beside log (`review_brief.rs`); local/app.
    pub const MUX_REVIEW_BRIEF: &str = "_acpmux/review_brief";
    /// Paused files, no wake (`server/paused_files.rs`, RFD 0144); person.
    pub const MUX_PAUSED_FILES: &str = "_acpmux/paused_files";
    /// Verdict to the audit trail (`hub/audit_entries.rs`); local/app.
    pub const MUX_REVIEW_VERDICT: &str = "_acpmux/review_verdict";
    /// Local/app only: `hub/audit_log.rs`.
    pub const MUX_AUDIT: &str = "_acpmux/audit";
    /// Read or replace the unsent composer text for one session.
    pub const MUX_DRAFT_GET: &str = "_acpmux/draft_get";
    pub const MUX_DRAFT_SET: &str = "_acpmux/draft_set";
    pub const MUX_COMPOSER_SET: &str = "_acpmux/composer_set";
    pub const MUX_COMPOSERS: &str = "_acpmux/composers";
    pub const MUX_BOOKMARK_GET: &str = "_acpmux/bookmark_get";
    pub const MUX_BOOKMARK_SET: &str = "_acpmux/bookmark_set";
    /// Saved prompts, plus settings' read-only ones (`prompts.rs`).
    pub const MUX_PROMPTS_LIST: &str = "_acpmux/prompts_list";
    pub const MUX_PROMPTS_SAVE: &str = "_acpmux/prompts_save";
    pub const MUX_PROMPTS_DELETE: &str = "_acpmux/prompts_delete";
    /// Composer stash, a short stack per chat (`stash.rs`); drop once restored.
    pub const MUX_STASH_LIST: &str = "_acpmux/stash_list";
    pub const MUX_STASH_PUSH: &str = "_acpmux/stash_push";
    pub const MUX_STASH_GET: &str = "_acpmux/stash_get";
    pub const MUX_STASH_DROP: &str = "_acpmux/stash_drop";
    pub const MUX_STASH_MOVE: &str = "_acpmux/stash_move";
    /// Offer reply, `server/memory_inbox.rs`.
    pub const MUX_MEMORY_RESOLVE: &str = "_acpmux/memory_resolve";
    /// Carried memory, proposals (`agent_home.rs`).
    pub const MUX_AGENT_HOME: &str = "_acpmux/agent_home";
    /// The person's Accept or Drop of carried-memory proposals, one or a batch.
    pub const MUX_AGENT_HOME_RESOLVE: &str = "_acpmux/agent_home_resolve";
    /// Made once: `server/prompt_coach.rs`.
    pub const MUX_PROMPT_COACH: &str = "_acpmux/prompt_coach";
    /// Person-facing PR chip reads, scoped to the session's checked-out branch.
    pub const MUX_PULL_REQUEST_ACTION: &str = "_acpmux/pull_request_action";
    pub const MUX_ASK: &str = "_acpmux/ask";
    /// `/btw` (`hub/btw.rs`): read-only cheap side chat; returns its id now.
    pub const MUX_BTW: &str = "_acpmux/btw";
    pub const MUX_SCHEMA: &str = "_acpmux/schema";
    /// The protocol IR this daemon was built with (`protocol::ir()`).
    pub const MUX_PROTOCOL: &str = "_acpmux/protocol";
    pub const MUX_EXPORT: &str = "_acpmux/export";
    pub const MUX_IMPORT: &str = "_acpmux/import";
    /// Saved on chat's host (`hub/file_uploads.rs`).
    pub const MUX_FILE_PUT: &str = "_acpmux/file_put";
    pub const MUX_FILE_PUT_BEGIN: &str = "_acpmux/file_put_begin";
    pub const MUX_FILE_PUT_CHUNK: &str = "_acpmux/file_put_chunk";
    pub const MUX_FILE_PUT_FINISH: &str = "_acpmux/file_put_finish";
    pub const MUX_FILE_PUT_CANCEL: &str = "_acpmux/file_put_cancel";
    pub const MUX_FILE_PUT_STATUS: &str = "_acpmux/file_put_status";
    /// Pinned/starred uploads skip age cap (`hub/file_uploads/store.rs`).
    pub const MUX_UPLOADS_KEEP: &str = "_acpmux/uploads_keep";
    /// Binary: `server/upload_frames.rs`.
    pub const MUX_FILE_PUT_DATA: &str = "_acpmux/file_put_data";
    pub const MUX_DISPATCH: &str = "_acpmux/dispatch";
    pub const MUX_STEER: &str = "_acpmux/steer";
    pub const MUX_BRIEFS: &str = "_acpmux/briefs";
    pub const MUX_REPORT: &str = "_acpmux/report";
    /// Local brief, tasks: `hub/tasks.rs`.
    pub const MUX_TASK_NEW: &str = "_acpmux/task_new";
    pub const MUX_TASKS: &str = "_acpmux/tasks";
    /// Link/id/name lookup: `hub/locate.rs`.
    pub const MUX_RESOLVE: &str = "_acpmux/resolve";
    /// Same files/topic/branch/dir: `hub/touched.rs`, `touched_files.rs`.
    pub const MUX_WHO_ELSE: &str = "_acpmux/who_else";
    /// Flags 1-minute fanouts (`send_fanout.rs`); refuses nothing.
    pub const MUX_SEND_FANOUT: &str = "_acpmux/send_fanout";
    /// Read at host: `hub/media_read.rs`.
    pub const MUX_MEDIA_OPEN: &str = "_acpmux/media_open";
    pub const MUX_MEDIA_RANGE: &str = "_acpmux/media_range";
    pub const MUX_SHUTDOWN: &str = "_acpmux/shutdown";
    /// Hold the systemd watchdog across a VM pause (`daemon/watchdog.rs`); local only.
    pub const MUX_WATCHDOG_HOLD: &str = "_acpmux/watchdog_hold";
    /// `dhat-heap`: profile now (`heap_profile.rs`); `sample`: any build, by site
    /// (`heap_sample.rs`, `acpmux daemon heap-dump`). Local only.
    pub const MUX_HEAP_PROFILE: &str = "_acpmux/heap_profile";
    /// Fork a session through its latest completed turn (`server/fork_through.rs`).
    pub const ACP_SESSION_FORK: &str = "acp.session.fork";
    /// `crate::trust`: agent levels, own verdict; `set` skips agent files.
    pub const ACP_TRUST_GET: &str = "acp.trust.get";
    pub const ACP_TRUST_SET: &str = "acp.trust.set";
    /// "Enable harness": prompt, or confirm its `sha256`; unix/app (BRING-YOUR-OWN-HARNESS H4).
    pub const MUX_HARNESS_ENABLE: &str = "_acpmux/harness_enable";
    /// `cmux harness disable`: undo `_acpmux/harness_enable`; same callers.
    pub const MUX_HARNESS_DISABLE: &str = "_acpmux/harness_disable";
    // BRING-YOUR-OWN-HARNESS H2, harness_admin.rs: add/doctor unix; rest +app; no Web/peer.
    pub const MUX_HARNESS_ADD: &str = "_acpmux/harness/add";
    pub const MUX_HARNESS_REMOVE: &str = "_acpmux/harness/remove";
    pub const MUX_HARNESS_RESTORE: &str = "_acpmux/harness/restore";
    pub const MUX_HARNESS_DOCTOR: &str = "_acpmux/harness/doctor";
    /// `{id, key, value}`: secret to the system store; never echoed; unix only.
    pub const MUX_HARNESS_SECRET_SET: &str = "_acpmux/harness/secret/set";
    /// Icon: `{id, icon}`, `{id, data, ext}` or `{id, clear: true}`; unix/Settings, not Web/peer.
    pub const MUX_HARNESS_ICON: &str = "_acpmux/harness/icon";
    /// The ACP Registry's agents and how each can start here.
    pub const MUX_REGISTRY: &str = "_acpmux/registry";
    /// hq #1875, `hub/health_view.rs`; unix/app.
    pub const MUX_HARNESS_HEALTH: &str = "_acpmux/harness/health";
    /// Agent CLI sign-in (`agent_login.rs`): unix, app, owner's peer.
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
    /// Local; registries only, runs no CLI.
    pub const MUX_HARNESS_INVENTORY_REFRESH: &str = "_acpmux/harness/inventory/refresh";
    pub const MUX_HARNESS_UPDATE_PLAN: &str = "_acpmux/harness/update/plan";
    pub const MUX_HARNESS_UPDATE_PREPARE: &str = "_acpmux/harness/update/prepare";
    /// Full cache swap to local subscribers.
    pub const MUX_HARNESS_INVENTORY: &str = "_acpmux/harness_inventory";
    /// Naming completion on user's login (hq#1957, `crate::complete`); no session/tools/MCP/hooks; unix.
    pub const MUX_COMPLETE: &str = "_acpmux/complete";
    /// Hunk line by hash (`crate::hunk_summary`); miss: `_acpmux/complete`. Unix.
    pub const MUX_HUNK_SUMMARY: &str = "_acpmux/hunk_summary";
    /// Update Everything (cx-1mbnu; `hub/health_view.rs`): no-sudo; unix.
    pub const MUX_HARNESS_UPDATE: &str = "_acpmux/harness/update";
    /// Update Everything: relaunch live sessions (`hub/route_switch.rs`); unix.
    pub const MUX_SESSIONS_RESTART_HARNESS: &str = "_acpmux/sessions/restart_harness";
    // ROUTES R1-R3 (server/routes.rs): add/edit/remove/restore: unix; rest +app; no Web/peer.
    pub const MUX_ROUTE_LIST: &str = "_acpmux/route/list";
    pub const MUX_ROUTE_SHOW: &str = "_acpmux/route/show";
    pub const MUX_ROUTE_ADD: &str = "_acpmux/route/add";
    pub const MUX_ROUTE_EDIT: &str = "_acpmux/route/edit";
    pub const MUX_ROUTE_REMOVE: &str = "_acpmux/route/remove";
    pub const MUX_ROUTE_RESTORE: &str = "_acpmux/route/restore";
    pub const MUX_ROUTE_TEST: &str = "_acpmux/route/test";
    pub const MUX_ROUTE_DEFAULT_SET: &str = "_acpmux/route/default.set";
    pub const MUX_CHAT_ROUTE_SET: &str = "_acpmux/chat/route.set";
    // server/accounts.rs: logins and routability; list +app, set unix; no Web/peer.
    pub const MUX_ACCOUNTS: &str = "_acpmux/accounts";
    pub const MUX_ACCOUNT_SET: &str = "_acpmux/account/set";
    pub const MUX_ACCOUNT_USAGE: &str = "_acpmux/account/usage";
    // Codex/Claude/GitHub sign-in/add/switch/remove (server/account_sign_in.rs); unix/app.
    pub const MUX_ACCOUNT_SIGN_IN: &str = "_acpmux/account/sign_in";
    pub const MUX_ACCOUNT_SIGN_IN_FINISH: &str = "_acpmux/account/sign_in.finish";
    pub const MUX_ACCOUNT_SIGN_IN_CANCEL: &str = "_acpmux/account/sign_in.cancel";
    pub const MUX_ACCOUNT_SWITCH: &str = "_acpmux/account/switch";
    pub const MUX_ACCOUNT_REMOVE: &str = "_acpmux/account/remove";
    /// CLI logout (`gh auth logout`); row stays.
    pub const MUX_ACCOUNT_SIGN_OUT: &str = "_acpmux/account/sign_out";
    /// Onboarding: installed + signed in?
    pub const MUX_ACCOUNT_READINESS: &str = "_acpmux/account/readiness";
    // Connections, ordered ways to pay (server/connections.rs, cmux-tui/docs/model-connections.md);
    // list +app, writes/ChatGPT unix.
    pub const MUX_CONNECTIONS: &str = "_acpmux/connections";
    pub const MUX_CONNECTIONS_ORDER_SET: &str = "_acpmux/connections/order.set";
    pub const MUX_CONNECTIONS_SPREAD_SET: &str = "_acpmux/connections/spread.set";
    pub const MUX_CONNECTIONS_REMOVE: &str = "_acpmux/connections/remove";
    pub const MUX_CONNECTIONS_KEY_ADD: &str = "_acpmux/connections/key.add";
    /// Pre-`key.add` check by key ref.
    pub const MUX_CONNECTIONS_KEY_CHECK: &str = "_acpmux/connections/key.check";
    /// `{account, label, secret}` into Keychain `cmux-model-key`/ACCOUNT trusting
    /// acpmux not `/usr/bin/security`. Unix.
    pub const MUX_CONNECTIONS_SECRET_STORE: &str = "_acpmux/connections/secret.store";
    /// Undo `secret.store` on a refused add.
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
    /// CI, env-gated: auth.json `chatgpt-plan`.
    pub const MUX_CONNECTIONS_CHATGPT_IMPORT: &str = "_acpmux/connections/chatgpt.import";
    pub const MUX_CONNECTIONS_CLAUDE_TOKEN_ADD: &str = "_acpmux/connections/claude_token.add";
    /// Daemon runs `claude setup-token`.
    pub const MUX_CONNECTIONS_CLAUDE_TOKEN_BEGIN: &str = "_acpmux/connections/claude_token.begin";
    pub const MUX_CONNECTIONS_CLAUDE_TOKEN_WAIT: &str = "_acpmux/connections/claude_token.wait";
    pub const MUX_CONNECTIONS_CLAUDE_TOKEN_CODE: &str = "_acpmux/connections/claude_token.code";
    pub const MUX_CONNECTIONS_CLAUDE_TOKEN_CANCEL: &str = "_acpmux/connections/claude_token.cancel";
    /// Cloud cred per launch (Revision 2).
    pub const MUX_CONNECTIONS_CREDENTIAL: &str = "_acpmux/connections/credential";
    /// `ConnectionsState` to local watchers.
    pub const MUX_CONNECTIONS_CHANGED: &str = "_acpmux/connections.changed";
    /// Create a fix chat from a GitHub issue URL (`{url, cwd?}`).
    pub const CHAT_FIX_FROM_LINK: &str = "chat.fix_from_link";
    pub const CHAT_FIX_FROM_LINK_PREPARE: &str = "chat.fix_from_link.prepare";
    // Cross-harness reviewed handoff (hub/handoff.rs).
    pub const MUX_HANDOFF_PREPARE: &str = "_acpmux/handoff_prepare";
    pub const MUX_HANDOFF_GET: &str = "_acpmux/handoff_get";
    pub const MUX_HANDOFF_DRAFT: &str = "_acpmux/handoff_draft";
    pub const MUX_HANDOFF_START: &str = "_acpmux/handoff_start";
    pub const MUX_HANDOFF_DISCARD: &str = "_acpmux/handoff_discard";
    /// `hub/secrets.rs`: `secret_submit` answers; `secret_run` spends the ref.
    pub const MUX_SECRET_REQUEST: &str = "_acpmux/secret_request";
    pub const MUX_SECRET_SUBMIT: &str = "_acpmux/secret_submit";
    pub const MUX_SECRET_RUN: &str = "_acpmux/secret_run";
    /// Per-chat secrets (`chat_secrets.rs`), `ttlSeconds?`, person's; agent restarts.
    /// Memory only, never written or echoed.
    pub const MUX_CHAT_SECRETS_SET: &str = "_acpmux/chat_secrets_set";
    /// `{sessionId, cleared, applied}`; person.
    pub const MUX_CHAT_SECRETS_CLEAR: &str = "_acpmux/chat_secrets_clear";
    /// Names and `expiresInSeconds`, never values.
    pub const MUX_CHAT_SECRETS_LIST: &str = "_acpmux/chat_secrets_list";
    /// Root run (`hub/elevation.rs`): password via `secret_submit`; daemon sudoes.
    pub const MUX_ELEVATION_REQUEST: &str = "_acpmux/elevation_request";
    /// `hub/mcp_connect.rs`; only the person answers.
    pub const MUX_MCP_CONNECT_REQUEST: &str = "_acpmux/mcp_connect_request";
    pub const MUX_MCP_CONNECT_ANSWER: &str = "_acpmux/mcp_connect_answer";
    /// Parallel chat chip (`hub/offers.rs`); see `offer_respond`.
    pub const MUX_OFFER_SESSION: &str = "_acpmux/offer_session";
    pub const MUX_OFFER_RESPOND: &str = "_acpmux/offer_respond";
    /// Parallel model races owned by the parent session.
    pub const MUX_RACE_START: &str = "_acpmux/race/start";
    pub const MUX_RACE_LIST: &str = "_acpmux/race/list";
    pub const MUX_RACE_GET: &str = "_acpmux/race/get";
    pub const MUX_RACE_CANCEL: &str = "_acpmux/race/cancel";
    pub const MUX_RACE_STATS: &str = "_acpmux/race/stats";
    /// `hub/subsessions.rs`, `server/subsessions.rs`; caller by token.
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
    /// Rules by key (`forum.rs`, `hub/forum.rs`, `server/forum.rs`).
    pub const MUX_FORUM_ANNOUNCE: &str = "_acpmux/forum/announce";
    pub const MUX_FORUM_RULES: &str = "_acpmux/forum/rules";
    pub const MUX_FORUM_ACK: &str = "_acpmux/forum/ack";
    /// Team hosted forum threads (`hub/forum_hosted.rs`).
    pub const MUX_FORUM_POST: &str = "_acpmux/forum/post";
    pub const MUX_FORUM_REPLY: &str = "_acpmux/forum/reply";
    pub const MUX_FORUM_SEARCH: &str = "_acpmux/forum/search";
    /// Background-process registry (`hub/processes.rs`), one chat's or all.
    pub const MUX_PROCESS_LIST: &str = "_acpmux/process/list";
    pub const MUX_PROCESS_TAIL: &str = "_acpmux/process/tail";
    pub const MUX_PROCESS_KILL: &str = "_acpmux/process/kill";
    /// Ctrl-B: background running work. Claude Code only.
    pub const MUX_PROCESS_BACKGROUND: &str = "_acpmux/process/background";
    /// `acpmux ps --json` (`cli/process_census.rs`, `server/processes.rs`); read-only, local.
    pub const MUX_PROCESS_CENSUS: &str = "_acpmux/process/census";
    /// Daemon-owned background tasks (`hub/bg_tasks.rs`).
    pub const MUX_BG_START: &str = "_acpmux/bg/start";
    pub const MUX_BG_LIST: &str = "_acpmux/bg/list";
    pub const MUX_BG_OUTPUT: &str = "_acpmux/bg/output";
    pub const MUX_BG_STOP: &str = "_acpmux/bg/stop";
    /// `parked_wait.rs`: a tool call's wait (`wakeAt`) to the platform and back.
    pub const MUX_WAIT_PARK: &str = "_acpmux/wait/park";
    pub const MUX_WAIT_UNPARK: &str = "_acpmux/wait/unpark";
    /// Move wait handoff, `version: 1` (`server/bg_rearm.rs`, `rearm.rs`): `waits` re-arm with
    /// remaining deadlines, `release: [id]` stops them. Person/peer; forwarded to host.
    pub const MUX_BG_REARM: &str = "_acpmux/bg/rearm";
    /// "Run on a bigger machine" (`server/run_elsewhere.rs`): plan, then start there.
    pub const MUX_RUN_ELSEWHERE_PLAN: &str = "_acpmux/run_elsewhere/plan";
    pub const MUX_RUN_ELSEWHERE_START: &str = "_acpmux/run_elsewhere/start";
    /// Agent-set goal: `hub/goal_tools.rs`, `generic_goal.rs`.
    pub const MUX_GOAL_SET: &str = "_acpmux/goal/set";
    pub const MUX_GOAL_UPDATE: &str = "_acpmux/goal/update";
    pub const MUX_GOAL_GET: &str = "_acpmux/goal/get";
    /// Outline, range digest or seq record (`server/history.rs`).
    pub const MUX_HISTORY_READ: &str = "_acpmux/history/read";
    /// `hub/surgery.rs`: mask old tool output, resume; no model call.
    pub const MUX_SURGERY: &str = "_acpmux/surgery";
    /// Plan build: here, worktree or two agents (`hub/plan_build.rs`).
    pub const MUX_PLAN_BUILD: &str = "_acpmux/plan/build";
    pub const MUX_PLAN_COMPARE: &str = "_acpmux/plan/compare";
    pub const MUX_PLAN_KEEP: &str = "_acpmux/plan/keep";
    /// The one GitHub PR poller (`pr_poller.rs`): `{repo, pr}` -> `{pr, poller}`; wait adds
    /// `{timeoutSecs?, until?}`.
    pub const MUX_GITHUB_PR_STATE: &str = "_acpmux/github/pr_state";
    pub const MUX_GITHUB_PR_WAIT: &str = "_acpmux/github/pr_wait";
    /// `Poller::get`: `{path, freshSecs?}` -> `{data, poller}`.
    pub const MUX_GITHUB_READ: &str = "_acpmux/github/read";
    /// Local caller's `gh` write, own token, metered vs GitHub's secondary limits
    /// (`server/github_write.rs`).
    pub const MUX_GITHUB_WRITE: &str = "_acpmux/github/write";
    /// Worktree cleanup (`server/worktrees.rs`).
    pub const MUX_WORKTREE_REPORT: &str = "_acpmux/worktree/report";
    pub const MUX_WORKTREE_CLEAN: &str = "_acpmux/worktree/clean";
    pub const MUX_WORKTREE_RESTORE: &str = "_acpmux/worktree/restore";
    /// Compact closed chats' event logs (`hub/retention.rs`).
    pub const MUX_RETENTION: &str = "_acpmux/retention";
    /// Delete old chats' history (`hub/history_delete.rs`), hidden for the undo window then
    /// purged. `{deleted: true}` lists them; `{restore: id}` undoes.
    pub const MUX_HISTORY_DELETE: &str = "_acpmux/history_delete";
    /// Offload old cold-archived chats to cloud history (`hub/cloud_offload.rs`).
    pub const MUX_HISTORY_OFFLOAD: &str = "_acpmux/history_offload";
    /// One lifecycle pass now (`hub/session_lifecycle.rs`); `{restore: ID}` unarchives a chat
    /// and rehydrates its log here.
    pub const MUX_LIFECYCLE: &str = "_acpmux/lifecycle";
    /// Read-only cloud copies of Claude/Codex transcripts (`hub/transcript_offload.rs`).
    pub const MUX_TRANSCRIPT_OFFLOAD: &str = "_acpmux/transcript_offload";
    /// Cold-archive a chat (`hub/cold_archive.rs`); `archived: false` restores it.
    pub const MUX_COLD_ARCHIVE: &str = "_acpmux/cold_archive";
    /// Auto mode for a chat (`auto_session/surface.rs`): `mode` `local`, `auto` or `cloud`.
    pub const MUX_AUTO_SESSION_SET: &str = "_acpmux/auto_session/set";
    /// Move an Auto chat now; a Cloud refusal is the error, in plain words.
    pub const MUX_AUTO_SESSION_MOVE: &str = "_acpmux/auto_session/move";
    /// Move a chat between Local, Cloud and AutoCloud (`chat_place.rs`). `moving`: the Cloud
    /// took it. A chat's own agent may only make moves `chat_place::consent` allows.
    pub const MUX_CHAT_MOVE: &str = "_acpmux/chat_move";
    /// Changes set aside on a Cloud takeover: `show`, `apply` or `discard`.
    pub const MUX_AUTO_SESSION_LEFTOVER: &str = "_acpmux/auto_session/leftover";
    /// After sleep: Auto chats ask Cloud first.
    pub const MUX_AUTO_SESSION_WAKE: &str = "_acpmux/auto_session/wake";
    /// Read-only Cloud events of a chat another holder runs (`runtime/projection.rs`).
    pub const MUX_AUTO_SESSION_TRANSCRIPT: &str = "_acpmux/auto_session/transcript";
    // Pairing (`crate::pairing`, `server/pairing.rs`).
    pub const MUX_PAIR_TICKET_NEW: &str = "_acpmux/pair_ticket_new";
    pub const MUX_PAIR_LIST: &str = "_acpmux/pair_list";
    pub const MUX_PAIR_REVOKE: &str = "_acpmux/pair_revoke";
    pub const MUX_PAIR_ISSUE: &str = "_acpmux/pair_issue";
    pub const MUX_MACHINE_CONSENT_SET: &str = "_acpmux/machine_consent_set";
    pub const MUX_MACHINE_CONSENT_REFUSED: &str = "_acpmux/machine_consent_refused";
    /// Remote Control/Screen status (`server/consent_grant.rs`); local person only.
    pub const MUX_CONSENT_REMOTE_STATUS: &str = "_acpmux/consent_remote_status";
    /// Carries an app-signed grant there.
    pub const MUX_CONSENT_REMOTE_SET: &str = "_acpmux/consent_remote_set";
    /// Grantee: pin or unpin the ask's key.
    pub const MUX_CONSENT_GRANTOR_TRUST: &str = "_acpmux/consent_grantor_trust";
    /// Account-wide (`*`) grant from this app key, to every machine.
    pub const MUX_CONSENT_ACCOUNT_SET: &str = "_acpmux/consent_account_set";
    /// Enroll window; gathers app and peer keys.
    pub const MUX_CONSENT_TRUST_REFRESH: &str = "_acpmux/consent_trust_refresh";
    /// Whether the app may skip its per-connect prompt for this account's hub viewer.
    pub const MUX_CONSENT_SCREEN_AUTO: &str = "_acpmux/consent_screen_auto";
    pub const MUX_MACHINE_CONSENT_GET: &str = "_acpmux/machine_consent_get";
    /// What `acpmux share-host status` prints. Local socket only.
    pub const MUX_SHARE_HOST_STATUS: &str = "_acpmux/share_host_status";
    /// The person's other machines' workspace routes (`machine_routes.rs`). Local only.
    pub const MUX_MACHINE_ROUTES: &str = "_acpmux/machine_routes";
    /// Test circuit to a machine, New Workspace's first ask: its person approves once.
    pub const MUX_MACHINE_ROUTE_PROBE: &str = "_acpmux/machine_route_probe";
    /// Hub carrier echo round trips to another machine (`server/machine_routes.rs`), with
    /// p50/p95/p99. Local socket only.
    pub const MUX_MACHINE_ECHO: &str = "_acpmux/machine_echo";
    /// Sign-in enrolls this machine (`server/machine_enroll.rs`). Local only.
    pub const MUX_MACHINE_ENROLL: &str = "_acpmux/machine_enroll";
    /// Adds a machine reached by key-only ssh via the hub join (`server/machine_join_ssh.rs`),
    /// with [`MUX_MACHINE_JOIN_PROGRESS`]. A host not on the person's tailnet needs
    /// `confirmed: true`. Local socket, person only.
    pub const MUX_MACHINE_JOIN_SSH: &str = "_acpmux/machine_join_ssh";
    /// A [`MUX_MACHINE_JOIN_SSH`] step.
    pub const MUX_MACHINE_JOIN_PROGRESS: &str = "_acpmux/machine_join_progress";
    /// An Auto `session/new` waits while the fleet adds a machine (`hub/admission.rs`):
    /// once, to its creator only.
    pub const MUX_ADMISSION_WAITING: &str = "_acpmux/admission_waiting";
    /// Machines reachable (tailnet, `~/.ssh/config`) but not added. Local socket, person only.
    pub const MUX_MACHINE_CANDIDATES: &str = "_acpmux/machine_candidates";
    /// Sign-out leaves the hub only if sign-in joined it for that account.
    pub const MUX_MACHINE_LEAVE_IF_AUTO: &str = "_acpmux/machine_leave_if_auto";
    /// Signed-in person changed (`server/sign_in_follow.rs`): record the sign-out,
    /// leave its join, enroll the next person, with retry. Local only.
    pub const MUX_MACHINE_SIGNED_IN: &str = "_acpmux/machine_signed_in";
    /// A browser presents its enrolled device credential (`server/web_device.rs`), once per
    /// connection; hub reads then use it only.
    pub const MUX_DEVICE_HELLO: &str = "_acpmux/device_hello";
    /// A bound web device's challenge (`server/web_device.rs`, RFD 0083): a single-use hub
    /// nonce to sign for `device_hello`. Web only.
    pub const MUX_DEVICE_CHALLENGE: &str = "_acpmux/device_challenge";
    /// A browser enrolls as its own mesh hub device (`server/web_device.rs`). Nothing hits
    /// disk. Web only.
    pub const MUX_DEVICE_ENROLL: &str = "_acpmux/device_enroll";
    /// Browser email-code sign-in for the owner (`server/web_device.rs`); a restart
    /// replaces it. Web only.
    pub const MUX_BROWSER_SIGN_IN_START: &str = "_acpmux/browser_sign_in_start";
    /// Single-use emailed code -> the credential for `_acpmux/device_enroll`. Web only.
    pub const MUX_BROWSER_SIGN_IN_COMPLETE: &str = "_acpmux/browser_sign_in_complete";
    // This Mac's Cloud tunnel on the team mesh (`server/machine_tunnel.rs`): the app's
    // person-proved connection only; `token` is their cmux access token.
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
    // From owner's peer: vouched phone lost Full access (`server/remote_guard.rs`).
    pub const MUX_OWNER_PHONE_CHANGED: &str = "_acpmux/owner_phone_changed";
    pub const MUX_PAIR_REDEEM: &str = "_acpmux/pair_redeem";
    // The person's vault on this machine (`crate::vault`, `server/vault.rs`).
    pub const MUX_VAULT_PULL: &str = "_acpmux/vault_pull";
    pub const MUX_VAULT_FORGET: &str = "_acpmux/vault_forget";
    pub const MUX_VAULT_STATUS: &str = "_acpmux/vault_status";
    // Notifications from acpmux to attached clients.
    pub const MUX_EVENT: &str = "_acpmux/event";
    /// Text chunk as a delta of the last, if asked (`server/chunk_deltas.rs`).
    pub const MUX_CHUNK: &str = "_acpmux/chunk";
    /// A followed chat's row changes (`rows/`).
    pub const MUX_ROWS_PATCH: &str = "_acpmux/rows_patch";
    /// Row changes overflowed: read a page again.
    pub const MUX_ROWS_LAGGED: &str = "_acpmux/rows_lagged";
    /// A session-to-session message, so clients draw bubbles without decoding events.
    pub const MUX_MESSAGE: &str = "_acpmux/message";
    pub const MUX_SESSION_CHANGED: &str = "_acpmux/session_changed";
    /// Row diff, on request (`server/session_patch.rs`).
    pub const MUX_SESSION_PATCH: &str = "_acpmux/session_patch";
    /// Client re-requests a missed row whole (v2).
    pub const MUX_SESSION_RESYNC: &str = "_acpmux/session_resync";
    /// A peer's batched row changes (`send_remote_batch`).
    pub const MUX_PEER_ROWS_CHANGED: &str = "_acpmux/peer_rows_changed";
    pub const MUX_PERMISSION_PENDING: &str = "_acpmux/permission_pending";
    /// Harness profiles changed; catalog reloaded.
    pub const MUX_HARNESSES_CHANGED: &str = "_acpmux/harnesses_changed";
    /// Start mode may have changed: ask `_acpmux/start_mode` again.
    pub const MUX_START_MODE_CHANGED: &str = "_acpmux/start_mode_changed";
    /// Fill 0..=100 of a chat's still-filling folder, to an `_acpmux/attach` with
    /// `fill: true` (`autocloud-fill-v1`, `server/fill.rs`, RFD 0139).
    pub const MUX_FILL: &str = "_acpmux/fill";
    /// Peer link state changes (`protocol/peer_state.rs`).
    pub const MUX_PEER_STATE_CHANGED: &str = "_acpmux/peer_state_changed";
    /// A `session/prompt` was recorded; sent before the turn ends.
    pub const MUX_PROMPT_ACCEPTED: &str = "_acpmux/prompt_accepted";
    /// A `waitForLink` prompt is held while its peer is down; it goes when the link is back
    /// (`server/peer_forward.rs` `wait_for_prompt_link`, `LinkWait`).
    pub const MUX_PROMPT_HELD: &str = "_acpmux/prompt_held";
    /// A record not sent live (`server/delivery.rs` `deliver`), so the
    /// owner's copy (`hub/peer_snapshot.rs`) continues past that seq.
    pub const MUX_UNSENT: &str = "_acpmux/unsent";
    /// A refused `session/cancel` notification, which has no answer (`cancel_refused.rs`).
    pub const MUX_CANCEL_REFUSED: &str = "_acpmux/cancel_refused";
    /// A background process started or ended.
    pub const MUX_PROCESS_UPDATE: &str = "_acpmux/process_update";
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "rpc_bounded_tests.rs"]
mod bounded_tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "rpc_line_tests.rs"]
mod line_tests;
