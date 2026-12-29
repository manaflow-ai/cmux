//! Hierarchical memory for the Chief: an append-only line log with power-of-two
//! summary nodes (`lo-hi`) covering aligned ranges `[lo, hi]`. Port of
//! `mux/host/src/memory.ts` (same cuts, ranges and prompt text).

use std::collections::BTreeMap;
use std::fmt::Write as _;

use crate::acp::is_js_whitespace;

/// Maximum UTF-8 bytes of one memory log line (including its `…` when cut).
pub const MAX_LINE_BYTES: usize = 280;
/// Lines of memory shown at session start (the wake budget).
pub const DEFAULT_WAKE_BUDGET: usize = 96;

/// An inclusive range `[lo, hi]` of 0-based log lines.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Range {
    pub lo: u64,
    pub hi: u64,
}

impl Range {
    pub const fn new(lo: u64, hi: u64) -> Self {
        Self { lo, hi }
    }

    /// Number of lines covered.
    pub const fn size(self) -> u64 {
        self.hi.saturating_sub(self.lo).saturating_add(1)
    }

    /// Aligned power-of-two block: size is a power of two and `lo` is a multiple of it.
    pub const fn is_aligned(self) -> bool {
        if self.hi < self.lo {
            return false;
        }
        let size = self.size();
        size.is_power_of_two() && self.lo.is_multiple_of(size)
    }

    /// The two half-size children of an aligned range of size >= 2.
    pub const fn children(self) -> (Range, Range) {
        let half = self.size() / 2;
        (
            Range::new(self.lo, self.lo.saturating_add(half).saturating_sub(1)),
            Range::new(self.lo.saturating_add(half), self.hi),
        )
    }

    /// `lo-hi`, the summary's file and view name.
    pub fn key(self) -> String {
        format!("{}-{}", self.lo, self.hi)
    }

    /// Parses `lo-hi`.
    pub fn parse(text: &str) -> Option<Self> {
        let (lo, hi) = text.split_once('-')?;
        let (lo, hi) = (lo.trim().parse().ok()?, hi.trim().parse().ok()?);
        (lo <= hi).then_some(Self { lo, hi })
    }
}

/// Read side of a memory store (the host implements this over `log.jsonl` and `nodes/`).
pub trait MemoryStore {
    fn length(&self) -> u64;
    /// Raw lines `[start, end)`.
    fn read(&self, start: u64, end: u64) -> Vec<String>;
    /// Summary text for an aligned range, if compacted.
    fn node(&self, range: Range) -> Option<String>;
}

/// In-memory store for tests and corpus runs.
#[derive(Debug, Default, Clone)]
pub struct ArrayMemoryStore {
    pub lines: Vec<String>,
    pub nodes: BTreeMap<Range, String>,
}

impl MemoryStore for ArrayMemoryStore {
    fn length(&self) -> u64 {
        self.lines.len() as u64
    }

    fn read(&self, start: u64, end: u64) -> Vec<String> {
        let end = usize::try_from(end).unwrap_or(usize::MAX).min(self.lines.len());
        let start = usize::try_from(start).unwrap_or(usize::MAX).min(end);
        self.lines.get(start..end).unwrap_or_default().to_vec()
    }

    fn node(&self, range: Range) -> Option<String> {
        self.nodes.get(&range).cloned()
    }
}

/// Collapses runs of JS whitespace into single ASCII spaces in one pass.
fn collapse_ws(text: &str) -> String {
    let mut flat = String::with_capacity(text.len().min(512));
    for word in text.split(is_js_whitespace) {
        if !word.is_empty() {
            if !flat.is_empty() {
                flat.push(' ');
            }
            flat.push_str(word);
        }
    }
    flat
}

/// Finds the byte index where `rest` (already collapsed, `rest.len() > MAX_LINE_BYTES`) should be
/// cut to leave room for the 3-byte `…`, matching the UTF-16 unit word-boundary rule in O(MAX_LINE_BYTES)
/// without allocating a `Vec<u16>`.
fn next_cut_byte(rest: &str) -> usize {
    let max_body = MAX_LINE_BYTES.saturating_sub(3);
    let mut u16_pos = 0usize;
    let mut last_space: Option<(usize, usize)> = None;
    let mut cut_byte = rest.len();
    let mut cut_u16 = 0usize;
    let mut char_at_cut = None;
    for (byte_idx, ch) in rest.char_indices() {
        let next_byte = byte_idx.saturating_add(ch.len_utf8());
        if next_byte > max_body {
            cut_byte = byte_idx;
            cut_u16 = u16_pos;
            char_at_cut = Some(ch);
            break;
        }
        if ch == ' ' {
            last_space = Some((u16_pos, byte_idx));
        }
        u16_pos = u16_pos.saturating_add(ch.len_utf16());
    }
    // `lastIndexOf(" ", cut)` is inclusive of index `cut`: if the char at `cut` is `' '`,
    // `space == cut` and `space * 2 > cut` (for cut > 0) keeps `cut_byte` unchanged.
    if char_at_cut != Some(' ')
        && let Some((space_u16, space_byte)) = last_space
        && space_u16.saturating_mul(2) > cut_u16
    {
        return space_byte;
    }
    cut_byte
}

/// Splits text into log lines of at most [`MAX_LINE_BYTES`], on word
/// boundaries where possible; a cut line ends with `…`. Whitespace is the
/// JavaScript set; a cut never splits a surrogate pair.
pub fn to_lines(text: &str) -> Vec<String> {
    let flat = collapse_ws(text);
    if flat.is_empty() {
        return Vec::new();
    }
    if flat.len() <= MAX_LINE_BYTES {
        return vec![flat];
    }
    let mut lines = Vec::with_capacity(flat.len() / 200 + 1);
    let mut rest = flat.as_str();
    while rest.len() > MAX_LINE_BYTES {
        let cut = next_cut_byte(rest);
        let head = rest.get(..cut).unwrap_or(rest).trim_end_matches(is_js_whitespace);
        let mut line = String::with_capacity(head.len().saturating_add(3));
        line.push_str(head);
        line.push('…');
        lines.push(line);
        rest = rest.get(cut..).unwrap_or("").trim_start_matches(is_js_whitespace);
    }
    if !rest.is_empty() {
        lines.push(rest.to_owned());
    }
    lines
}

/// Older blocks first: the binary decomposition of `[0, length)`.
pub fn decompose(length: u64) -> Vec<Range> {
    let mut blocks = Vec::new();
    if length == 0 {
        return blocks;
    }
    let mut lo = 0u64;
    let shift = 63u32.saturating_sub(length.leading_zeros());
    let mut bit = 1u64 << shift;
    while bit >= 1 {
        if length.saturating_sub(lo) >= bit {
            blocks.push(Range::new(lo, lo.saturating_add(bit).saturating_sub(1)));
            lo = lo.saturating_add(bit);
        }
        bit >>= 1;
    }
    blocks
}

/// The ranges wake shows: the decomposition, then the newest multi-line block
/// split while the view stays within `budget` entries.
pub fn wake_cover(length: u64, budget: usize) -> Vec<Range> {
    let mut cover = decompose(length);
    loop {
        let Some(index) = cover.iter().rposition(|range| range.size() > 1) else {
            return cover;
        };
        if cover.len().saturating_add(1) > budget {
            return cover;
        }
        let Some(range) = cover.get(index).copied() else {
            return cover;
        };
        let (left, right) = range.children();
        cover.splice(index..=index, [left, right]);
    }
}

/// What wake shows, and the multi-line ranges in its cover with no summary
/// yet (compaction work).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WakeView {
    pub text: String,
    pub missing: Vec<Range>,
}

fn summary_of(store: &impl MemoryStore, range: Range) -> Option<String> {
    store.node(range).filter(|s| !s.is_empty())
}

fn push_line_prefix(out: &mut String, range: Range) {
    if !out.is_empty() {
        out.push('\n');
    }
    if range.lo == range.hi {
        let _ = write!(out, "#{} ", range.lo);
    } else {
        let _ = write!(out, "#{}-{} ", range.lo, range.hi);
    }
}

/// Renders what the Chief remembers within `budget` lines. A range without a
/// summary is shown through its children, down to raw lines.
pub fn wake(store: &impl MemoryStore, budget: usize) -> WakeView {
    let length = store.length();
    if length == 0 {
        return WakeView { text: String::new(), missing: Vec::new() };
    }
    let cover = wake_cover(length, budget);
    let mut missing = Vec::new();
    let mut text = String::new();
    for range in cover {
        if range.size() == 1 {
            render_single(store, range.lo, &mut text);
        } else if let Some(summary) = summary_of(store, range) {
            push_line_prefix(&mut text, range);
            text.push_str(&summary);
        } else {
            missing.push(range);
            let (left, right) = range.children();
            render(store, left, &mut text);
            render(store, right, &mut text);
        }
    }
    WakeView { text, missing }
}

fn render_single(store: &impl MemoryStore, lo: u64, out: &mut String) {
    let line = store.read(lo, lo.saturating_add(1)).into_iter().next().unwrap_or_default();
    push_line_prefix(out, Range::new(lo, lo));
    out.push_str(&line);
}

fn render(store: &impl MemoryStore, range: Range, out: &mut String) {
    if range.size() == 1 {
        render_single(store, range.lo, out);
        return;
    }
    if let Some(summary) = summary_of(store, range) {
        push_line_prefix(out, range);
        out.push_str(&summary);
        return;
    }
    let (left, right) = range.children();
    render(store, left, out);
    render(store, right, out);
}

/// What a summary is made of: its two child summaries, or the raw lines at
/// the bottom. A range that is not aligned (or covers at most two lines)
/// returns its raw lines, unnumbered, as the TypeScript does.
pub fn zoom(store: &impl MemoryStore, range: Range) -> Vec<String> {
    if range.size() <= 2 || !range.is_aligned() {
        return store.read(range.lo, range.hi.saturating_add(1));
    }
    let (left, right) = range.children();
    let mut out = Vec::new();
    for part in [left, right] {
        match summary_of(store, part) {
            Some(summary) => out.push(format!("#{} {summary}", part.key())),
            None => out.extend(
                store
                    .read(part.lo, part.hi.saturating_add(1))
                    .into_iter()
                    .enumerate()
                    .map(|(i, line)| format!("#{} {line}", part.lo.saturating_add(i as u64))),
            ),
        }
    }
    out
}

/// The next summary compaction should write for `targets`, children first:
/// the smallest missing range whose two children are known (a child is
/// known when it is one line or has a summary). `None` when every target
/// has a summary. The host asks the summarizer and stores the result, then
/// calls this again (the TypeScript `compact` loop, one step at a time).
pub fn next_compaction(store: &impl MemoryStore, targets: &[Range]) -> Option<CompactionStep> {
    enum Visit {
        Known(String),
        Step(CompactionStep),
    }

    fn visit(store: &impl MemoryStore, range: Range) -> Visit {
        if range.size() == 1 {
            let line = store
                .read(range.lo, range.lo.saturating_add(1))
                .into_iter()
                .next()
                .unwrap_or_default();
            return Visit::Known(line);
        }
        if let Some(summary) = summary_of(store, range) {
            return Visit::Known(summary);
        }
        let (left, right) = range.children();
        let left_text = match visit(store, left) {
            Visit::Step(step) => return Visit::Step(step),
            Visit::Known(text) => text,
        };
        let right_text = match visit(store, right) {
            Visit::Step(step) => return Visit::Step(step),
            Visit::Known(text) => text,
        };
        Visit::Step(CompactionStep {
            range,
            left: left_text,
            right: right_text,
            level: range.size().trailing_zeros(),
        })
    }

    for &range in targets {
        if range.size() == 1 || summary_of(store, range).is_some() {
            continue;
        }
        if let Visit::Step(step) = visit(store, range) {
            return Some(step);
        }
    }
    None
}

/// One summary to write: merge `left` and `right` into one line for `range`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CompactionStep {
    pub range: Range,
    pub left: String,
    pub right: String,
    pub level: u32,
}

/// A summarizer reply cut to one log line (bounded O(MAX_LINE_BYTES) work even on huge inputs).
pub fn clip_summary(text: &str) -> String {
    let mut flat = String::with_capacity(text.len().min(MAX_LINE_BYTES.saturating_add(16)));
    let mut truncated = false;
    for word in text.split(is_js_whitespace) {
        if word.is_empty() {
            continue;
        }
        if !flat.is_empty() {
            flat.push(' ');
        }
        if flat.len().saturating_add(word.len()) > MAX_LINE_BYTES {
            // Append only enough of `word` past `MAX_LINE_BYTES` to find the exact cut point.
            let need = MAX_LINE_BYTES.saturating_add(4).saturating_sub(flat.len());
            let mut take = 0usize;
            for (idx, ch) in word.char_indices() {
                take = idx.saturating_add(ch.len_utf8());
                if take >= need {
                    break;
                }
            }
            if let Some(prefix) = word.get(..take) {
                flat.push_str(prefix);
            }
            truncated = true;
            break;
        }
        flat.push_str(word);
    }
    if flat.is_empty() {
        return String::new();
    }
    if !truncated && flat.len() <= MAX_LINE_BYTES {
        return flat;
    }
    let cut = next_cut_byte(&flat);
    let head = flat.get(..cut).unwrap_or(&flat).trim_end_matches(is_js_whitespace);
    let mut line = String::with_capacity(head.len().saturating_add(3));
    line.push_str(head);
    line.push('…');
    line
}

/// The summarizer's instructions (same text as the TypeScript brain).
pub const SUMMARY_INSTRUCTIONS: &str = "You compress an agent's memory. Merge the two entries into ONE line of at most 280 characters. Keep names, numbers, dates, paths, decisions, preferences, open tasks and outcomes; drop chatter. Write it as a dense note, no preamble.";

#[cfg(test)]
mod tests {
    use super::*;

    /// Exact reference implementation matching the original UTF-16 slice algorithm.
    fn reference_to_lines(text: &str) -> Vec<String> {
        let flat = text
            .split(is_js_whitespace)
            .filter(|word| !word.is_empty())
            .collect::<Vec<_>>()
            .join(" ");
        if flat.is_empty() {
            return Vec::new();
        }
        let utf8_len = |units: &[u16]| -> usize {
            char::decode_utf16(units.iter().copied()).map(|u| u.map_or(3, char::len_utf8)).sum()
        };
        let mut lines = Vec::new();
        let mut rest: Vec<u16> = flat.encode_utf16().collect();
        while utf8_len(&rest) > MAX_LINE_BYTES {
            let mut cut = rest.len().min(MAX_LINE_BYTES);
            while utf8_len(&rest[..cut]) > MAX_LINE_BYTES - 3 {
                cut -= 1;
            }
            if cut > 0 && (0xd800..=0xdbff).contains(&rest[cut - 1]) {
                cut -= 1;
            }
            let end = cut.min(rest.len().saturating_sub(1));
            if let Some(space) = (0..=end).rev().find(|&i| rest[i] == u16::from(b' '))
                && space * 2 > cut
            {
                cut = space;
            }
            let head = String::from_utf16_lossy(&rest[..cut]);
            lines.push(format!("{}…", head.trim_end_matches(is_js_whitespace)));
            let tail = String::from_utf16_lossy(&rest[cut..]);
            rest = tail.trim_start_matches(is_js_whitespace).encode_utf16().collect();
        }
        if !rest.is_empty() {
            lines.push(String::from_utf16_lossy(&rest));
        }
        lines
    }

    #[test]
    fn to_lines_and_clip_summary_match_utf16_reference_across_edge_cases() {
        let long_ascii = "word ".repeat(300);
        let no_spaces = "x".repeat(600);
        let space_at_exact_cut = format!("{} tail", "a".repeat(277));
        let space_before_half = format!("{} {}", "a".repeat(100), "b".repeat(250));
        let space_after_half = format!("{} {}", "a".repeat(150), "b".repeat(250));
        let emoji_boundary = format!("{} 🚀 {}", "🚀".repeat(68), "🚀".repeat(80));
        let cjk_mix = format!("日本語テスト {}", "漢字文字列 ".repeat(80));
        let js_ws = "\u{feff}hello\u{a0}\u{2028}world\u{3000}test";

        for case in [
            "",
            "   \t\n\u{feff}  ",
            "short line",
            &"a".repeat(280),
            &"a".repeat(281),
            &long_ascii,
            &no_spaces,
            &space_at_exact_cut,
            &space_before_half,
            &space_after_half,
            &emoji_boundary,
            &cjk_mix,
            js_ws,
        ] {
            let expected = reference_to_lines(case);
            let actual = to_lines(case);
            assert_eq!(actual, expected, "to_lines mismatch for len={}", case.len());
            assert_eq!(
                clip_summary(case),
                expected.into_iter().next().unwrap_or_default(),
                "clip_summary mismatch for len={}",
                case.len()
            );
        }
    }
}
