//! Reading a harness's records for `usage_stats.rs`: what each record is to the counts
//! ([`classify`]) and the incremental, bounded read of a transcript's new lines ([`read_new`]).

use super::*;

/// The one decision of what a record is to the counts, timed or not, for every parse
/// (`Tracker::take` applies it): first whether it is a kind that counts, then whether it
/// repeats one seen (`tail`'s ids and last total), then whether it can be read (a time, its
/// token counts). So nothing is lost that would have been skipped, and a record seen once,
/// counted or lost, is a duplicate after.
///
/// Outside it, by design, as they work on files, not records: `read_new` marks lost a line
/// longer than a read step (it cannot be parsed); `claude_subagents` counts one spawn per
/// subagent transcript, at its first record's time, else the file's; and the parses'
/// byte pre-filters pass on only lines that name a counted kind as Claude Code and Codex write
/// it, unescaped. A line whose kind is written escaped (`"\u0061ssistant"`) is caught by
/// `escaped_kind` and makes the day unknown, never a count of 0.
pub(super) fn classify(harness: Harness, line: &[u8], tail: &Tail) -> Class {
    let Ok(record) = serde_json::from_slice::<Value>(line) else {
        // The callers pass only lines that name a kind that counts (`claude_line`, `codex_line`).
        return Class::Lost { at: quick_timestamp(line), key: Key::None };
    };
    let at = timestamp(&record);
    let counted = |counts: Counts| match at {
        Some(at) => Class::Counted { at, counts },
        None => Class::Lost { at: None, key: counts.key() },
    };
    let n = |v: &Value, k: &str| v.get(k).and_then(Value::as_u64);
    match harness {
        Harness::Claude { main } => match field(&record, "type").as_str() {
            Some("system") if field(&record, "subtype") == "compact_boundary" => {
                if main {
                    counted(Counts::Compaction)
                } else {
                    Class::Uncountable
                }
            }
            Some("assistant") => {
                let message = field(&record, "message");
                let model = field(message, "model").as_str().unwrap_or_default();
                let usage = field(message, "usage");
                if model.is_empty() || model.starts_with('<') || !usage.is_object() {
                    return Class::Uncountable;
                }
                let key = field(message, "id")
                    .as_str()
                    .map_or(Key::None, |id| Key::Message(id.to_owned()));
                if let Key::Message(id) = &key
                    && tail.recent.iter().any(|seen| seen == id)
                {
                    return Class::Duplicate;
                }
                // A reply without its token counts cannot be counted: never as 0.
                let (Some(input), Some(output)) =
                    (n(usage, "input_tokens"), n(usage, "output_tokens"))
                else {
                    return Class::Lost { at, key };
                };
                // The API leaves a cache count out when it is 0.
                let read = n(usage, "cache_read_input_tokens").unwrap_or(0);
                let write = n(usage, "cache_creation_input_tokens").unwrap_or(0);
                let write_1h = usage.pointer("/cache_creation/ephemeral_1h_input_tokens");
                let own = main && field(&record, "isSidechain").as_bool() != Some(true);
                counted(Counts::Tokens(Tokens {
                    model: Some(model.to_owned()),
                    input,
                    output,
                    cache_read: read,
                    cache_write: write,
                    cache_write_1h: write_1h.and_then(Value::as_u64).unwrap_or(0).min(write),
                    total: input.saturating_add(output).saturating_add(read).saturating_add(write),
                    context: own.then_some(input.saturating_add(read).saturating_add(write)),
                    window: None,
                    key,
                }))
            }
            _ => Class::Uncountable,
        },
        Harness::Codex => {
            let payload = field(&record, "payload");
            match (field(&record, "type").as_str(), field(payload, "type").as_str()) {
                // Untimed, it cannot say which calls ran after it: as before, it is passed over.
                (Some("turn_context"), _) => match (at, field(payload, "model").as_str()) {
                    (Some(_), Some(model)) => Class::Model { model: model.to_owned() },
                    _ => Class::Uncountable,
                },
                (Some("compacted"), _) => counted(Counts::Compaction),
                (Some("response_item"), Some("function_call" | "custom_tool_call"))
                    if field(payload, "name") == "spawn_agent" =>
                {
                    counted(Counts::Spawn)
                }
                (Some("event_msg"), Some("token_count")) => {
                    let info = field(payload, "info");
                    // A rate-limit update alone carries no info.
                    if info.is_null() {
                        return Class::Uncountable;
                    }
                    let total =
                        info.pointer("/total_token_usage/total_tokens").and_then(Value::as_u64);
                    // Codex repeats its last report with each rate-limit update.
                    if total.is_some() && total == tail.last_total {
                        return Class::Duplicate;
                    }
                    let last = field(info, "last_token_usage");
                    let (Some(total), Some(input), Some(output)) =
                        (total, n(last, "input_tokens"), n(last, "output_tokens"))
                    else {
                        return Class::Lost { at, key: total.map_or(Key::None, Key::Total) };
                    };
                    // OpenAI counts cached input inside input_tokens, and leaves out a 0 cache
                    // count; its total_tokens is input + output. Priced as it says, unclamped.
                    let cached = n(last, "cached_input_tokens").unwrap_or(0);
                    counted(Counts::Tokens(Tokens {
                        model: None,
                        input: input.saturating_sub(cached),
                        output,
                        cache_read: cached,
                        cache_write: 0,
                        cache_write_1h: 0,
                        total: n(last, "total_tokens").unwrap_or(input.saturating_add(output)),
                        context: Some(input),
                        window: n(info, "model_context_window"),
                        key: Key::Total(total),
                    }))
                }
                _ => Class::Uncountable,
            }
        }
    }
}

/// Feeds each complete line appended to `tail.path` since `tail.offset` to `each` (`now` is
/// when, for a line it has to skip), at most
/// `step` bytes a call; a first read starts at most `first` bytes before the end, at the
/// first line that starts there. A file that shrank (rewritten) is read again from its start.
/// Returns whether the read reached the end of the file as it was, at a line's end (false on
/// any error, a backlog left, or a line still being written).
pub(super) fn read_new(
    tail: &mut Tail,
    (first, step): (u64, u64),
    now: u64,
    mut each: impl FnMut(&[u8], &mut Tail),
) -> bool {
    let Ok(mut file) = std::fs::File::open(&tail.path) else { return false };
    let Ok(len) = file.metadata().map(|m| m.len()) else { return false };
    if len < tail.offset {
        *tail = Tail { path: std::mem::take(&mut tail.path), ..Tail::default() };
    }
    // Bytes to drop through the first newline: the rest of a line the read starts inside.
    let mut skip_to_line = std::mem::take(&mut tail.in_long_line);
    if tail.offset == 0 {
        if len > first {
            // One byte early: a cut that falls on a line start drops only that newline.
            tail.offset = len.saturating_sub(first).saturating_sub(1);
            skip_to_line = true;
        } else {
            tail.covered_from = Some(0);
        }
    }
    if len == tail.offset {
        return true;
    }
    if file.seek(SeekFrom::Start(tail.offset)).is_err() {
        return false;
    }
    // This read reaches the end of the file as it is now; else a backlog stays for the next.
    let left = len.saturating_sub(tail.offset);
    let to_end = left <= step;
    let mut buf = Vec::new();
    if file.take(step.min(left)).read_to_end(&mut buf).is_err() {
        return false;
    }
    let Some(end) = memchr::memrchr(b'\n', &buf) else {
        if !to_end {
            // A line longer than a step: it cannot be read, so the day it falls in is unknown.
            tail.offset = tail.offset.saturating_add(buf.len() as u64);
            tail.in_long_line = true;
            tail.lose(now);
        } else if skip_to_line {
            tail.in_long_line = true;
        } else {
            // Else a line still being written: read again, whole, next time.
            return settled_end(tail, &buf, now);
        }
        return false;
    };
    let mut lines = buf.get(..end).unwrap_or_default().split(|b| *b == b'\n');
    if skip_to_line {
        lines.next();
    }
    for line in lines {
        if tail.covered_from.is_none() {
            let record = serde_json::from_slice::<Value>(line).ok();
            tail.covered_from = record.as_ref().and_then(timestamp);
        }
        each(line, tail);
    }
    tail.offset = tail.offset.saturating_add(end as u64).saturating_add(1);
    // Bytes past the last newline: a line still being written, read next time.
    match buf.get(end.saturating_add(1)..) {
        _ if !to_end => false,
        Some([]) | None => true,
        Some(rest) => settled_end(tail, rest, now),
    }
}

/// Whether `rest`, the bytes after a file's last newline, are its end for good: a line still
/// being written is read again, whole, next time, but one whose file has not been written for
/// [`LIVE_QUIET_MS`] is the cut-off end of a writer that died mid-line (a killed chat or
/// subagent), which never ends it. Before this, such a file read as never read to its end, so a
/// chat with one cut-off subagent transcript read as unmetered (`no_counters`) for as long as
/// its daemon ran, with its transcript found (2026-11-28: one way a found 35 MB goal chat on
/// fs-agent-lane-36 can read so; its tracker was not readable from here). A cut-off line that held a count makes its time's day unknown, as any
/// record that cannot be read does; it is read again should its line ever end.
fn settled_end(tail: &mut Tail, rest: &[u8], now: u64) -> bool {
    let Some(written) = modified_ms(&tail.path) else { return false };
    if written.saturating_add(LIVE_QUIET_MS) > now {
        return false;
    }
    if let Some(lost) = antigravity::settled_lost_at(rest, written) {
        tail.lose(lost);
    }
    true
}
