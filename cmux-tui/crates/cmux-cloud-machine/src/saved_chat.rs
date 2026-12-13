//! A Cloud chat read from the copy cmux Cloud keeps outside its machine (cmux#66354): the chat's
//! trajectory (`POST /v1/cloud/machines/{machine}/trajectories/read {session, after_seq, limit}`,
//! cmux-platform `TrajectoryRoute.ts`), which the machine's own mirror (cmux-host
//! `cloud/trajectory.rs`) fills with acpmux's records, verbatim and in order. It is read with the
//! person's own session and never reaches the machine, so a paused machine's chat reads without
//! waking it ("the pausing of the vm should not affect the chat").
//!
//! Sans I/O: the app sends each read [`next`] asks for and hands the answers back, until it answers
//! the tail the chat pane draws (webviews `tailCache.ts` `tailFromHost`): `{events,
//! historyExhausted, usageFromSeq, savedCopy: {generation, lastSeq}}`, or nothing when no copy of
//! the chat is kept. The machine's own attach replaces it once the machine answers.

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// The most records the tail holds: as many as the app host keeps of a chat.
pub const TAIL_RECORDS: u64 = 400;
/// The most tail pages read (a page stops at the store's byte budget).
pub const MAX_PAGES: usize = 8;

/// One answer of `trajectories/read` (its `value`).
#[derive(Debug, Clone, PartialEq, Default, Deserialize)]
pub struct Page {
    #[serde(default)]
    pub generation: i64,
    #[serde(default)]
    pub last_seq: u64,
    #[serde(default)]
    pub lines: Vec<String>,
    #[serde(default)]
    pub has_more: bool,
}

/// What the reads so far answered: the head (the newest seq, read with one record) and the tail's
/// pages after it, oldest first. `missing`: the store keeps no copy of the chat (a 404).
#[derive(Debug, Clone, PartialEq, Default, Deserialize)]
pub struct Reads {
    #[serde(default)]
    pub head: Option<Page>,
    #[serde(default)]
    pub pages: Vec<Page>,
    #[serde(default)]
    pub missing: bool,
}

/// The next step: one more read (`{after_seq, limit}` in its body), or the tail (null: none).
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Next {
    Read { after_seq: u64, limit: u64 },
    Done { tail: Value },
}

/// The seq the tail's first read starts after: the newest [`TAIL_RECORDS`] of a log whose newest
/// record is `last_seq`.
pub fn start_after(last_seq: u64) -> u64 {
    last_seq.saturating_sub(TAIL_RECORDS)
}

fn record_seq(line: &str) -> Option<u64> {
    serde_json::from_str::<Value>(line).ok()?.get("seq")?.as_u64()
}

/// What to read next, or the tail.
pub fn next(reads: &Reads) -> Next {
    if reads.missing {
        return Next::Done { tail: Value::Null };
    }
    let Some(head) = &reads.head else { return Next::Read { after_seq: 0, limit: 1 } };
    let start = start_after(head.last_seq);
    let after = match reads.pages.last() {
        None => Some(start),
        Some(last) if reads.pages.len() < MAX_PAGES && last.has_more => {
            last.lines.last().and_then(|line| record_seq(line))
        }
        Some(_) => None,
    };
    match after {
        Some(after) if reads.pages.is_empty() || after > start => {
            Next::Read { after_seq: after, limit: TAIL_RECORDS }
        }
        _ => Next::Done { tail: tail(start, head, &reads.pages) },
    }
}

/// The pane's tail from the pages read after `start`: each line that is an acpmux record (`{seq,
/// kind, msg}`) once, in seq order. The history is whole only when the reads started at the chat's
/// first record and reached its last one with no line dropped.
fn tail(start: u64, head: &Page, pages: &[Page]) -> Value {
    let mut events: Vec<Value> = Vec::new();
    let mut dropped = false;
    let mut through = start;
    for line in pages.iter().flat_map(|page| page.lines.iter()) {
        let Ok(record) = serde_json::from_str::<Value>(line) else {
            dropped = true;
            continue;
        };
        let shaped = record.get("kind").is_some_and(Value::is_string)
            && record.get("msg").is_some_and(Value::is_object);
        match record.get("seq").and_then(Value::as_u64) {
            Some(seq) if shaped && seq > through => {
                through = seq;
                events.push(record);
            }
            Some(_) if shaped => {}
            _ => dropped = true,
        }
    }
    let Some(first) = events.first().and_then(|e| e.get("seq")).and_then(Value::as_u64) else {
        return Value::Null;
    };
    let whole = start == 0 && first == 1 && through >= head.last_seq && !dropped;
    json!({
        "events": events,
        "historyExhausted": whole,
        "usageFromSeq": if whole { 0 } else { first },
        "savedCopy": { "generation": head.generation, "lastSeq": through },
    })
}

#[cfg(test)]
#[path = "saved_chat_tests.rs"]
mod tests;
