//! Zero-allocation primitives used by [`super::secret_scan`]: stack-backed bitsets for rule
//! prefiltering, compiled allowlist stopwords/regex sets, merged closed-interval queries,
//! reusable `CaptureLocations` iteration, and lookup tables for high-entropy / label-run scans.

use std::ops::Range;

use aho_corasick::{AhoCorasick, AhoCorasickBuilder, AhoCorasickKind};
use memchr::{memchr, memrchr};
use regex::bytes::{CaptureLocations, Regex, RegexBuilder, RegexSet, RegexSetBuilder};

/// Stack bitset word count (512 bits: covers all ~230 rules and ~260 patterns without allocating).
const BITSET_STACK_WORDS: usize = 8;

/// Small bitset that stays on the stack for <= 512 items and falls back to the heap if ever larger.
pub(super) enum BitSet {
    Stack { words: [u64; BITSET_STACK_WORDS], len: usize },
    Heap(Vec<u64>),
}

impl BitSet {
    pub(super) fn new(bits: usize) -> Self {
        let word_count = bits.div_ceil(64);
        if word_count <= BITSET_STACK_WORDS {
            Self::Stack { words: [0; BITSET_STACK_WORDS], len: word_count }
        } else {
            Self::Heap(vec![0; word_count])
        }
    }

    #[inline]
    #[allow(clippy::indexing_slicing, reason = "len is bounded by BITSET_STACK_WORDS")]
    fn words(&self) -> &[u64] {
        match self {
            Self::Stack { words, len } => &words[..*len],
            Self::Heap(words) => words,
        }
    }

    #[inline]
    #[allow(clippy::indexing_slicing, reason = "len is bounded by BITSET_STACK_WORDS")]
    fn words_mut(&mut self) -> &mut [u64] {
        match self {
            Self::Stack { words, len } => &mut words[..*len],
            Self::Heap(words) => words,
        }
    }

    /// Sets bit `idx`, returning `true` if it was previously unset.
    #[inline]
    pub(super) fn insert(&mut self, idx: usize) -> bool {
        let word = idx >> 6;
        let mask = 1u64 << (idx & 63);
        let Some(slot) = self.words_mut().get_mut(word) else { return false };
        let was_unset = (*slot & mask) == 0;
        *slot |= mask;
        was_unset
    }

    #[inline]
    pub(super) fn set_all(&mut self, bits: usize) {
        let words = self.words_mut();
        for w in words.iter_mut() {
            *w = u64::MAX;
        }
        let rem = bits & 63;
        if rem != 0
            && let Some(last) = words.last_mut()
        {
            *last = (1u64 << rem) - 1;
        }
    }

    pub(super) fn iter_ones(&self) -> impl Iterator<Item = usize> + '_ {
        self.words().iter().enumerate().flat_map(|(w_idx, &word)| {
            struct WordIter {
                base: usize,
                word: u64,
            }
            impl Iterator for WordIter {
                type Item = usize;
                #[inline]
                fn next(&mut self) -> Option<usize> {
                    if self.word == 0 {
                        return None;
                    }
                    let tz = self.word.trailing_zeros() as usize;
                    self.word &= self.word - 1;
                    Some(self.base + tz)
                }
            }
            WordIter { base: w_idx << 6, word }
        })
    }
}

/// Case-insensitive stopword matcher backed by an Aho-Corasick automaton (DFA for large sets such
/// as gitleaks' ~1,500 generic-api-key stopwords) with a literal-list fallback.
pub(super) enum Stopwords {
    Automaton(AhoCorasick),
    List(Vec<String>),
}

impl Stopwords {
    pub(super) fn of(raw: &[String]) -> Option<Self> {
        let words: Vec<String> =
            raw.iter().filter(|s| !s.is_empty()).map(|s| s.to_ascii_lowercase()).collect();
        if words.is_empty() {
            return None;
        }
        let mut builder = AhoCorasickBuilder::new();
        builder.ascii_case_insensitive(true);
        if words.len() >= 32 {
            builder.kind(Some(AhoCorasickKind::DFA));
        }
        match builder
            .build(&words)
            .or_else(|_| AhoCorasickBuilder::new().ascii_case_insensitive(true).build(&words))
        {
            Ok(ac) => Some(Self::Automaton(ac)),
            Err(_) => Some(Self::List(words)),
        }
    }

    #[inline]
    pub(super) fn matches(&self, secret: &[u8]) -> bool {
        match self {
            Self::Automaton(ac) => ac.is_match(secret),
            Self::List(words) => {
                let lower = secret.to_ascii_lowercase();
                words.iter().any(|w| lower.windows(w.len()).any(|win| win == w.as_bytes()))
            }
        }
    }
}

/// Compiles translated Go RE2 patterns into one `RegexSet`, silently dropping any invalid pattern.
pub(super) fn compile_set(patterns: &[String], translate: fn(&str) -> String) -> Option<RegexSet> {
    if patterns.is_empty() {
        return None;
    }
    let translated: Vec<String> = patterns.iter().map(|p| translate(p)).collect();
    if let Ok(set) = RegexSetBuilder::new(&translated).unicode(false).size_limit(1 << 24).build() {
        return Some(set);
    }
    let valid: Vec<&str> = translated
        .iter()
        .filter(|p| RegexBuilder::new(p).unicode(false).size_limit(1 << 24).build().is_ok())
        .map(String::as_str)
        .collect();
    if valid.is_empty() {
        return None;
    }
    RegexSetBuilder::new(&valid).unicode(false).size_limit(1 << 24).build().ok()
}

/// Lookup table for `LABEL_RUN` (`[A-Za-z0-9_+/=-]`).
#[allow(clippy::indexing_slicing, reason = "const loop b < 256 indexes [bool; 256]")]
pub(super) const LABEL_RUN_CHAR: [bool; 256] = {
    let mut t = [false; 256];
    let mut b = 0usize;
    while b < 256 {
        let ch = b as u8;
        t[b] = ch.is_ascii_alphanumeric() || matches!(ch, b'_' | b'+' | b'/' | b'=' | b'-');
        b += 1;
    }
    t
};

/// Lookup table for `LABEL_RUN` boundary check (`[A-Za-z0-9_/.:@+=-]`).
#[allow(clippy::indexing_slicing, reason = "const loop b < 256 indexes [bool; 256]")]
pub(super) const LABEL_EDGE_CHAR: [bool; 256] = {
    let mut t = [false; 256];
    let mut b = 0usize;
    while b < 256 {
        let ch = b as u8;
        t[b] = ch.is_ascii_alphanumeric()
            || matches!(ch, b'_' | b'/' | b'.' | b':' | b'@' | b'+' | b'=' | b'-');
        b += 1;
    }
    t
};

/// Byte class lookup table for `[A-Za-z0-9+_-]{32,}=*` (high-entropy fallback).
/// 0 = not in core class, 1 = upper, 2 = lower, 3 = digit, 4 = `+`/`_`/`-`.
#[allow(clippy::indexing_slicing, reason = "const loop b < 256 indexes [u8; 256]")]
pub(super) const ENTROPY_CLASS: [u8; 256] = {
    let mut t = [0u8; 256];
    let mut b = 0usize;
    while b < 256 {
        let ch = b as u8;
        t[b] = if ch.is_ascii_uppercase() {
            1
        } else if ch.is_ascii_lowercase() {
            2
        } else if ch.is_ascii_digit() {
            3
        } else if matches!(ch, b'+' | b'_' | b'-') {
            4
        } else {
            0
        };
        b += 1;
    }
    t
};

/// Merges closed intervals `[start, end]` into sorted disjoint closed intervals so
/// `point_in_merged(p)` matches `spans.iter().any(|s| s.start <= p && p <= s.end)` in O(log S).
#[allow(clippy::indexing_slicing, reason = "windows(2) always yields length-2 slices")]
pub(super) fn merge_closed_spans(mut spans: Vec<Range<usize>>) -> Vec<Range<usize>> {
    if spans.len() <= 1 {
        return spans;
    }
    let already_sorted = spans.windows(2).all(|w| w[0].start <= w[1].start);
    if !already_sorted {
        spans.sort_unstable_by_key(|s| (s.start, s.end));
    }
    let mut merged: Vec<Range<usize>> = Vec::with_capacity(spans.len());
    for span in spans {
        match merged.last_mut() {
            Some(last) if span.start <= last.end => {
                if span.end > last.end {
                    last.end = span.end;
                }
            }
            _ => merged.push(span),
        }
    }
    merged
}

#[inline]
#[allow(clippy::indexing_slicing, reason = "guarded by idx > 0 where idx <= merged.len()")]
pub(super) fn point_in_merged(merged: &[Range<usize>], point: usize) -> bool {
    let idx = merged.partition_point(|s| s.start <= point);
    idx > 0 && point <= merged[idx - 1].end
}

#[inline]
#[allow(clippy::indexing_slicing, reason = "guarded by idx > 0 where idx <= data.len()")]
pub(super) fn inside_data(data: &[Range<usize>], r: &Range<usize>) -> bool {
    if data.is_empty() {
        return false;
    }
    let idx = data.partition_point(|d| d.start <= r.start);
    idx > 0 && r.end <= data[idx - 1].end
}

/// Calls `on_match(group1_start, group1_end)` for every match of `re` in `slice`, reusing the
/// caller's `CaptureLocations` buffer (zero per-match and zero per-window heap allocations).
#[inline]
pub(super) fn for_each_cap1(
    re: &Regex,
    locs: &mut CaptureLocations,
    slice: &[u8],
    base: usize,
    mut on_match: impl FnMut(usize, usize),
) {
    let mut pos = 0usize;
    while pos <= slice.len() {
        let Some(whole) = re.captures_read_at(locs, slice, pos) else { break };
        if let Some((s, e)) = locs.get(1) {
            on_match(base + s, base + e);
        }
        pos = if whole.end() > pos { whole.end() } else { pos + 1 };
    }
}

/// Case-insensitive ASCII substring check without allocating.
#[inline]
pub(super) fn contains_ascii_ci(haystack: &[u8], needle_lower: &[u8]) -> bool {
    if needle_lower.is_empty() {
        return true;
    }
    haystack.windows(needle_lower.len()).any(|w| w.eq_ignore_ascii_case(needle_lower))
}

/// Merged line windows around every match of `ac`. Each triggered line is expanded by 1 byte on
/// each side (to keep adjacent `\n` boundaries intact for `(?:^|[^\w-])` and `(?:[^\w-]|$)`),
/// and overlapping/touching windows are merged so consecutive triggered lines stay in one slice.
#[allow(clippy::indexing_slicing, reason = "pos/abs_start/abs_end are bounded by bytes.len()")]
pub(super) fn line_windows(ac: &AhoCorasick, bytes: &[u8]) -> Vec<Range<usize>> {
    let mut windows: Vec<Range<usize>> = Vec::new();
    let mut pos = 0usize;
    while pos < bytes.len() {
        let Some(m) = ac.find(&bytes[pos..]) else { break };
        let abs_start = pos + m.start();
        let abs_end = pos + m.end();
        let line_start = memrchr(b'\n', &bytes[..abs_start]).map_or(0, |i| i + 1);
        let line_end = memchr(b'\n', &bytes[abs_end..]).map_or(bytes.len(), |i| abs_end + i);
        let w_start = line_start.saturating_sub(1);
        let w_end = (line_end + 1).min(bytes.len());
        match windows.last_mut() {
            Some(last) if w_start <= last.end => {
                if w_end > last.end {
                    last.end = w_end;
                }
            }
            _ => windows.push(w_start..w_end),
        }
        pos = line_end.saturating_add(1);
    }
    windows
}

/// Stride-32 scan for `[A-Za-z0-9+_-]{32,}=*` runs that hold at least one uppercase letter, one
/// lowercase letter, and three digits, invoking `on_candidate` for each qualifying byte range.
#[allow(
    clippy::indexing_slicing,
    reason = "pos + 31 < len and start/end/full_end are bounded by len; ENTROPY_CLASS has 256 entries"
)]
pub(super) fn scan_entropy_candidates(bytes: &[u8], mut on_candidate: impl FnMut(Range<usize>)) {
    let len = bytes.len();
    let mut pos = 0usize;
    while pos + 32 <= len {
        if ENTROPY_CLASS[bytes[pos + 31] as usize] == 0 {
            pos += 32;
            continue;
        }
        let mut start = pos + 31;
        while start > pos && ENTROPY_CLASS[bytes[start - 1] as usize] != 0 {
            start -= 1;
        }
        let mut end = pos + 32;
        while end < len && ENTROPY_CLASS[bytes[end] as usize] != 0 {
            end += 1;
        }
        if end - start >= 32 {
            let mut full_end = end;
            while full_end < len && bytes[full_end] == b'=' {
                full_end += 1;
            }
            let mut has_upper = false;
            let mut has_lower = false;
            let mut digits = 0u32;
            for &b in &bytes[start..end] {
                match ENTROPY_CLASS[b as usize] {
                    1 => has_upper = true,
                    2 => has_lower = true,
                    3 => digits += 1,
                    _ => {}
                }
            }
            if has_upper && has_lower && digits >= 3 {
                on_candidate(start..full_end);
            }
            pos = full_end;
        } else {
            pos = end + 1;
        }
    }
}
