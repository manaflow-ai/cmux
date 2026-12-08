//! Zero-DOM parallel streaming scanners for native harness transcripts (Claude Code and Codex).
//!
//! Designed for constant streaming memory and deterministic multi-core parallelism:
//! - Every worker reads through a fixed 64 KiB [`BufReader`] and reclaims oversized line buffers
//!   immediately after scanning (base64 image lines never pin heap across the rest of a file).
//! - SIMD pre-filtering ([`memchr::memmem::Finder`]) discards ~99% of non-prompt lines without
//!   invoking `serde_json`, while never rejecting pasted prose that mentions `"tool_result"`.
//! - Candidate lines are deserialized through tiny typed [`serde::Deserialize`] probes that drop
//!   unknown fields (including multi-MB base64 media payloads) via [`serde::de::IgnoredAny`] with
//!   zero `serde_json::Value` DOM allocation and cap extracted preview text on the fly.
//! - Files above [`PARALLEL_THRESHOLD_BYTES`] are partitioned on exact newline boundaries and
//!   merged deterministically so `workers = 1` and `workers = N` produce bit-for-bit identical
//!   output.

use std::fmt;
use std::fs::File;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

use memchr::memmem::Finder;
use serde::de::{self, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde::{Deserialize, Serialize};

use super::super::paging::PROMPT_INDEX_TEXT_CHARS;
use crate::adopt_replay::{CODEX_CONTEXT, ECHOES};

/// Fixed per-worker streaming buffer (64 KiB) so memory stays O(workers) regardless of file size.
const STREAM_BUF_BYTES: usize = 64 << 10;
/// Only fan out across chunks when a byte range exceeds 4 MiB.
const PARALLEL_THRESHOLD_BYTES: u64 = 4 << 20;
/// Minimum chunk size per worker so thread overhead never dominates.
const MIN_CHUNK_BYTES: u64 = 2 << 20;
/// Cap worker threads per scan to stay polite under concurrent opens.
const MAX_WORKERS: usize = 8;
/// Upper bound on a worker's reusable JSONL line buffer; oversized lines (e.g. base64 images) are
/// released immediately after scanning so peak heap never stays pinned across the rest of a file.
const MAX_RETAINED_LINE_BYTES: usize = 256 << 10;
/// Extra leading chars kept before trimming so leading whitespace never truncates an echo prefix.
const PREVIEW_ACCUM_BUDGET: usize = PROMPT_INDEX_TEXT_CHARS + 64;

/// Which native transcript format a source file uses.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum TranscriptFamily {
    Claude,
    Codex,
    Pi,
}

/// A single user prompt extracted from a native transcript JSONL file.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct NativePromptEntry {
    /// Byte offset of the start of this prompt's JSONL line.
    pub offset: u64,
    /// Byte offset immediately after this prompt's JSONL line (newline included when present).
    pub end: u64,
    /// Timestamp in epoch ms (0 when missing).
    pub at: u64,
    /// Truncated prompt preview (`<= PROMPT_INDEX_TEXT_CHARS` chars).
    pub text: String,
    /// Whether a Claude Code compaction summary preceded this prompt.
    #[serde(default, skip_serializing_if = "is_false")]
    pub after_compaction: bool,
}

fn is_false(v: &bool) -> bool {
    !*v
}

#[derive(Debug, Default)]
pub(crate) struct ClaudeScanResult {
    pub entries: Vec<NativePromptEntry>,
    pub trailing_compaction: bool,
}

#[derive(Debug, Default)]
pub(crate) struct CodexScanResult {
    pub entries: Vec<NativePromptEntry>,
    pub has_events: bool,
    pub seen_annotated: bool,
    /// Set when an incremental tail scan transitioned a previously item-only rollout into an
    /// event/annotated rollout so the caller knows to perform a clean full-file scan once.
    pub needs_full_rescan: bool,
}

fn worker_count(len: u64) -> usize {
    if len < PARALLEL_THRESHOLD_BYTES {
        return 1;
    }
    let cores = std::thread::available_parallelism().map(usize::from).unwrap_or(4);
    let by_size = (len / MIN_CHUNK_BYTES) as usize;
    cores.min(MAX_WORKERS).min(by_size.max(1)).max(1)
}

/// Scans `[start .. end)` of a Claude JSONL transcript in parallel with O(1) streaming memory.
pub(crate) fn scan_claude_range(
    path: &Path,
    start: u64,
    end: u64,
    initial_compaction: bool,
) -> ClaudeScanResult {
    if end <= start {
        return ClaudeScanResult { entries: Vec::new(), trailing_compaction: initial_compaction };
    }
    scan_claude_range_with_workers(path, start, end, initial_compaction, worker_count(end - start))
}

/// Exposed to unit tests to assert bit-for-bit equivalence between `workers = 1` and `workers > 1`.
pub(crate) fn scan_claude_range_with_workers(
    path: &Path,
    start: u64,
    end: u64,
    initial_compaction: bool,
    workers: usize,
) -> ClaudeScanResult {
    if end <= start {
        return ClaudeScanResult { entries: Vec::new(), trailing_compaction: initial_compaction };
    }
    let ranges = partition_newline_ranges(path, start, end, workers.max(1));
    if ranges.len() <= 1 {
        let Some(&(s, e)) = ranges.first() else {
            return ClaudeScanResult {
                entries: Vec::new(),
                trailing_compaction: initial_compaction,
            };
        };
        return scan_claude_chunk(path, s, e, initial_compaction);
    }

    let chunks: Vec<ClaudeScanResult> = std::thread::scope(|scope| {
        let handles: Vec<_> = ranges
            .into_iter()
            .enumerate()
            .map(|(idx, (s, e))| {
                let init = if idx == 0 { initial_compaction } else { false };
                scope.spawn(move || scan_claude_chunk(path, s, e, init))
            })
            .collect();
        handles.into_iter().filter_map(|h| h.join().ok()).collect()
    });

    // Deterministic merge: propagate `trailing_compaction` across chunk boundaries onto the first
    // prompt of the next non-empty chunk.
    let total_entries: usize = chunks.iter().map(|c| c.entries.len()).sum();
    let mut merged = Vec::with_capacity(total_entries);
    let mut carry_compaction = false;
    for mut chunk in chunks {
        if carry_compaction && let Some(first) = chunk.entries.first_mut() {
            first.after_compaction = true;
            carry_compaction = false;
        }
        merged.extend(chunk.entries);
        carry_compaction |= chunk.trailing_compaction;
    }

    ClaudeScanResult { entries: merged, trailing_compaction: carry_compaction }
}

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

    let mut turns = Vec::new();
    let mut items_before = Vec::new();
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
                                turns.push(entry);
                            }
                        } else if let Some(entry) = it.next() {
                            turns.push(entry);
                        }
                    } else {
                        if let Some(entry) = ev.next() {
                            turns.push(entry);
                        }
                        if let Some(entry) = it.next() {
                            items_before.push(entry);
                        }
                    }
                }
                (Some(_), None) => {
                    if let Some(entry) = ev.next() {
                        turns.push(entry);
                    }
                }
                (None, Some(_)) => {
                    if let Some(entry) = it.next() {
                        if first_annotated_offset.is_some_and(|cut| entry.offset >= cut) {
                            turns.push(entry);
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

/// Splits `[start .. end)` into `<= workers` exact newline-aligned disjoint byte ranges.
fn partition_newline_ranges(path: &Path, start: u64, end: u64, workers: usize) -> Vec<(u64, u64)> {
    if end <= start {
        return Vec::new();
    }
    if workers <= 1 {
        return vec![(start, end)];
    }
    let Ok(mut file) = File::open(path) else {
        return vec![(start, end)];
    };
    let len = end - start;
    let step = len / (workers as u64);
    if step == 0 {
        return vec![(start, end)];
    }

    let mut boundaries = Vec::with_capacity(workers + 1);
    boundaries.push(start);
    let mut buf = [0u8; 4096];

    for i in 1..workers {
        let target = start + (i as u64) * step;
        if target >= end {
            break;
        }
        let last = *boundaries.last().unwrap_or(&start);
        if target <= last {
            continue;
        }
        let aligned = find_next_newline(&mut file, target, end, &mut buf);
        if aligned > last && aligned < end {
            boundaries.push(aligned);
        }
    }
    boundaries.push(end);

    boundaries.windows(2).map(|w| (w[0], w[1])).filter(|(s, e)| e > s).collect()
}

/// Advances from `from` to the byte immediately following the next `b'\n'`, clamped to `end`.
fn find_next_newline(file: &mut File, mut pos: u64, end: u64, buf: &mut [u8]) -> u64 {
    if file.seek(SeekFrom::Start(pos)).is_err() {
        return end;
    }
    while pos < end {
        let want = ((end - pos) as usize).min(buf.len());
        match file.read(&mut buf[..want]) {
            Ok(0) | Err(_) => return end,
            Ok(n) => {
                if let Some(rel) = memchr::memchr(b'\n', &buf[..n]) {
                    return pos + (rel as u64) + 1;
                }
                pos += n as u64;
            }
        }
    }
    end
}

fn trim_crlf(bytes: &[u8]) -> &[u8] {
    let mut end = bytes.len();
    if end > 0 && bytes[end - 1] == b'\n' {
        end -= 1;
    }
    if end > 0 && bytes[end - 1] == b'\r' {
        end -= 1;
    }
    &bytes[..end]
}

fn parse_rfc3339_ms_u64(text: Option<&str>) -> u64 {
    text.and_then(cmux_chat_index::time::parse_rfc3339_ms)
        .and_then(|ms| u64::try_from(ms).ok())
        .unwrap_or(0)
}

/// Bounded accumulator for prompt preview text: caps stored characters at `PREVIEW_ACCUM_BUDGET`
/// so multi-MB pasted logs never allocate large buffers while streaming.
#[derive(Default)]
struct BoundedText {
    buf: String,
    chars: usize,
}

impl BoundedText {
    fn push_block(&mut self, block: &str) {
        if self.chars >= PREVIEW_ACCUM_BUDGET {
            return;
        }
        if !self.buf.is_empty() && !block.is_empty() {
            self.buf.push('\n');
            self.chars += 1;
        }
        for ch in block.chars() {
            if self.chars >= PREVIEW_ACCUM_BUDGET {
                break;
            }
            self.buf.push(ch);
            self.chars += 1;
        }
    }

    fn finish_trimmed(self) -> Option<String> {
        let trimmed = self.buf.trim();
        if trimmed.is_empty() {
            return None;
        }
        Some(trimmed.chars().take(PROMPT_INDEX_TEXT_CHARS).collect())
    }
}

// ---------------------------------------------------------------------------
// Claude Code zero-DOM streaming parser
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct ClaudeOrigin {
    kind: Option<String>,
}

#[derive(Default)]
struct ClaudeExtractedContent {
    has_tool_result: bool,
    has_image: bool,
    has_document: bool,
    text: BoundedText,
}

impl<'de> Deserialize<'de> for ClaudeExtractedContent {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ContentVisitor;

        impl<'de> Visitor<'de> for ContentVisitor {
            type Value = ClaudeExtractedContent;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a string or array of Claude content blocks")
            }

            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                let mut out = ClaudeExtractedContent::default();
                out.text.push_block(v);
                Ok(out)
            }

            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut out = ClaudeExtractedContent::default();
                while let Some(block) = seq.next_element::<ClaudeBlockProbe>()? {
                    match block.kind.as_deref() {
                        Some("tool_result") => out.has_tool_result = true,
                        Some("text") => {
                            if let Some(t) = block.text
                                && !crate::prompt_context::is_context_text(&t)
                            {
                                out.text.push_block(&t);
                            }
                        }
                        Some("image") => out.has_image = true,
                        Some("document") => out.has_document = true,
                        _ => {}
                    }
                }
                Ok(out)
            }

            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(ClaudeExtractedContent::default())
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(ClaudeExtractedContent::default())
            }
        }

        deserializer.deserialize_any(ContentVisitor)
    }
}

/// Only inspects `type` and `text` on each block; all other keys (including multi-MB base64
/// `source` payloads and `tool_result` outputs) are skipped via serde's `IgnoredAny`.
#[derive(Deserialize)]
struct ClaudeBlockProbe {
    #[serde(rename = "type")]
    kind: Option<String>,
    text: Option<String>,
}

#[derive(Deserialize)]
struct ClaudeMessageProbe {
    content: Option<ClaudeExtractedContent>,
}

#[derive(Deserialize)]
struct ClaudeLineProbe {
    #[serde(rename = "type")]
    kind: Option<String>,
    #[serde(rename = "isSidechain", default)]
    is_sidechain: bool,
    #[serde(rename = "isCompactSummary", default)]
    is_compact_summary: bool,
    #[serde(rename = "isMeta", default)]
    is_meta: bool,
    origin: Option<ClaudeOrigin>,
    timestamp: Option<String>,
    message: Option<ClaudeMessageProbe>,
}

enum ClaudeLineOutcome {
    Skip,
    Compaction,
    Prompt { at: u64, text: String },
}

fn parse_claude_line(slice: &[u8]) -> ClaudeLineOutcome {
    let Ok(probe) = serde_json::from_slice::<ClaudeLineProbe>(slice) else {
        return ClaudeLineOutcome::Skip;
    };
    if probe.is_compact_summary {
        return ClaudeLineOutcome::Compaction;
    }
    if probe.is_sidechain || probe.is_meta {
        return ClaudeLineOutcome::Skip;
    }
    if let Some(kind) = probe.origin.as_ref().and_then(|o| o.kind.as_deref())
        && kind != "human"
    {
        return ClaudeLineOutcome::Skip;
    }
    if probe.kind.as_deref() != Some("user") {
        return ClaudeLineOutcome::Skip;
    }
    let Some(content) = probe.message.and_then(|m| m.content) else {
        return ClaudeLineOutcome::Skip;
    };
    if content.has_tool_result {
        return ClaudeLineOutcome::Skip;
    }
    let text = match content.text.finish_trimmed() {
        Some(text) => {
            if ECHOES.iter().any(|prefix| text.starts_with(prefix)) {
                return ClaudeLineOutcome::Skip;
            }
            text
        }
        None if content.has_image => "[image]".to_owned(),
        None if content.has_document => "[attachment]".to_owned(),
        None => return ClaudeLineOutcome::Skip,
    };
    ClaudeLineOutcome::Prompt { at: parse_rfc3339_ms_u64(probe.timestamp.as_deref()), text }
}

/// Streams a single newline-aligned Claude JSONL slice `[start .. end)` in O(1) memory.
fn scan_claude_chunk(
    path: &Path,
    start: u64,
    end: u64,
    initial_compaction: bool,
) -> ClaudeScanResult {
    let Ok(mut file) = File::open(path) else {
        return ClaudeScanResult { entries: Vec::new(), trailing_compaction: initial_compaction };
    };
    if file.seek(SeekFrom::Start(start)).is_err() {
        return ClaudeScanResult { entries: Vec::new(), trailing_compaction: initial_compaction };
    }

    let mut reader = BufReader::with_capacity(STREAM_BUF_BYTES, file.take(end - start));
    let mut line = Vec::with_capacity(4096);
    let mut offset = start;
    let mut entries = Vec::new();
    let mut pending_compaction = initial_compaction;

    // Screen only for `"user"` or `"isCompactSummary"`. Never pre-reject on raw `"tool_result"`
    // bytes so a user prompt that pastes JSON containing `"type":"tool_result"` is preserved.
    let find_user = Finder::new(b"\"user\"");
    let find_compact = Finder::new(b"\"isCompactSummary\"");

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
        if find_compact.find(slice).is_none() && find_user.find(slice).is_none() {
            continue;
        }

        match parse_claude_line(slice) {
            ClaudeLineOutcome::Skip => {}
            ClaudeLineOutcome::Compaction => {
                pending_compaction = true;
            }
            ClaudeLineOutcome::Prompt { at, text } => {
                entries.push(NativePromptEntry {
                    offset: line_start,
                    end: offset,
                    at,
                    text,
                    after_compaction: std::mem::take(&mut pending_compaction),
                });
            }
        }
    }

    ClaudeScanResult { entries, trailing_compaction: pending_compaction }
}

// ---------------------------------------------------------------------------
// Codex rollout zero-DOM streaming parser
// ---------------------------------------------------------------------------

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
            if !CODEX_CONTEXT.iter().any(|prefix| text.starts_with(prefix)) {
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
            let text = payload
                .message
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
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
            if accepted {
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
