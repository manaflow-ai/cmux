//! Compact `agent_message_chunk` frames on an event stream (`chunk-deltas-v1`).
//!
//! A streamed answer is one `_acpmux/event` per chunk, and each carries the whole record: the
//! chat's id, `seq`, `at`, `dir`, `kind` and the agent's `session/update` message with its own
//! session id, `jsonrpc`, the `sessionUpdate` and the reply's `_meta.acpmux.segment`. A chunk of
//! about 6 B of text went out as about 435 B (the mobile bandwidth bench,
//! `tests/mobile_link_conditions.rs` `chat_bytes_per_minute`).
//!
//! A client that sends `initialize` with `_meta.acpmux.chunkDeltas: true` hears a chunk whose
//! record matches the last chunk event it got for that chat in every field but `seq`, `at` and
//! the text as `_acpmux/chunk {ref, seq, dt, text}`. That last chunk event is the full
//! `_acpmux/event`, with `chunkRef` added to its params. The client rebuilds the event from it:
//! the same params with this `seq`, `at` the previous frame's plus `dt`, and
//! `msg.params.update.content.text` this text. Any other change (a new reply segment, a
//! `messageId`, a subagent, a peer route) goes as a full event again, with a new `ref`.
//!
//! No frame waits: each chunk goes when it comes, as before (the added delay is 0). Every other
//! client, and every record but a text chunk, hears the full `_acpmux/event`, as before. The book
//! holds one entry per attached chat and forgets it when the chat is attached again or detached,
//! so the next chunk after either goes whole.

use super::*;
use crate::rpc::method;
use crate::store::EventRecord;
use std::borrow::Cow;

/// The notification a compact chunk goes as.
pub(crate) const CHUNK: &str = method::MUX_CHUNK;

/// The last full chunk event sent for one chat, less what a compact frame carries.
struct Template {
    chunk_ref: u64,
    /// The event's params with `seq`, `at`, `chunkRef` and the text taken out.
    shape: Value,
    seq: u64,
    at: u64,
}

/// One connection's templates (`Conn::chunk_deltas`).
#[derive(Default)]
pub(super) struct ChunkDeltas {
    /// The client asked for compact chunks (`initialize` `_meta.acpmux.chunkDeltas`).
    enabled: AtomicBool,
    next_ref: AtomicU64,
    templates: parking_lot::Mutex<HashMap<String, Template>>,
}

/// What a local raw-text event-stream connection sends for one record without building or cloning
/// a `serde_json::Value` per connection.
pub(super) enum LocalFrame {
    /// Compact `_acpmux/chunk` notification line, serialized directly with no intermediate DOM.
    CompactChunk(String),
    /// Compact `_acpmux/chunk` whose serialized line exceeds `MAX_MESSAGE_BYTES`.
    ChunkTooLarge,
    /// Full `_acpmux/event` notification, optionally carrying a newly assigned `chunkRef`.
    FullEvent { chunk_ref: Option<u64> },
}

/// The text of an `agent_message_chunk` record's `msg` payload, if it is one with text content.
fn chunk_text_msg(msg: &Value) -> Option<&str> {
    let update = msg.pointer("/params/update")?;
    if update.get("sessionUpdate").and_then(Value::as_str) != Some("agent_message_chunk") {
        return None;
    }
    let content = update.get("content")?;
    if content.get("type").and_then(Value::as_str) != Some("text") {
        return None;
    }
    content.get("text").and_then(Value::as_str)
}

/// The text of an `agent_message_chunk` event's params, if it is one with text content.
fn chunk_text(params: &Value) -> Option<&str> {
    chunk_text_msg(params.get("msg")?)
}

/// Formats one compact `_acpmux/chunk` JSON-RPC notification line directly through a capped
/// writer without constructing a `serde_json::Value` map or `Message`. Returns `None` as soon as
/// writing the frame (including JSON string escaping) would exceed `MAX_MESSAGE_BYTES`.
fn format_compact_chunk_line_with_cap(
    chunk_ref: u64,
    seq: u64,
    dt: u64,
    text: &str,
    prev: u64,
    max_bytes: usize,
) -> Option<String> {
    use std::io::Write as _;
    if text.len() >= max_bytes {
        return None;
    }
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
    let init_cap =
        (112usize.saturating_add(text.len()).saturating_add(text.len() / 8)).min(max_bytes);
    let mut out = Capped { buf: Vec::with_capacity(init_cap), cap: max_bytes };
    write!(
        out,
        r#"{{"jsonrpc":"2.0","method":"_acpmux/chunk","params":{{"ref":{chunk_ref},"seq":{seq},"dt":{dt},"text":"#
    )
    .ok()?;
    serde_json::to_writer(&mut out, text).ok()?;
    if prev > 0 {
        write!(out, r#","prev":{prev}"#).ok()?;
    }
    out.write_all(b"}}\n").ok()?;
    String::from_utf8(out.buf).ok()
}

fn format_compact_chunk_line(
    chunk_ref: u64,
    seq: u64,
    dt: u64,
    text: &str,
    prev: u64,
) -> Option<String> {
    format_compact_chunk_line_with_cap(
        chunk_ref,
        seq,
        dt,
        text,
        prev,
        crate::rpc::MAX_MESSAGE_BYTES,
    )
}

/// Splices per-connection `prev` and/or `chunkRef` fields into a pre-serialized `_acpmux/event`
/// notification line (which ends with `}}\n`) without cloning or re-serializing `msg`.
pub(super) fn splice_event_line(base: &str, prev: u64, chunk_ref: Option<u64>) -> Option<String> {
    use std::fmt::Write as _;
    let prefix = base.strip_suffix("}}\n")?;
    let mut out = String::with_capacity(base.len() + 48);
    out.push_str(prefix);
    if prev > 0 {
        let _ = write!(out, r#","prev":{prev}"#);
    }
    if let Some(chunk_ref) = chunk_ref {
        let _ = write!(out, r#","chunkRef":{chunk_ref}"#);
    }
    out.push_str("}}\n");
    Some(out)
}

/// `params` less what a compact frame carries.
fn shape_of(params: &Value) -> Value {
    let mut shape = params.clone();
    if let Some(obj) = shape.as_object_mut() {
        obj.remove("seq");
        obj.remove("at");
        obj.remove("chunkRef");
        // The stream's cursor before the record (`prev`, `Conn::stream_prev`) differs on every
        // record; a compact frame carries its own.
        obj.remove("prev");
    }
    if let Some(content) = shape.pointer_mut("/msg/params/update/content")
        && let Some(obj) = content.as_object_mut()
    {
        obj.remove("text");
    }
    shape
}

impl ChunkDeltas {
    pub(super) fn set_enabled(&self, on: bool) {
        self.enabled.store(on, Ordering::SeqCst);
        if !on {
            self.templates.lock().clear();
        }
    }

    pub(super) fn enabled(&self) -> bool {
        self.enabled.load(Ordering::SeqCst)
    }

    /// The chat was attached again or detached: its next chunk goes whole.
    pub(super) fn forget(&self, session_id: &str) {
        if self.enabled() {
            self.templates.lock().remove(session_id);
        }
    }

    /// Fast path for a local raw-text event-stream connection: compares the template directly
    /// against `rec` without cloning `rec.msg` or building `event_params`, and formats compact
    /// `_acpmux/chunk` lines directly with no intermediate `Value` or `Message`.
    pub(super) fn frame_local_record(
        &self,
        session_id: &str,
        rec: &EventRecord,
        prev: u64,
    ) -> LocalFrame {
        if !self.enabled() {
            return LocalFrame::FullEvent { chunk_ref: None };
        }
        let Some(text) = chunk_text_msg(&rec.msg) else {
            return LocalFrame::FullEvent { chunk_ref: None };
        };
        let mut templates = self.templates.lock();
        if let Some(t) = templates.get_mut(session_id)
            && rec.seq > t.seq
            && rec.at >= t.at
            && same_shape_record(&t.shape, session_id, rec)
        {
            let dt = rec.at.saturating_sub(t.at);
            t.seq = rec.seq;
            t.at = rec.at;
            return match format_compact_chunk_line(t.chunk_ref, rec.seq, dt, text, prev) {
                Some(line) => LocalFrame::CompactChunk(line),
                None => LocalFrame::ChunkTooLarge,
            };
        }
        let shape = shape_of_record(session_id, rec);
        let chunk_ref = self.next_ref.fetch_add(1, Ordering::Relaxed).wrapping_add(1);
        templates
            .insert(session_id.to_owned(), Template { chunk_ref, shape, seq: rec.seq, at: rec.at });
        LocalFrame::FullEvent { chunk_ref: Some(chunk_ref) }
    }

    /// The frame for one `_acpmux/event`'s `params` of chat `session_id`: the event as it is, or,
    /// for a client that asked, a text chunk as `_acpmux/chunk` when the chat's template matches
    /// it, or the event with a new `chunkRef` (and the template it starts) when none does.
    pub(super) fn frame(&self, session_id: &str, params: Value) -> Message {
        let prev = params.get("prev").and_then(Value::as_u64).unwrap_or(0);
        self.frame_of(session_id, Cow::Owned(params), prev)
    }

    /// [`Self::frame`] of params every connection shares (`HubEvent::event_params`): copied only
    /// for a frame that carries them whole, so a compact chunk reads them in place. `prev` (this
    /// connection's stream cursor before the record, `Conn::stream_prev`; 0 for none) is the one
    /// field that differs per connection: it goes on the frame, never in the shared params.
    pub(super) fn frame_shared(&self, session_id: &str, params: &Value, prev: u64) -> Message {
        self.frame_of(session_id, Cow::Borrowed(params), prev)
    }

    fn frame_of(&self, session_id: &str, params: Cow<'_, Value>, prev: u64) -> Message {
        let whole = |params: Cow<'_, Value>| {
            let mut params = params.into_owned();
            if prev > 0 {
                params.set("prev", json!(prev));
            }
            params
        };
        if !self.enabled() {
            return Message::notification(method::MUX_EVENT, whole(params));
        }
        let Some(text) = chunk_text(&params) else {
            return Message::notification(method::MUX_EVENT, whole(params));
        };
        let seq = params.get("seq").and_then(Value::as_u64).unwrap_or(0);
        let at = params.get("at").and_then(Value::as_u64).unwrap_or(0);
        let mut templates = self.templates.lock();
        // Compared in place: the shape is copied only for a template it starts.
        if let Some(t) = templates.get_mut(session_id)
            && seq > t.seq
            && at >= t.at
            && same_shape(&t.shape, &params)
        {
            let mut delta = json!({"ref": t.chunk_ref, "seq": seq, "dt": at.saturating_sub(t.at), "text": text});
            if prev > 0 {
                delta.set("prev", json!(prev));
            }
            t.seq = seq;
            t.at = at;
            return Message::notification(CHUNK, delta);
        }
        let shape = shape_of(&params);
        let chunk_ref = self.next_ref.fetch_add(1, Ordering::Relaxed).wrapping_add(1);
        templates.insert(session_id.to_owned(), Template { chunk_ref, shape, seq, at });
        let mut params = whole(params);
        params.set("chunkRef", json!(chunk_ref));
        Message::notification(method::MUX_EVENT, params)
    }
}

/// `shape_of(&event_value(session_id, rec))` built only when establishing a new template.
fn shape_of_record(session_id: &str, rec: &EventRecord) -> Value {
    let mut msg = rec.msg.clone();
    if let Some(content) = msg.pointer_mut("/params/update/content")
        && let Some(obj) = content.as_object_mut()
    {
        obj.remove("text");
    }
    json!({
        "sessionId": session_id,
        "dir": rec.dir,
        "kind": rec.kind,
        "msg": msg,
    })
}

/// `shape == shape_of(&event_value(session_id, rec))`, reading `rec` in place with zero cloning.
fn same_shape_record(shape: &Value, session_id: &str, rec: &EventRecord) -> bool {
    let Some(obj) = shape.as_object() else {
        return false;
    };
    if obj.len() != 4 {
        return false;
    }
    obj.get("sessionId").and_then(Value::as_str) == Some(session_id)
        && obj.get("dir").and_then(Value::as_str) == Some(rec.dir.as_str())
        && obj.get("kind").and_then(Value::as_str) == Some(rec.kind.as_str())
        && obj.get("msg").is_some_and(|shape_msg| {
            same_less(shape_msg, &rec.msg, &[], &["params", "update", "content"])
        })
}

/// `shape == shape_of(params)`, without building `shape_of(params)`.
fn same_shape(shape: &Value, params: &Value) -> bool {
    same_less(
        shape,
        params,
        &["seq", "at", "chunkRef", "prev"],
        &["msg", "params", "update", "content"],
    )
}

/// `shape` equals `value` less its keys `skip`, and less the `text` at `path` below it, as
/// [`shape_of`] takes them out: an object only, and a path only as far as it is objects.
fn same_less(shape: &Value, value: &Value, skip: &[&str], path: &[&str]) -> bool {
    let (Some(s), Some(v)) = (shape.as_object(), value.as_object()) else {
        return shape == value;
    };
    let mut kept = 0;
    for (k, x) in v {
        if skip.contains(&k.as_str()) {
            continue;
        }
        kept += 1;
        let Some(sx) = s.get(k) else {
            return false;
        };
        let same = match path.split_first() {
            Some((head, [])) if k == head => same_less(sx, x, &["text"], &[]),
            Some((head, rest)) if k == head => same_less(sx, x, &[], rest),
            _ => sx == x,
        };
        if !same {
            return false;
        }
    }
    kept == s.len()
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "chunk_deltas_tests.rs"]
mod tests;
