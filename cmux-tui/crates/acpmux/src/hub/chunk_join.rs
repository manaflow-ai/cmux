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

fn is_chunk_kind(rec: &EventRecord) -> bool {
    rec.dir == "in" && matches!(rec.kind.as_str(), "agent_message_chunk" | "agent_thought_chunk")
}

/// Borrowed text of a streamed chunk record (`params.update.content.text` of a text block).
fn chunk_text_ref(rec: &EventRecord) -> Option<&str> {
    if !is_chunk_kind(rec) {
        return None;
    }
    let content = rec.msg.pointer("/params/update/content")?;
    if content.get("type").and_then(Value::as_str) != Some("text") {
        return None;
    }
    content.get("text").and_then(Value::as_str)
}

/// Mutable text of a streamed chunk record (`params.update.content.text` of a text block).
fn chunk_text(rec: &mut EventRecord) -> Option<&mut String> {
    if !is_chunk_kind(rec) {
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

/// Checks whether `older` and `newer` have identical JSON envelopes ignoring `newer`'s top-level
/// `_joinedFrom` and both records' `/params/update/content/text` strings, with zero mutations or
/// allocations.
fn same_chunk_envelope(older: &Value, newer: &Value) -> bool {
    same_object_at(older, newer, Some(JOINED_FROM), &["params", "update", "content"])
}

fn same_object_at(
    older: &Value,
    newer: &Value,
    skip_newer: Option<&str>,
    text_path: &[&str],
) -> bool {
    let (Some(a), Some(b)) = (older.as_object(), newer.as_object()) else {
        return older == newer;
    };
    let b_len = match skip_newer {
        Some(key) if b.contains_key(key) => b.len() - 1,
        _ => b.len(),
    };
    if a.len() != b_len {
        return false;
    }
    for (k, av) in a {
        if skip_newer == Some(k.as_str()) {
            return false;
        }
        let Some(bv) = b.get(k) else {
            return false;
        };
        let same = match text_path.split_first() {
            Some((head, [])) if k == head => same_content_ignoring_text(av, bv),
            Some((head, rest)) if k == head => same_object_at(av, bv, None, rest),
            _ => av == bv,
        };
        if !same {
            return false;
        }
    }
    true
}

fn same_content_ignoring_text(older: &Value, newer: &Value) -> bool {
    let (Some(a), Some(b)) = (older.as_object(), newer.as_object()) else {
        return older == newer;
    };
    if a.len() != b.len() {
        return false;
    }
    for (k, av) in a {
        if k == "text" {
            if !b.get("text").is_some_and(Value::is_string) {
                return false;
            }
            continue;
        }
        if b.get(k) != Some(av) {
            return false;
        }
    }
    true
}

/// O(N) accumulator for joining a contiguous run of reverse-scanned chunk records into the
/// newest chunk at the tail of a page.
///
/// Prepending `older_text + &newer_text` per chunk is O(K^2) in the number of chunks (~51 MiB of
/// copies for a 32 KiB reply of 10-byte chunks) and mutates `BTreeMap` for `_joinedFrom` on every
/// chunk. Collecting older slices in reverse and flushing once into one pre-sized `String` makes
/// each joined run strictly O(N) with a single string allocation and a single `_joinedFrom` write.
#[derive(Default)]
pub(super) struct ChunkJoiner {
    older_texts: Vec<String>,
    older_bytes: usize,
    joined_from: Option<u64>,
}

impl ChunkJoiner {
    /// Joins `older` into `newer` (the tail record of the page) if both are chunks of one stream
    /// that differ only in text and `older`'s escaped text fits in `room` bytes. Returns the JSON
    /// bytes `newer` grew by; `Err` returns `older` untouched.
    pub(super) fn try_join(
        &mut self,
        mut older: EventRecord,
        newer: &EventRecord,
        room: usize,
    ) -> Result<usize, EventRecord> {
        if older.dir != newer.dir || older.kind != newer.kind {
            return Err(older);
        }
        let Some(older_text) = chunk_text_ref(&older) else {
            return Err(older);
        };
        if chunk_text_ref(newer).is_none() {
            return Err(older);
        }
        // Check byte room before walking the JSON envelope so full runs reject in O(1).
        let grows = super::page_bytes::string_bytes(older_text).saturating_sub(2);
        if grows > room || !same_chunk_envelope(&older.msg, &newer.msg) {
            return Err(older);
        }
        if let Some(text) = chunk_text(&mut older).map(std::mem::take) {
            self.older_bytes += text.len();
            self.older_texts.push(text);
            self.joined_from = Some(older.seq);
            return Ok(grows);
        }
        Err(older)
    }

    /// Tries to join `rec` into the newest record at the tail of `found`, updating its byte
    /// count and the page's total `bytes` when merged. Returns `None` if merged, else `Some(rec)`.
    pub(super) fn try_join_tail(
        &mut self,
        rec: EventRecord,
        found: &mut [Option<(EventRecord, usize)>],
        bytes: &mut usize,
        max_bytes: Option<usize>,
    ) -> Option<EventRecord> {
        let Some(Some((newer, newer_bytes))) = found.last_mut() else {
            return Some(rec);
        };
        let room = max_bytes
            .map_or(usize::MAX, |max| max.saturating_sub(*bytes))
            .min(JOINED_TEXT_BYTES.saturating_sub(*newer_bytes));
        match self.try_join(rec, newer, room) {
            Ok(grew) => {
                *newer_bytes += grew;
                *bytes += grew;
                None
            }
            Err(back) => Some(back),
        }
    }

    /// Materializes any accumulated chunks into the newest record at the tail of `found`.
    pub(super) fn flush_tail(&mut self, found: &mut [Option<(EventRecord, usize)>]) {
        self.flush(found.last_mut().and_then(Option::as_mut).map(|(r, _)| r));
    }

    /// Materializes any accumulated chunks into `target` in one O(N) pass.
    pub(super) fn flush(&mut self, target: Option<&mut EventRecord>) {
        let Some(joined_from) = self.joined_from.take() else {
            return;
        };
        let Some(newer) = target else {
            self.older_texts.clear();
            self.older_bytes = 0;
            return;
        };
        if let Some(newest_text) = chunk_text(newer) {
            let total = self.older_bytes + newest_text.len();
            let mut combined = String::with_capacity(total);
            for part in self.older_texts.drain(..).rev() {
                combined.push_str(&part);
            }
            combined.push_str(newest_text);
            *newest_text = combined;
        } else {
            self.older_texts.clear();
        }
        self.older_bytes = 0;
        if let Some(msg) = newer.msg.as_object_mut() {
            msg.insert(JOINED_FROM.into(), Value::from(joined_from));
        }
    }
}

/// Joins `older` into `newer`, the record right after it in the page, when both are chunks of
/// one stream that differ in their text alone and `older`'s text fits in `room` bytes: `newer`
/// then holds both texts and names `older`'s seq as where it starts. Returns the bytes it grew
/// by; `Err` gives `older` back as it was.
#[cfg(test)]
pub(super) fn join(
    older: EventRecord,
    newer: &mut EventRecord,
    room: usize,
) -> Result<usize, EventRecord> {
    let mut joiner = ChunkJoiner::default();
    let grew = joiner.try_join(older, newer, room)?;
    joiner.flush(Some(newer));
    Ok(grew)
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "chunk_join_tests.rs"]
mod tests;
