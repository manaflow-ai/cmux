//! Zero-allocation primitives used by [`super::secret_scan`]: SWAR ASCII lowercasing,
//! split-Teddy L1-chunked keyword prefiltering, stack-backed bitsets, compiled allowlist
//! stopwords/regex sets, fast LUT Shannon entropy, merged closed-interval queries,
//! windowed `generic-api-key` scanning, and lookup tables for high-entropy / label-run scans.

use std::ops::Range;
use std::sync::LazyLock;

use aho_corasick::{AhoCorasick, AhoCorasickBuilder, AhoCorasickKind};
use memchr::memchr;
use regex::bytes::{RegexBuilder, RegexSet, RegexSetBuilder};

use super::matchers::is_ascii_word;

/// Stack bitset word count (512 bits: covers all ~230 rules and ~260 patterns without allocating).
const BITSET_STACK_WORDS: usize = 8;

/// Chunk size for SWAR lowercasing into L1D-resident stack scratch.
pub(super) const LOWER_CHUNK_LEN: usize = 4096;
/// Maximum keyword overlap between consecutive lowercased chunks (longest gitleaks keyword is 34B).
pub(super) const LOWER_CHUNK_OVERLAP: usize = 48;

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

/// Safe-Rust 8-byte SWAR ASCII lowercasing (`'A'..='Z'` -> `'a'..='z'`, all other bytes exact).
/// Runs 8 bytes per loop iteration under `opt-level = "z"` without heap allocation or `unsafe`.
#[inline]
pub(super) fn ascii_to_lower_into(src: &[u8], dst: &mut [u8]) {
    let n = src.len().min(dst.len());
    let Some(src) = src.get(..n) else { return };
    let Some(dst) = dst.get_mut(..n) else { return };
    let (src_chunks, src_rem) = src.as_chunks::<8>();
    let (dst_chunks, dst_rem) = dst.as_chunks_mut::<8>();
    for (s, d) in src_chunks.iter().zip(dst_chunks.iter_mut()) {
        let v = u64::from_ne_bytes(*s);
        let hi = v | 0x8080_8080_8080_8080;
        let ge_a = hi - 0x4141_4141_4141_4141;
        let gt_z = hi - 0x5B5B_5B5B_5B5B_5B5B;
        let is_upper = (ge_a & !gt_z & !v) & 0x8080_8080_8080_8080;
        *d = (v | (is_upper >> 2)).to_ne_bytes();
    }
    for (&b, d) in src_rem.iter().zip(dst_rem.iter_mut()) {
        *d = b.to_ascii_lowercase();
    }
}

/// Calls `f(chunk_start, lower_slice)` for each overlapping L1-sized SWAR-lowercased chunk of `bytes`.
#[inline]
pub(super) fn for_each_lower_chunk(bytes: &[u8], mut f: impl FnMut(usize, &[u8])) {
    let len = bytes.len();
    if len == 0 {
        return;
    }
    let mut buf = [0u8; LOWER_CHUNK_LEN];
    if len <= LOWER_CHUNK_LEN {
        ascii_to_lower_into(bytes, &mut buf);
        if let Some(slice) = buf.get(..len) {
            f(0, slice);
        }
        return;
    }
    let step = LOWER_CHUNK_LEN - LOWER_CHUNK_OVERLAP;
    let mut start = 0usize;
    while start < len {
        let end = (start + LOWER_CHUNK_LEN).min(len);
        let chunk_len = end - start;
        if let Some(src) = bytes.get(start..end) {
            ascii_to_lower_into(src, &mut buf);
            if let Some(slice) = buf.get(..chunk_len) {
                f(start, slice);
            }
        }
        if end == len {
            break;
        }
        start += step;
    }
}

/// One exact-case short trigger separated out of the case-insensitive keyword set so English
/// prose (`"they"`, `"task"`, `"tests."`) never false-triggers `jwt`, `twilio-api-key`,
/// `azure-ad-client-secret`, or `vault-service-token`.
pub(super) struct ExactTrigger {
    pub(super) literal: &'static [u8],
    pub(super) rule_idx: usize,
    /// When `true`, the byte before the match must be start-of-input or non-word (`\b`).
    pub(super) word_boundary_before: bool,
}

/// Split-Teddy L1-chunked multi-pattern prefilter:
/// - Partitions lowercased keywords into `<= 64`-pattern case-sensitive `AhoCorasick` buckets
///   so every bucket qualifies for `aho-corasick`'s AVX2/NEON Teddy SIMD prefilter.
/// - Runs `is_match` on SWAR-lowercased 4 KiB L1-resident stack chunks (skipping
///   `find_overlapping_iter` entirely on clean text).
/// - Runs one tiny case-sensitive Teddy automaton on raw `bytes` for tightened short triggers.
pub(super) struct KeywordPrefilter {
    buckets: Vec<KeywordBucket>,
    exact_ac: Option<AhoCorasick>,
    exact_triggers: Vec<ExactTrigger>,
    total_patterns: usize,
}

struct KeywordBucket {
    ac: AhoCorasick,
    /// Maps bucket-local pattern index -> global keyword pattern index.
    global_ids: Vec<usize>,
}

/// Maximum patterns per Teddy bucket so `aho-corasick` always selects SIMD Teddy.
const TEDDY_BUCKET_MAX: usize = 64;

/// Hit reported by [`KeywordPrefilter::scan`].
pub(super) enum PrefilterHit {
    Keyword(usize),
    ExactRule(usize),
}

impl KeywordPrefilter {
    pub(super) fn build(keywords: &[String], exact_triggers: Vec<ExactTrigger>) -> Option<Self> {
        let mut order: Vec<usize> = (0..keywords.len()).collect();
        order.sort_by_key(|&idx| (keywords.get(idx).map_or(0, String::len), idx));

        let mut buckets = Vec::with_capacity(order.len().div_ceil(TEDDY_BUCKET_MAX));
        for chunk in order.chunks(TEDDY_BUCKET_MAX) {
            let pats: Vec<&str> =
                chunk.iter().filter_map(|&idx| keywords.get(idx).map(String::as_str)).collect();
            let ac = AhoCorasickBuilder::new().prefilter(true).build(&pats).ok()?;
            buckets.push(KeywordBucket { ac, global_ids: chunk.to_vec() });
        }

        let exact_ac = if exact_triggers.is_empty() {
            None
        } else {
            let pats: Vec<&[u8]> = exact_triggers.iter().map(|t| t.literal).collect();
            Some(AhoCorasickBuilder::new().prefilter(true).build(&pats).ok()?)
        };

        Some(Self { buckets, exact_ac, exact_triggers, total_patterns: keywords.len() })
    }

    /// Scans `bytes`, invoking `on_hit` once per matched lowercase keyword and for each matched
    /// tightened exact-case rule.
    pub(super) fn scan(&self, bytes: &[u8], mut on_hit: impl FnMut(PrefilterHit)) {
        if bytes.is_empty() {
            return;
        }
        let mut seen_pat = BitSet::new(self.total_patterns);
        for_each_lower_chunk(bytes, |_chunk_start, lower| {
            for bucket in &self.buckets {
                if !bucket.ac.is_match(lower) {
                    continue;
                }
                for m in bucket.ac.find_overlapping_iter(lower) {
                    if let Some(&global_id) = bucket.global_ids.get(m.pattern().as_usize())
                        && seen_pat.insert(global_id)
                    {
                        on_hit(PrefilterHit::Keyword(global_id));
                    }
                }
            }
        });
        if let Some(exact_ac) = &self.exact_ac
            && exact_ac.is_match(bytes)
        {
            let mut seen_exact = 0u64;
            for m in exact_ac.find_overlapping_iter(bytes) {
                let pat = m.pattern().as_usize();
                let bit = 1u64.checked_shl(pat as u32).unwrap_or(0);
                if bit != 0 && (seen_exact & bit) != 0 {
                    continue;
                }
                let Some(trigger) = self.exact_triggers.get(pat) else { continue };
                if trigger.word_boundary_before
                    && m.start() > 0
                    && bytes.get(m.start() - 1).is_some_and(|&b| is_ascii_word(b))
                {
                    continue;
                }
                seen_exact |= bit;
                on_hit(PrefilterHit::ExactRule(trigger.rule_idx));
            }
        }
    }
}

/// Precomputed `c * log2(c)` for `c in 0..128` (`0.0` for `0` and `1`), avoiding `libm::log2`
/// calls in [`entropy_fast`].
static C_LOG2_C: LazyLock<[f64; 128]> = LazyLock::new(|| {
    let mut table = [0.0f64; 128];
    for (c, slot) in table.iter_mut().enumerate().skip(2) {
        let f = c as f64;
        *slot = f * f.log2();
    }
    table
});

/// Minimum byte length required to strictly exceed `threshold` Shannon entropy bits/byte:
/// a slice of length `n` has entropy at most `log2(n)`, so `n <= floor(2^threshold - eps)`
/// can never satisfy `entropy(s) > threshold`.
pub(super) fn max_impossible_len_for_gt(threshold: f64) -> usize {
    if threshold <= 0.0 {
        return 0;
    }
    let bound = (2.0_f64.powf(threshold) - 1e-9).floor();
    if bound <= 0.0 { 0 } else { bound as usize }
}

/// Fast Shannon entropy in bits per byte: tracks only distinct bytes seen (skipping empty
/// buckets out of 256) and uses `H = log2(n) - (1/n) * sum_{c >= 2} c * log2(c)` with a LUT.
#[allow(
    clippy::indexing_slicing,
    reason = "counts has 256 slots indexed by u8; seen has 256 slots and unique <= 256"
)]
pub(super) fn entropy_fast(s: &[u8]) -> f64 {
    let len = s.len();
    if len <= 1 {
        return 0.0;
    }
    let mut counts = [0u32; 256];
    let mut seen = [0u8; 256];
    let mut unique = 0usize;
    for &b in s {
        let slot = &mut counts[b as usize];
        if *slot == 0 {
            seen[unique] = b;
            unique += 1;
        }
        *slot += 1;
    }
    let lut = &*C_LOG2_C;
    let n = len as f64;
    let mut sum_c_log2_c = 0.0f64;
    for &b in &seen[..unique] {
        let c = counts[b as usize] as usize;
        if c >= 2 {
            sum_c_log2_c += match lut.get(c) {
                Some(&v) => v,
                None => {
                    let f = c as f64;
                    f * f.log2()
                }
            };
        }
    }
    (n.log2() - sum_c_log2_c / n).max(0.0)
}

/// Keywords for gitleaks' `generic-api-key` rule (lowercased for Teddy SIMD search).
const GENERIC_API_KEY_KWS: &[&str] = &[
    "access",
    "api",
    "auth",
    "key",
    "credential",
    "creds",
    "passwd",
    "password",
    "secret",
    "token",
];

static GENERIC_KW_AC: LazyLock<Option<AhoCorasick>> =
    LazyLock::new(|| AhoCorasickBuilder::new().prefilter(true).build(GENERIC_API_KEY_KWS).ok());

/// Merged windows `(start, end)` in `bytes` where `generic-api-key` can possibly match.
/// Each keyword occurrence must be followed within 26 bytes by a separator byte (`= > : | ,`)
/// with at least 10 bytes remaining; window ends extend to the next `\n` (or EOF) so `$` never
/// spuriously matches early. Returns `None` if the keyword automaton failed to build.
pub(super) fn generic_api_key_windows(bytes: &[u8]) -> Option<Vec<Range<usize>>> {
    let ac = GENERIC_KW_AC.as_ref()?;
    let len = bytes.len();
    let mut windows: Vec<Range<usize>> = Vec::new();
    for_each_lower_chunk(bytes, |chunk_start, lower| {
        if !ac.is_match(lower) {
            return;
        }
        for m in ac.find_overlapping_iter(lower) {
            if chunk_start > 0 && m.end() <= LOWER_CHUNK_OVERLAP {
                continue;
            }
            let kw_start = chunk_start + m.start();
            let kw_end = chunk_start + m.end();
            let sep_limit = (kw_end + 26).min(len);
            let Some(sep_slice) = bytes.get(kw_end..sep_limit) else { continue };
            let Some(sep_rel) =
                sep_slice.iter().position(|&b| matches!(b, b'=' | b'>' | b':' | b'|' | b','))
            else {
                continue;
            };
            let sep_abs = kw_end + sep_rel;
            if sep_abs + 10 >= len {
                continue;
            }
            let w_start = kw_start.saturating_sub(50);
            let min_end = (sep_abs + 160).min(len);
            let w_end = bytes
                .get(min_end..)
                .and_then(|tail| memchr(b'\n', tail))
                .map_or(len, |off| min_end + off + 1);
            match windows.last_mut() {
                Some(last) if w_start <= last.end => {
                    if w_end > last.end {
                        last.end = w_end;
                    }
                }
                _ => windows.push(w_start..w_end),
            }
        }
    });
    Some(windows)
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

/// Case-insensitive ASCII substring check without allocating.
#[inline]
pub(super) fn contains_ascii_ci(haystack: &[u8], needle_lower: &[u8]) -> bool {
    if needle_lower.is_empty() {
        return true;
    }
    haystack.windows(needle_lower.len()).any(|w| w.eq_ignore_ascii_case(needle_lower))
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
