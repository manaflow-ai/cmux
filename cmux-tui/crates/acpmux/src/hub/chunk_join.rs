//! A page's streamed reply goes as joined chunks (`_acpmux/attach` and `_acpmux/events`
//! `joinChunks`).
//!
//! An agent's reply is logged as it streams, a few words a record (`agent_message_chunk`,
//! `agent_thought_chunk`), each about 300 bytes of JSON around a handful of bytes of text. A
//! page bounded by records and bytes then holds very little of a long reply: the phone's open
//! (400 records, 128 KiB) of a chat whose newest turn was short and whose turn before it was one
//! long streamed answer held that short turn alone, and the answer before it took twenty reads
//! (Aziz, 2026-12-06: the chat opened on one turn with a third of the screen empty). A reader
//! that names `joinChunks` gets each run of chunks that differ in their text alone as one
//! record: the newest chunk's, with the run's text and `msg._joinedFrom`, the seq of the run's
//! oldest chunk (where a page before this one ends). A run counts once against the page's
//! `limit`, and by its text against `maxBytes`. Newest-first pages only; a reader that does not
//! name it reads every chunk as logged.

use super::*;

/// A joined record holds at most this much text: a page still ends near its `maxBytes`, and a
/// reader parses no single string longer than a tool output's cut.
pub(super) const JOINED_TEXT_BYTES: usize = 32 * 1024;

/// The key a joined record's `msg` names its oldest chunk's seq under.
const JOINED_FROM: &str = "_joinedFrom";

/// The text of a streamed chunk record (`params.update.content.text` of a text block).
fn chunk_text(rec: &mut EventRecord) -> Option<&mut String> {
    if rec.dir != "in"
        || !matches!(rec.kind.as_str(), "agent_message_chunk" | "agent_thought_chunk")
    {
        return None;
    }
    let content = rec.msg.pointer_mut("/params/update/content")?;
    if content.get("type").and_then(Value::as_str) != Some("text") {
        return None;
    }
    match content.get_mut("text")? {
        Value::String(text) => Some(text),
        _ => None,
    }
}

/// Joins `older` into `newer`, the record right after it in the page, when both are chunks of
/// one stream that differ in their text alone and `older`'s text fits in `room` bytes: `newer`
/// then holds both texts and names `older`'s seq as where it starts. Returns the bytes it grew
/// by; `Err` gives `older` back as it was.
pub(super) fn join(
    mut older: EventRecord,
    newer: &mut EventRecord,
    room: usize,
) -> Result<usize, EventRecord> {
    if older.dir != newer.dir || older.kind != newer.kind {
        return Err(older);
    }
    let Some(older_text) = chunk_text(&mut older).map(std::mem::take) else { return Err(older) };
    let Some(newer_text) = chunk_text(newer).map(std::mem::take) else {
        if let Some(text) = chunk_text(&mut older) {
            *text = older_text;
        }
        return Err(older);
    };
    let from = newer.msg.as_object_mut().and_then(|msg| msg.remove(JOINED_FROM));
    // As JSON: a newline or a quote in the text is two bytes on the wire.
    let grows =
        serde_json::to_string(&older_text).map_or(usize::MAX, |s| s.len().saturating_sub(2));
    let joins = older.msg == newer.msg && grows <= room;
    if joins {
        if let Some(text) = chunk_text(newer) {
            *text = older_text + &newer_text;
        }
        if let Some(msg) = newer.msg.as_object_mut() {
            msg.insert(JOINED_FROM.into(), Value::from(older.seq));
        }
        return Ok(grows);
    }
    if let Some(text) = chunk_text(newer) {
        *text = newer_text;
    }
    if let (Some(from), Some(msg)) = (from, newer.msg.as_object_mut()) {
        msg.insert(JOINED_FROM.into(), from);
    }
    if let Some(text) = chunk_text(&mut older) {
        *text = older_text;
    }
    Err(older)
}
