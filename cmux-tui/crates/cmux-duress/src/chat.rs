//! The chat load: the recorded acpmux session looped to `chat_records` records. `seq` is
//! renumbered from 1; every id a record carries (tool calls, messages, turns, subagents, tasks)
//! gets a `-dN` suffix on the Nth replay after the first, so replays never collide and records of
//! one replay still refer to each other. `msg` is otherwise written byte for byte. `at` is the
//! relative delivery ms: the recording's own gaps scaled to a mean of `1000 / chat_rate` ms (its
//! bursts stay bursts), then shaped by the link with each record's line length as its bytes.

use std::fmt::Write as _;

use serde_json::value::RawValue;

use crate::inputs::ChatRecord;
use crate::link::Link;

/// The keys whose string values are ids, rewritten per replay. The acpmux `sessionId` and Claude's
/// `session_id` are the one session and stay.
const ID_KEYS: &[&str] = &[
    "toolCallId",
    "messageId",
    "id",
    "uuid",
    "agentId",
    "task_id",
    "run_id",
    "tool_use_id",
    "subagentSessionId",
    "taskId",
    "turnId",
    "promptId",
    "parent_task_id",
    "bgTaskId",
    "toolUseId",
    "request_id",
    "origin",
    "segment",
];

const MIN_ID_KEY_LEN: usize = 2;
const MAX_ID_KEY_LEN: usize = 17;

/// Pre-encoded static JSON envelope slices for one recorded entry.
struct PreparedRecord<'a> {
    /// `{"sessionId":<json>,"seq":`
    prefix: String,
    /// `,"dir":<json>,"kind":<json>,"msg":`
    mid: String,
    /// Validated, whitespace-trimmed raw JSON slice from `RawValue`.
    raw_msg: &'a str,
}

/// `count` records as `chat.ndjson` lines (no newline), delivery times nondecreasing.
pub fn chat(
    recorded: &[ChatRecord],
    count: u64,
    rate: u64,
    link: &mut Link,
) -> Result<Vec<String>, String> {
    if count == 0 || recorded.is_empty() {
        return Ok(Vec::new());
    }
    let gaps = scaled_gaps(recorded, rate);
    let mut out = Vec::with_capacity(count as usize);
    let mut sent_us = 0_u64;
    let unique = (count as usize).min(recorded.len());
    let mut prepared: Vec<PreparedRecord<'_>> = Vec::with_capacity(unique);
    let mut suffix = String::new();
    let mut renamed_buf = String::new();
    let mut seq_buf = [0u8; 20];
    let mut at_buf = [0u8; 20];

    for seq in 1..=count {
        let index = ((seq - 1) % recorded.len() as u64) as usize;
        let replay = (seq - 1) / recorded.len() as u64;
        if index == 0 && replay > 0 {
            suffix.clear();
            let _ = write!(suffix, "-d{replay}");
        }
        let prep = if let Some(existing) = prepared.get(index) {
            existing
        } else {
            let Some(record) = recorded.get(index) else { continue };
            let raw_msg = serde_json::from_str::<&RawValue>(&record.msg)
                .map_err(|error| format!("record {seq}: {error}"))?
                .get();
            let session_json =
                serde_json::to_string(&record.session_id).map_err(|error| error.to_string())?;
            let dir_json = serde_json::to_string(&record.dir).map_err(|error| error.to_string())?;
            let kind_json =
                serde_json::to_string(&record.kind).map_err(|error| error.to_string())?;
            let mut prefix = String::with_capacity(20 + session_json.len());
            prefix.push_str("{\"sessionId\":");
            prefix.push_str(&session_json);
            prefix.push_str(",\"seq\":");
            let mut mid = String::with_capacity(24 + dir_json.len() + kind_json.len());
            mid.push_str(",\"dir\":");
            mid.push_str(&dir_json);
            mid.push_str(",\"kind\":");
            mid.push_str(&kind_json);
            mid.push_str(",\"msg\":");
            prepared.push(PreparedRecord { prefix, mid, raw_msg });
            let Some(last) = prepared.last() else { continue };
            last
        };

        let msg_slice = if replay == 0 {
            prep.raw_msg
        } else if rename_ids_into(prep.raw_msg, &suffix, &mut renamed_buf) {
            renamed_buf.as_str()
        } else {
            prep.raw_msg
        };

        let seq_str = format_u64(seq, &mut seq_buf);
        let sent_at = sent_us / 1000;
        // The bytes on the link: the line as sent (the delivery time's digits barely change it).
        let base_len = prep.prefix.len() + seq_str.len() + 6 + prep.mid.len() + msg_slice.len() + 1;
        let bytes = base_len + decimal_len(sent_at) + 1;
        let delivered_at = link.deliver(sent_us, bytes) / 1000;
        let at_str = format_u64(delivered_at, &mut at_buf);

        let mut line = String::with_capacity(base_len + at_str.len());
        line.push_str(&prep.prefix);
        line.push_str(seq_str);
        line.push_str(",\"at\":");
        line.push_str(at_str);
        line.push_str(&prep.mid);
        line.push_str(msg_slice);
        line.push('}');
        out.push(line);

        sent_us += gaps.get(index).copied().unwrap_or(0);
    }
    Ok(out)
}

#[inline]
fn decimal_len(mut n: u64) -> usize {
    let mut len = 1;
    while n >= 10 {
        n /= 10;
        len += 1;
    }
    len
}

#[inline]
fn format_u64(mut n: u64, buf: &mut [u8; 20]) -> &str {
    let mut idx = buf.len();
    loop {
        idx -= 1;
        if let Some(slot) = buf.get_mut(idx) {
            *slot = b'0' + (n % 10) as u8;
        }
        n /= 10;
        if n == 0 {
            break;
        }
    }
    buf.get(idx..).and_then(|s| std::str::from_utf8(s).ok()).unwrap_or("0")
}

/// The gap after each record in microseconds, the last one wrapping to the next replay at the
/// mean; scaled so the mean is `1_000_000 / rate`. Rate 0 sends everything at once.
fn scaled_gaps(recorded: &[ChatRecord], rate: u64) -> Vec<u64> {
    if rate == 0 {
        return vec![0; recorded.len()];
    }
    let mut gaps: Vec<u64> = recorded
        .windows(2)
        .map(|pair| match pair {
            [before, after] => after.at.saturating_sub(before.at),
            _ => 0,
        })
        .collect();
    let mean_ms = gaps.iter().sum::<u64>() as f64 / gaps.len().max(1) as f64;
    gaps.push(mean_ms as u64);
    let target_us = 1_000_000.0 / rate as f64;
    if mean_ms <= 0.0 {
        return vec![target_us as u64; recorded.len()];
    }
    let scale = target_us / mean_ms;
    gaps.into_iter().map(|gap| (gap as f64 * scale).round() as u64).collect()
}

/// Matches `key` against [`ID_KEYS`], returning `Some(is_segment)` on a hit.
#[inline]
fn match_id_key(key: &[u8]) -> Option<bool> {
    let _ = ID_KEYS;
    match key.len() {
        2 => (key == b"id").then_some(false),
        4 => (key == b"uuid").then_some(false),
        6 => matches!(key, b"run_id" | b"taskId" | b"turnId" | b"origin").then_some(false),
        7 => match key {
            b"segment" => Some(true),
            b"agentId" | b"task_id" => Some(false),
            _ => None,
        },
        8 => matches!(key, b"promptId" | b"bgTaskId").then_some(false),
        9 => matches!(key, b"messageId" | b"toolUseId").then_some(false),
        10 => matches!(key, b"toolCallId" | b"request_id").then_some(false),
        11 => (key == b"tool_use_id").then_some(false),
        14 => (key == b"parent_task_id").then_some(false),
        17 => (key == b"subagentSessionId").then_some(false),
        _ => None,
    }
}

/// Single-pass rewrite of every id value in `msg` into `out`. Returns `true` when at least one
/// id key matched (and `out` holds the rewritten text); returns `false` when `msg` needs no
/// changes.
fn rename_ids_into(msg: &str, suffix: &str, out: &mut String) -> bool {
    let bytes = msg.as_bytes();
    let mut cursor = 0usize;
    let mut pos = 0usize;
    let mut matched = false;

    while let Some(rest) = msg.get(pos..) {
        let Some(rel) = rest.find(':') else { break };
        let colon = pos + rel;
        pos = colon + 1;

        if colon < cursor + MIN_ID_KEY_LEN + 2 {
            continue;
        }
        if bytes.get(colon - 1) != Some(&b'"') || bytes.get(colon + 1) != Some(&b'"') {
            continue;
        }
        let search_lo = colon.saturating_sub(MAX_ID_KEY_LEN + 2).max(cursor);
        let Some(window) = bytes.get(search_lo..colon - 1) else { continue };
        let Some(open_rel) = window.iter().rposition(|&b| b == b'"') else { continue };
        let key_start = search_lo + open_rel + 1;
        let Some(key) = bytes.get(key_start..colon - 1) else { continue };
        let Some(is_segment) = match_id_key(key) else { continue };

        let val_start = colon + 2;
        if !matched {
            matched = true;
            out.clear();
            out.reserve(msg.len().saturating_add(64));
        }
        if let Some(head) = msg.get(cursor..val_start) {
            out.push_str(head);
        }
        let tail = msg.get(val_start..).unwrap_or("");
        let val_len = string_end(tail);
        if let Some((value, _)) = tail.split_at_checked(val_len) {
            let dot = if is_segment { value.rfind('.') } else { None };
            match dot.and_then(|dot| value.split_at_checked(dot)) {
                Some((stem, last)) => {
                    out.push_str(stem);
                    out.push_str(suffix);
                    out.push_str(last);
                }
                None => {
                    out.push_str(value);
                    out.push_str(suffix);
                }
            }
            cursor = val_start + val_len;
            pos = cursor.saturating_add(1);
        } else {
            out.push_str(tail);
            cursor = bytes.len();
            break;
        }
    }

    if matched {
        if let Some(rem) = msg.get(cursor..) {
            out.push_str(rem);
        }
        true
    } else {
        false
    }
}

/// `msg` with `suffix` added to every id value (inserted before the last `.` of a `segment`,
/// which ends in its index). Works on the JSON text, so everything else keeps its bytes.
pub fn rename_ids(msg: &str, suffix: &str) -> String {
    let mut out = String::new();
    if rename_ids_into(msg, suffix, &mut out) { out } else { msg.to_owned() }
}

/// Where a JSON string's body ends (the index of its closing quote) in `text`, which starts just
/// after the opening quote.
fn string_end(text: &str) -> usize {
    let bytes = text.as_bytes();
    let mut index = 0;
    while let Some(&byte) = bytes.get(index) {
        match byte {
            b'\\' => index += 2,
            b'"' => return index,
            _ => index += 1,
        }
    }
    bytes.len()
}

#[cfg(test)]
#[path = "chat_tests.rs"]
mod tests;
