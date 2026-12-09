//! Zero-DOM parallel streaming scanners for Codex (`.jsonl` and `.jsonl.zst`) and Pi native
//! transcripts. Nested under [`super`] (`prompt_index_scan.rs`).

use std::fmt;
use std::fs::File;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

use memchr::memmem::Finder;
use serde::Deserialize;
use serde::de::{self, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};

use super::super::super::paging::PROMPT_INDEX_TEXT_CHARS;
use super::{
    BoundedText, ClaudeExtractedContent, CodexScanResult, MAX_RETAINED_LINE_BYTES,
    NativePromptEntry, STREAM_BUF_BYTES, parse_rfc3339_ms_u64, partition_newline_ranges, trim_crlf,
    worker_count,
};
use crate::adopt_replay::CODEX_CONTEXT;

/// Scans `[start .. end)` of a Codex rollout JSONL transcript in parallel with O(1) streaming
/// memory, matching `adopt_replay::Fold`'s exact event-msg vs annotated-item semantics.
pub(crate) fn scan_codex_range(
    path: &Path,
    start: u64,
    end: u64,
    initial_has_events: bool,
    initial_seen_annotated: bool,
) -> CodexScanResult {
    if end <= start {
        return CodexScanResult {
            entries: Vec::new(),
            has_events: initial_has_events,
            seen_annotated: initial_seen_annotated,
            needs_full_rescan: false,
        };
    }
    scan_codex_range_with_workers(
        path,
        start,
        end,
        initial_has_events,
        initial_seen_annotated,
        worker_count(end - start),
    )
}

/// Exposed to unit tests to assert bit-for-bit equivalence between `workers = 1` and `workers > 1`.
pub(crate) fn scan_codex_range_with_workers(
    path: &Path,
    start: u64,
    end: u64,
    initial_has_events: bool,
    initial_seen_annotated: bool,
    workers: usize,
) -> CodexScanResult {
    if end <= start {
        return CodexScanResult {
            entries: Vec::new(),
            has_events: initial_has_events,
            seen_annotated: initial_seen_annotated,
            needs_full_rescan: false,
        };
    }
    let ranges = partition_newline_ranges(path, start, end, workers.max(1));
    let chunks: Vec<CodexChunkResult> = if ranges.len() <= 1 {
        let Some(&(s, e)) = ranges.first() else {
            return CodexScanResult {
                entries: Vec::new(),
                has_events: initial_has_events,
                seen_annotated: initial_seen_annotated,
                needs_full_rescan: false,
            };
        };
        vec![scan_codex_chunk(path, s, e)]
    } else {
        std::thread::scope(|scope| {
            let handles: Vec<_> = ranges
                .into_iter()
                .map(|(s, e)| scope.spawn(move || scan_codex_chunk(path, s, e)))
                .collect();
            handles.into_iter().filter_map(|h| h.join().ok()).collect()
        })
    };

    merge_codex_chunks(chunks, start, initial_has_events, initial_seen_annotated)
}

fn merge_codex_chunks(
    chunks: Vec<CodexChunkResult>,
    start: u64,
    initial_has_events: bool,
    initial_seen_annotated: bool,
) -> CodexScanResult {
    let chunk_has_events = chunks.iter().any(|c| !c.events.is_empty());
    let first_annotated_offset = if initial_seen_annotated {
        Some(0)
    } else {
        chunks.iter().filter_map(|c| c.first_annotated_offset).min()
    };
    let has_events = initial_has_events || chunk_has_events;
    let seen_annotated = first_annotated_offset.is_some();

    if start > 0
        && !initial_has_events
        && !initial_seen_annotated
        && (chunk_has_events || seen_annotated)
    {
        return CodexScanResult {
            entries: Vec::new(),
            has_events,
            seen_annotated,
            needs_full_rescan: true,
        };
    }

    let mut turns: Vec<NativePromptEntry> = Vec::new();
    let mut items_before: Vec<NativePromptEntry> = Vec::new();
    let mut last_from_event: Option<bool> = None;
    let mut push_dedup = |entry: NativePromptEntry, from_event: bool| {
        // Codex versions that write both `event_msg/user_message` and an annotated
        // `response_item` for the same turn would otherwise emit duplicate consecutive entries.
        // Only deduplicate across the two different record streams (`last_from_event != from_event`)
        // so two legitimate identical consecutive user prompts are preserved.
        if last_from_event == Some(!from_event)
            && let Some(prev) = turns.last()
            && prev.text.trim() == entry.text.trim()
            && (prev.at == 0 || entry.at == 0 || (prev.at / 1000).abs_diff(entry.at / 1000) <= 5)
        {
            return;
        }
        last_from_event = Some(from_event);
        turns.push(entry);
    };
    for chunk in chunks {
        let mut ev = chunk.events.into_iter().peekable();
        let mut it = chunk.items.into_iter().peekable();
        // Interleave events and post-annotation items in ascending file offset order.
        loop {
            match (ev.peek(), it.peek()) {
                (Some(e), Some(i)) => {
                    if let Some(cut) = first_annotated_offset {
                        if i.offset < cut {
                            if let Some(entry) = it.next() {
                                items_before.push(entry);
                            }
                        } else if e.offset <= i.offset {
                            if let Some(entry) = ev.next() {
                                push_dedup(entry, true);
                            }
                        } else if let Some(entry) = it.next() {
                            push_dedup(entry, false);
                        }
                    } else {
                        if let Some(entry) = ev.next() {
                            push_dedup(entry, true);
                        }
                        if let Some(entry) = it.next() {
                            items_before.push(entry);
                        }
                    }
                }
                (Some(_), None) => {
                    if let Some(entry) = ev.next() {
                        push_dedup(entry, true);
                    }
                }
                (None, Some(_)) => {
                    if let Some(entry) = it.next() {
                        if first_annotated_offset.is_some_and(|cut| entry.offset >= cut) {
                            push_dedup(entry, false);
                        } else {
                            items_before.push(entry);
                        }
                    }
                }
                (None, None) => break,
            }
        }
    }

    let entries = if !turns.is_empty() || initial_has_events || initial_seen_annotated {
        turns
    } else {
        items_before
    };

    CodexScanResult { entries, has_events, seen_annotated, needs_full_rescan: false }
}

#[derive(Default)]
struct CodexExtractedContent {
    text: BoundedText,
    has_image: bool,
}

impl<'de> Deserialize<'de> for CodexExtractedContent {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct CodexContentVisitor;

        impl<'de> Visitor<'de> for CodexContentVisitor {
            type Value = CodexExtractedContent;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("array of Codex message content items")
            }

            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut out = CodexExtractedContent::default();
                while let Some(item) = seq.next_element::<CodexContentItemProbe>()? {
                    if let Some(t) = item.text
                        && !crate::prompt_context::is_context_text(&t)
                    {
                        out.text.push_block(&t);
                    }
                    if matches!(item.kind.as_deref(), Some("input_image" | "image")) {
                        out.has_image = true;
                    }
                }
                Ok(out)
            }

            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(CodexExtractedContent::default())
            }

            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                let mut out = CodexExtractedContent::default();
                if !crate::prompt_context::is_context_text(v) {
                    out.text.push_block(v);
                }
                Ok(out)
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(CodexExtractedContent::default())
            }
        }

        deserializer.deserialize_any(CodexContentVisitor)
    }
}

#[derive(Deserialize)]
struct CodexContentItemProbe {
    #[serde(rename = "type")]
    kind: Option<String>,
    text: Option<String>,
}

#[derive(Deserialize)]
struct CodexPassthroughProbe {
    content_item_kinds: Option<Vec<String>>,
}

/// Counts items in a JSON array without retaining their contents (e.g. `images: ["data:..."]`).
#[derive(Default)]
struct NonEmptyArray(bool);

impl<'de> Deserialize<'de> for NonEmptyArray {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ArrayPresenceVisitor;

        impl<'de> Visitor<'de> for ArrayPresenceVisitor {
            type Value = NonEmptyArray;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a JSON array")
            }

            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut any = false;
                while seq.next_element::<IgnoredAny>()?.is_some() {
                    any = true;
                }
                Ok(NonEmptyArray(any))
            }

            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(NonEmptyArray(false))
            }

            fn visit_str<E: de::Error>(self, _v: &str) -> Result<Self::Value, E> {
                Ok(NonEmptyArray(false))
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(NonEmptyArray(false))
            }
        }

        deserializer.deserialize_any(ArrayPresenceVisitor)
    }
}

#[derive(Deserialize)]
struct CodexPayloadProbe {
    #[serde(rename = "type")]
    kind: Option<String>,
    message: Option<String>,
    #[serde(default)]
    images: NonEmptyArray,
    role: Option<String>,
    content: Option<CodexExtractedContent>,
    internal_chat_message_metadata_passthrough: Option<CodexPassthroughProbe>,
}

#[derive(Deserialize)]
struct CodexLineProbe {
    #[serde(rename = "type")]
    kind: Option<String>,
    timestamp: Option<String>,
    payload: Option<CodexPayloadProbe>,
    // Legacy pre-0.32 unwrapped rollout fields.
    role: Option<String>,
    content: Option<CodexExtractedContent>,
}

#[derive(Default)]
struct CodexChunkResult {
    events: Vec<NativePromptEntry>,
    items: Vec<NativePromptEntry>,
    first_annotated_offset: Option<u64>,
}

fn is_typed_codex_user(kinds: &[String]) -> bool {
    kinds.iter().any(|k| k == "user.text" || k == "user.image")
        && kinds.iter().all(|k| k.starts_with("user."))
}

fn scan_codex_reader<R: Read>(input: R, start_offset: u64) -> CodexChunkResult {
    let mut reader = BufReader::with_capacity(STREAM_BUF_BYTES, input);
    let mut line = Vec::with_capacity(4096);
    let mut offset = start_offset;
    let mut out = CodexChunkResult::default();

    let find_user_message = Finder::new(b"\"user_message\"");
    let find_response_item = Finder::new(b"\"response_item\"");
    let find_user = Finder::new(b"\"user\"");
    let find_item_kinds = Finder::new(b"\"content_item_kinds\"");

    loop {
        if line.capacity() > MAX_RETAINED_LINE_BYTES {
            line = Vec::with_capacity(4096);
        } else {
            line.clear();
        }
        let n = match reader.read_until(b'\n', &mut line) {
            Ok(0) | Err(_) => break,
            Ok(n) => n,
        };
        let line_start = offset;
        offset += n as u64;

        let slice = trim_crlf(&line);
        if slice.is_empty() {
            continue;
        }
        process_codex_line(
            slice,
            line_start,
            offset,
            &find_user_message,
            &find_response_item,
            &find_user,
            &find_item_kinds,
            &mut out,
        );
    }

    out
}

fn scan_codex_chunk(path: &Path, start: u64, end: u64) -> CodexChunkResult {
    let Ok(mut file) = File::open(path) else {
        return CodexChunkResult::default();
    };
    if file.seek(SeekFrom::Start(start)).is_err() {
        return CodexChunkResult::default();
    }
    scan_codex_reader(file.take(end - start), start)
}

/// Streams a zstd-compressed Codex rollout (`.jsonl.zst`, used for rollouts older than 7 days)
/// through the exact same fixed-memory zero-DOM parser as uncompressed rollouts.
pub(crate) fn scan_codex_zst(path: &Path) -> CodexScanResult {
    let Ok(file) = File::open(path) else {
        return CodexScanResult::default();
    };
    let Ok(decoder) =
        zstd::stream::read::Decoder::new(BufReader::with_capacity(STREAM_BUF_BYTES, file))
    else {
        return CodexScanResult::default();
    };
    let chunk = scan_codex_reader(decoder, 0);
    merge_codex_chunks(vec![chunk], 0, false, false)
}

#[allow(clippy::too_many_arguments)]
fn process_codex_line(
    slice: &[u8],
    line_start: u64,
    line_end: u64,
    find_user_message: &Finder<'_>,
    find_response_item: &Finder<'_>,
    find_user: &Finder<'_>,
    find_item_kinds: &Finder<'_>,
    out: &mut CodexChunkResult,
) {
    let maybe_event = find_user_message.find(slice).is_some();
    let maybe_item = find_response_item.find(slice).is_some()
        && (find_user.find(slice).is_some() || find_item_kinds.find(slice).is_some());
    // Also support unwrapped legacy Codex rollouts (`{"role":"user","content":...}` without `payload`).
    let maybe_legacy = !maybe_event && !maybe_item && find_user.find(slice).is_some();
    if !maybe_event && !maybe_item && !maybe_legacy {
        return;
    }

    let Ok(probe) = serde_json::from_slice::<CodexLineProbe>(slice) else {
        return;
    };
    let Some(payload) = probe.payload else {
        // Legacy pre-0.32 unwrapped rollout line.
        if probe.role.as_deref() == Some("user")
            && let Some(content) = probe.content
        {
            let text = match content.text.finish_trimmed() {
                Some(text) => text,
                None if content.has_image => "[image]".to_owned(),
                None => return,
            };
            if !CODEX_CONTEXT.iter().any(|prefix| text.starts_with(prefix))
                && !crate::hub::paging::is_auto_resume_prompt_text(&text)
            {
                out.items.push(NativePromptEntry {
                    offset: line_start,
                    end: line_end,
                    at: parse_rfc3339_ms_u64(probe.timestamp.as_deref()),
                    text,
                    after_compaction: false,
                });
            }
        }
        return;
    };
    match probe.kind.as_deref() {
        Some("event_msg") if payload.kind.as_deref() == Some("user_message") => {
            let raw = payload.message.as_deref().map(str::trim).filter(|s| !s.is_empty());
            if raw.is_some_and(crate::hub::paging::is_auto_resume_prompt_text) {
                return;
            }
            let text = raw
                .map(|s| s.chars().take(PROMPT_INDEX_TEXT_CHARS).collect::<String>())
                .or_else(|| payload.images.0.then(|| "[image]".to_owned()));
            if let Some(text) = text {
                out.events.push(NativePromptEntry {
                    offset: line_start,
                    end: line_end,
                    at: parse_rfc3339_ms_u64(probe.timestamp.as_deref()),
                    text,
                    after_compaction: false,
                });
            }
        }
        Some("response_item") => {
            let kinds = payload
                .internal_chat_message_metadata_passthrough
                .as_ref()
                .and_then(|p| p.content_item_kinds.as_deref());
            if kinds.is_some() && out.first_annotated_offset.is_none() {
                out.first_annotated_offset = Some(line_start);
            }
            if payload.kind.as_deref() != Some("message") || payload.role.as_deref() != Some("user")
            {
                return;
            }
            let Some(content) = payload.content else {
                return;
            };
            let text = match content.text.finish_trimmed() {
                Some(text) => text,
                None if content.has_image => "[image]".to_owned(),
                None => return,
            };
            let accepted = match kinds {
                Some(kinds) => is_typed_codex_user(kinds),
                None => !CODEX_CONTEXT.iter().any(|prefix| text.starts_with(prefix)),
            };
            if accepted && !crate::hub::paging::is_auto_resume_prompt_text(&text) {
                out.items.push(NativePromptEntry {
                    offset: line_start,
                    end: line_end,
                    at: parse_rfc3339_ms_u64(probe.timestamp.as_deref()),
                    text,
                    after_compaction: false,
                });
            }
        }
        _ => {}
    }
}

#[derive(Deserialize)]
struct CodexMetaPayloadProbe {
    forked_from_id: Option<String>,
}

#[derive(Deserialize)]
struct CodexMetaHeaderProbe {
    #[serde(rename = "type")]
    kind: Option<String>,
    payload: Option<CodexMetaPayloadProbe>,
}

/// Reads only line 1 of a Codex rollout (`.jsonl` or `.jsonl.zst`) to discover `forked_from_id`
/// for multi-file chain resolution without reading the full file.
pub(crate) fn read_codex_forked_from_id(path: &Path) -> Option<String> {
    let file = File::open(path).ok()?;
    let mut line = Vec::with_capacity(4096);
    if path.extension().is_some_and(|e| e == "zst") {
        let dec = zstd::stream::read::Decoder::new(BufReader::with_capacity(8192, file)).ok()?;
        let mut reader = BufReader::with_capacity(8192, dec);
        let _ = reader.read_until(b'\n', &mut line);
    } else {
        let mut reader = BufReader::with_capacity(8192, file);
        let _ = reader.read_until(b'\n', &mut line);
    }
    let slice = trim_crlf(&line);
    let probe: CodexMetaHeaderProbe = serde_json::from_slice(slice).ok()?;
    if probe.kind.as_deref() != Some("session_meta") {
        return None;
    }
    probe.payload?.forked_from_id.filter(|id| !id.is_empty() && crate::adopt::is_bare_id(id))
}

// ---------------------------------------------------------------------------
// Pi zero-DOM streaming parser (supports `parentSession` multi-file chains)
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct PiHeaderProbe {
    #[serde(rename = "type")]
    kind: Option<String>,
    #[serde(rename = "parentSession")]
    parent_session: Option<String>,
}

#[derive(Deserialize)]
struct PiMessageProbe {
    role: Option<String>,
    content: Option<ClaudeExtractedContent>,
}

#[derive(Deserialize)]
struct PiLineProbe {
    #[serde(rename = "type")]
    kind: Option<String>,
    timestamp: Option<String>,
    message: Option<PiMessageProbe>,
}

/// Reads line 1 of a Pi `.jsonl` session file to discover its `parentSession` path if branched.
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn read_pi_parent_session(path: &Path) -> Option<PathBuf> {
    let file = File::open(path).ok()?;
    let mut reader = BufReader::with_capacity(8192, file);
    let mut line = Vec::with_capacity(1024);
    let _ = reader.read_until(b'\n', &mut line);
    let probe: PiHeaderProbe = serde_json::from_slice(trim_crlf(&line)).ok()?;
    if probe.kind.as_deref() != Some("session") {
        return None;
    }
    probe.parent_session.filter(|s| !s.is_empty()).map(PathBuf::from)
}

/// Scans `[start .. end)` of a Pi JSONL session file in parallel with O(1) streaming memory.
pub(crate) fn scan_pi_range(path: &Path, start: u64, end: u64) -> Vec<NativePromptEntry> {
    if end <= start {
        return Vec::new();
    }
    scan_pi_range_with_workers(path, start, end, worker_count(end - start))
}

pub(crate) fn scan_pi_range_with_workers(
    path: &Path,
    start: u64,
    end: u64,
    workers: usize,
) -> Vec<NativePromptEntry> {
    if end <= start {
        return Vec::new();
    }
    let ranges = partition_newline_ranges(path, start, end, workers.max(1));
    if ranges.len() <= 1 {
        let Some(&(s, e)) = ranges.first() else {
            return Vec::new();
        };
        return scan_pi_chunk(path, s, e);
    }
    let chunks: Vec<Vec<NativePromptEntry>> = std::thread::scope(|scope| {
        let handles: Vec<_> = ranges
            .into_iter()
            .map(|(s, e)| scope.spawn(move || scan_pi_chunk(path, s, e)))
            .collect();
        handles.into_iter().filter_map(|h| h.join().ok()).collect()
    });
    let total: usize = chunks.iter().map(Vec::len).sum();
    let mut merged = Vec::with_capacity(total);
    for chunk in chunks {
        merged.extend(chunk);
    }
    merged
}

fn scan_pi_chunk(path: &Path, start: u64, end: u64) -> Vec<NativePromptEntry> {
    let Ok(mut file) = File::open(path) else {
        return Vec::new();
    };
    if file.seek(SeekFrom::Start(start)).is_err() {
        return Vec::new();
    }
    let mut reader = BufReader::with_capacity(STREAM_BUF_BYTES, file.take(end - start));
    let mut line = Vec::with_capacity(4096);
    let mut offset = start;
    let mut entries = Vec::new();
    let find_message = Finder::new(b"\"message\"");
    let find_user = Finder::new(b"\"user\"");

    loop {
        if line.capacity() > MAX_RETAINED_LINE_BYTES {
            line = Vec::with_capacity(4096);
        } else {
            line.clear();
        }
        let n = match reader.read_until(b'\n', &mut line) {
            Ok(0) | Err(_) => break,
            Ok(n) => n,
        };
        let line_start = offset;
        offset += n as u64;
        let slice = trim_crlf(&line);
        if slice.is_empty() || find_message.find(slice).is_none() || find_user.find(slice).is_none()
        {
            continue;
        }
        let Ok(probe) = serde_json::from_slice::<PiLineProbe>(slice) else {
            continue;
        };
        if probe.kind.as_deref() != Some("message") {
            continue;
        }
        let Some(msg) = probe.message else {
            continue;
        };
        if msg.role.as_deref() != Some("user") {
            continue;
        }
        let Some(content) = msg.content else {
            continue;
        };
        let text = match content.text.finish_trimmed() {
            Some(text) => text,
            None if content.has_image => "[image]".to_owned(),
            None if content.has_document => "[attachment]".to_owned(),
            None => continue,
        };
        entries.push(NativePromptEntry {
            offset: line_start,
            end: offset,
            at: parse_rfc3339_ms_u64(probe.timestamp.as_deref()),
            text,
            after_compaction: false,
        });
    }
    entries
}
