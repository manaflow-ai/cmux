//! Minimal JSON-RPC 2.0 framing over newline-delimited JSON.
//!
//! acpmux keeps every message as a `serde_json::Value` so that unknown
//! methods, `_meta` blocks, and vendor extensions pass through untouched.

use cmux_json::JsonSet as JsonExt;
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
pub const BUSY_CODE: i64 = -32031;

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
        parse::parse_line(line)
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
                    Some(e) if !e.is_null() => Some(parse::rpc_error_from_value(e)),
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
    /// Fast O(1)-per-node lower bound on this message's compact wire byte length (including `\n`),
    /// returning `None` when the unescaped lower bound alone exceeds `cap`. Never scans string bytes.
    fn min_line_bytes_within(&self, cap: usize) -> Option<usize> {
        // `{` + `"jsonrpc":"2.0"` + `}\n` = 18 bytes.
        let mut total = 18usize;
        if total > cap {
            return None;
        }
        let add_val = |total: &mut usize, prefix: usize, v: &Value| -> Option<()> {
            *total = total.checked_add(prefix)?;
            if *total > cap {
                return None;
            }
            let len = crate::json_bytes::min_json_bytes_within(v, cap.saturating_sub(*total))?;
            *total = total.checked_add(len)?;
            (*total <= cap).then_some(())
        };
        let add_str = |total: &mut usize, prefix: usize, s: &str| -> Option<()> {
            *total = total.checked_add(prefix)?.checked_add(s.len())?.checked_add(2)?;
            (*total <= cap).then_some(())
        };
        match self {
            Message::Request { id, method, params } => {
                add_val(&mut total, 6, id)?;
                add_str(&mut total, 10, method)?;
                if let Some(p) = params {
                    add_val(&mut total, 10, p)?;
                }
            }
            Message::Notification { method, params } => {
                add_str(&mut total, 10, method)?;
                if let Some(p) = params {
                    add_val(&mut total, 10, p)?;
                }
            }
            Message::Response { id, result, error } => {
                add_val(&mut total, 6, id)?;
                if let Some(err) = error {
                    total = total
                        .checked_add(29)?
                        .checked_add(crate::json_bytes::i64_decimal_len(err.code))?
                        .checked_add(err.message.len())?
                        .checked_add(2)?;
                    if total > cap {
                        return None;
                    }
                    if let Some(data) = &err.data {
                        add_val(&mut total, 8, data)?;
                    }
                } else if let Some(res) = result {
                    add_val(&mut total, 10, res)?;
                } else {
                    total = total.checked_add(14)?;
                    if total > cap {
                        return None;
                    }
                }
            }
        }
        Some(total)
    }

    pub fn to_line(&self) -> String {
        let initial_cap = self
            .min_line_bytes_within(usize::MAX)
            .map_or(128, |min_len| min_len.saturating_add((min_len >> 4).min(4096)));
        let mut buf = Vec::with_capacity(initial_cap);
        if serde_json::to_writer(&mut buf, &self.line()).is_ok() {
            buf.push(b'\n');
            if let Ok(s) = String::from_utf8(buf) {
                return s;
            }
        }
        let mut s = self.to_value().to_string();
        s.push('\n');
        s
    }

    /// [`Self::to_line`] when the line is at most `cap` bytes; else None, having written no more
    /// than `cap` bytes of it: a message too large to send is never serialized whole (a 34 MB
    /// `_acpmux/process/list` reply was, only to be refused, 2026-11-11).
    pub fn line_within(&self, cap: usize) -> Option<String> {
        let min_len = self.min_line_bytes_within(cap)?;
        /// A writer that refuses the write that would take it past `cap`.
        struct Capped {
            buf: Vec<u8>,
            cap: usize,
        }
        impl std::io::Write for Capped {
            #[inline]
            fn write(&mut self, data: &[u8]) -> std::io::Result<usize> {
                if self.buf.len().saturating_add(data.len()) > self.cap {
                    return Err(std::io::Error::other("past the cap"));
                }
                self.buf.extend_from_slice(data);
                Ok(data.len())
            }
            #[inline]
            fn flush(&mut self) -> std::io::Result<()> {
                Ok(())
            }
        }
        // Pre-allocate with tight headroom for JSON escapes (up to 4 KiB, clamped to `cap`) in
        // one shot: eliminates doubling reallocs, rejects over-cap messages above with 0 bytes
        // allocated, and avoids post-hoc `shrink_to_fit` copies.
        let initial_cap = min_len.saturating_add((min_len >> 4).min(4096)).min(cap);
        let mut out = Capped { buf: Vec::with_capacity(initial_cap), cap: cap.saturating_sub(1) };
        match serde_json::to_writer(&mut out, &self.line()) {
            Ok(()) => {
                out.buf.push(b'\n');
                // Only shrink when slack is both > 1/8 of the line and > 4 KiB (avoids a wasteful
                // realloc on small messages while keeping stalled big-line queues tight).
                let slack = out.buf.capacity().saturating_sub(out.buf.len());
                if slack > 4096 && slack > out.buf.len() / 8 {
                    out.buf.shrink_to_fit();
                }
                // serde_json writes UTF-8 only; a failure here would be a serde_json bug.
                String::from_utf8(out.buf).ok()
            }
            Err(error) if error.is_io() => None,
            // Not an I/O error: the borrowed form failed to serialize; the value's form decides.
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

pub mod method;
mod parse;

/// `_meta.acpmux` key: this call waits for the reply and gives it to its caller, so a lane's
/// report of the turn does not reach the same session again.
pub const READS_REPLY_META: &str = "readsReply";

/// `_meta.acpmux` key of a `session/prompt`: how long, in ms, its caller still waits for the
/// reply (`acpmux run --timeout`). A prompt for a chat on a peer whose link is down waits for the
/// link that long, not only `PROMPT_LINK_WAIT` (`server/peer_forward/link_wait.rs`
/// `brief_link_wait`).
pub const LINK_WAIT_MS_META: &str = "linkWaitMs";

/// On an acceptance: the receiver's inbox holds the message, and the idle receiver does not wake
/// for it.
pub const HELD_IN_INBOX: &str = "heldInInbox";

#[cfg(test)]
mod bounded_tests;

#[cfg(test)]
mod line_tests;
