//! Zero-allocation primitives used by [`super::secret_scan`]: 4-way ILP `u16` pre-shifted
//! Aho-Corasick DFA for single-pass keyword prefiltering, stack-backed bitsets, compiled
//! allowlist stopwords/regex sets, fast LUT Shannon entropy, separator-anchored `generic-api-key`
//! windowing, merged closed-interval queries, and lookup tables.

use std::ops::Range;
use std::sync::LazyLock;

use aho_corasick::{AhoCorasick, AhoCorasickBuilder, AhoCorasickKind};
use memchr::{memchr, memrchr};
use regex::bytes::{RegexBuilder, RegexSet, RegexSetBuilder};

use super::allow::is_hex_or_uuid;
use super::dfa::CompactDfa;
use super::matchers::is_regex_space;
use super::names_an_id;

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
            *last = (1u64 << rem).wrapping_sub(1);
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
                    self.word &= self.word.wrapping_sub(1);
                    Some(self.base.wrapping_add(tz))
                }
            }
            WordIter { base: w_idx << 6, word }
        })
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

/// Minimum byte length required to strictly exceed `threshold` Shannon entropy bits/byte.
pub(super) fn max_impossible_len_for_gt(threshold: f64) -> usize {
    if threshold <= 0.0 {
        return 0;
    }
    let bound = (2.0_f64.powf(threshold) - 1e-9).floor();
    if !bound.is_finite() || bound <= 0.0 {
        return 0;
    }
    // Shannon entropy of bytes is bounded by 8.0 bits/byte (2^8 = 256).
    let mut k = 0usize;
    while k < 256 && ((k.wrapping_add(1)) as f64) <= bound {
        k = k.wrapping_add(1);
    }
    k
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
            unique = unique.wrapping_add(1);
        }
        *slot = (*slot).wrapping_add(1);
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

/// Keywords for gitleaks' `generic-api-key` rule.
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

static GENERIC_KW_DFA: LazyLock<Option<CompactDfa>> =
    LazyLock::new(|| CompactDfa::build(GENERIC_API_KEY_KWS));

#[inline]
const fn is_generic_alt1_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'=' | b'-')
}

#[inline]
const fn is_generic_b64_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'+' | b'/')
}

#[inline]
const fn is_generic_allow0_byte(b: u8) -> bool {
    b.is_ascii_alphabetic() || matches!(b, b'_' | b'.' | b'-')
}

#[inline]
fn is_generic_end_delim(bytes: &[u8], pos: usize) -> bool {
    match bytes.get(pos).copied() {
        None => true,
        Some(b) if is_regex_space(b) || matches!(b, b'`' | b'\'' | b'"' | b';') => true,
        Some(b'\\') => bytes.get(pos.wrapping_add(1)).is_some_and(|&n| matches!(n, b'n' | b'r')),
        Some(_) => false,
    }
}

/// Checks whether a viable `generic-api-key` value (`[\w.=-]{10,150}` or
/// `[A-Za-z0-9][A-Za-z0-9+/]{11,}={0,3}`, non-Allowlist-0, ending at a valid delimiter) starts
/// right after separator `sep_abs`, returning `Some(vstart..vend)`.
#[inline]
fn viable_generic_value_after_sep(bytes: &[u8], sep_abs: usize) -> Option<Range<usize>> {
    let len = bytes.len();
    let mut p = sep_abs.wrapping_add(1);
    // Skip multi-byte separator continuation (`:::=`, `:=`, `||`, `=>`) + up to 5 bytes of ``[`'"\s=]``.
    while p < len
        && p <= sep_abs.wrapping_add(8)
        && bytes.get(p).is_some_and(|&b| {
            is_regex_space(b) || matches!(b, b'`' | b'\'' | b'"' | b'=' | b':' | b'|' | b'>')
        })
    {
        p = p.wrapping_add(1);
    }
    let mut vstart = p;
    while vstart > sep_abs.wrapping_add(1) && bytes.get(vstart.wrapping_sub(1)) == Some(&b'=') {
        vstart = vstart.wrapping_sub(1);
    }
    let first = *bytes.get(vstart)?;

    // Check Alt 1: `[\w.=-]{10,150}` followed by end delimiter.
    if is_generic_alt1_byte(first) {
        let mut vend = vstart;
        let mut has_non_allow0 = false;
        while let Some(&b) = bytes.get(vend) {
            if !is_generic_alt1_byte(b) {
                break;
            }
            if !is_generic_allow0_byte(b) {
                has_non_allow0 = true;
            }
            vend = vend.wrapping_add(1);
        }
        let vlen = vend.wrapping_sub(vstart);
        if (10..=150).contains(&vlen) && has_non_allow0 && is_generic_end_delim(bytes, vend) {
            return Some(vstart..vend);
        }
    }

    // Check Alt 2: `[A-Za-z0-9][A-Za-z0-9+/]{11,}={0,3}` followed by end delimiter.
    // (Skip leading `=` back-up since Alt 2 must begin with `[A-Za-z0-9]`.)
    let bstart = p;
    if bytes.get(bstart).is_some_and(u8::is_ascii_alphanumeric) {
        let mut bend = bstart.wrapping_add(1);
        let mut has_non_allow0 = bytes.get(bstart).is_some_and(u8::is_ascii_digit);
        while let Some(&b) = bytes.get(bend) {
            if !is_generic_b64_byte(b) {
                break;
            }
            if !b.is_ascii_alphabetic() {
                has_non_allow0 = true;
            }
            bend = bend.wrapping_add(1);
        }
        if bend.wrapping_sub(bstart) >= 12 {
            let mut eqs = 0usize;
            while eqs < 3 && bytes.get(bend) == Some(&b'=') {
                has_non_allow0 = true;
                bend = bend.wrapping_add(1);
                eqs = eqs.wrapping_add(1);
            }
            if has_non_allow0 && is_generic_end_delim(bytes, bend) {
                return Some(bstart..bend);
            }
        }
    }
    None
}

#[inline]
fn swar_eq_byte(word: u64, byte: u8) -> u64 {
    let x = word ^ u64::from_ne_bytes([byte; 8]);
    x.wrapping_sub(0x0101_0101_0101_0101) & !x & 0x8080_8080_8080_8080
}

#[inline]
fn is_generic_sep_byte(b: u8) -> bool {
    matches!(b, b'=' | b':' | b',' | b'>' | b'|')
}

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2")]
unsafe fn next_generic_sep_avx2(bytes: &[u8], start: usize) -> Option<usize> {
    use std::arch::x86_64::{
        _mm256_cmpeq_epi8, _mm256_loadu_si256, _mm256_movemask_epi8, _mm256_or_si256,
        _mm256_set1_epi8,
    };
    let v_eq = _mm256_set1_epi8(b'='.cast_signed());
    let v_col = _mm256_set1_epi8(b':'.cast_signed());
    let v_com = _mm256_set1_epi8(b','.cast_signed());
    let v_gt = _mm256_set1_epi8(b'>'.cast_signed());
    let v_bar = _mm256_set1_epi8(b'|'.cast_signed());
    let mut i = start;
    let len = bytes.len();
    while i.saturating_add(32) <= len {
        // SAFETY: `i + 32 <= bytes.len()`.
        let chunk = unsafe { _mm256_loadu_si256(bytes.as_ptr().add(i).cast()) };
        let m0 = _mm256_or_si256(_mm256_cmpeq_epi8(chunk, v_eq), _mm256_cmpeq_epi8(chunk, v_col));
        let m1 = _mm256_or_si256(_mm256_cmpeq_epi8(chunk, v_com), _mm256_cmpeq_epi8(chunk, v_gt));
        let m = _mm256_or_si256(_mm256_or_si256(m0, m1), _mm256_cmpeq_epi8(chunk, v_bar));
        let mask = _mm256_movemask_epi8(m).cast_unsigned();
        if mask != 0 {
            return Some(i.wrapping_add(mask.trailing_zeros() as usize));
        }
        i = i.wrapping_add(32);
    }
    next_generic_sep_swar(bytes, i)
}

fn next_generic_sep_swar(bytes: &[u8], start: usize) -> Option<usize> {
    let mut i = start;
    while let Some(chunk) = bytes.get(i..i.saturating_add(8)) {
        if let Ok(arr) = <[u8; 8]>::try_from(chunk) {
            let w = u64::from_ne_bytes(arr);
            let m = swar_eq_byte(w, b'=')
                | swar_eq_byte(w, b':')
                | swar_eq_byte(w, b',')
                | swar_eq_byte(w, b'>')
                | swar_eq_byte(w, b'|');
            if m != 0 {
                for (off, &b) in arr.iter().enumerate() {
                    if is_generic_sep_byte(b) {
                        return Some(i.wrapping_add(off));
                    }
                }
            }
            i = i.wrapping_add(8);
        } else {
            break;
        }
    }
    bytes.get(i..)?.iter().position(|&b| is_generic_sep_byte(b)).map(|off| i.wrapping_add(off))
}

#[inline]
fn next_generic_sep(bytes: &[u8], start: usize) -> Option<usize> {
    #[cfg(target_arch = "x86_64")]
    {
        if bytes.len().saturating_sub(start) >= 32 && std::arch::is_x86_feature_detected!("avx2") {
            // SAFETY: AVX2 support verified at runtime above.
            return unsafe { next_generic_sep_avx2(bytes, start) };
        }
    }
    next_generic_sep_swar(bytes, start)
}

/// Separator-anchored window finder for `generic-api-key`:
/// Uses SIMD `memchr3`/`memchr2` to visit only `{=, :, ,, >, |}` bytes, checks in ~5 ns if a
/// viable `>= 10`-byte non-Allowlist-0 value follows (not inside a `data:` URI and not an ID
/// hex/UUID), and ONLY THEN checks the tiny 36-byte prefix before the separator with the 1.5 KiB
/// `GENERIC_KW_DFA`. Eliminates both full-buffer scanning and ~95% of regex calls.
pub(super) fn generic_api_key_windows(
    bytes: &[u8],
    data: &[Range<usize>],
) -> Option<Vec<Range<usize>>> {
    let dfa = GENERIC_KW_DFA.as_ref()?;
    let len = bytes.len();
    let mut windows: Vec<Range<usize>> = Vec::new();
    let mut check_sep = |sep_abs: usize| {
        let Some(vrange) = viable_generic_value_after_sep(bytes, sep_abs) else { return };
        if inside_data(data, &vrange) {
            return;
        }
        let val = bytes.get(vrange.clone()).unwrap_or_default();
        if is_hex_or_uuid(val) {
            let line_start = bytes
                .get(..vrange.start)
                .and_then(|p| memrchr(b'\n', p))
                .map_or(0, |i| i.wrapping_add(1));
            if let Some(before) = bytes.get(line_start..vrange.start)
                && names_an_id(before)
            {
                return;
            }
        }
        // Check if one of the 10 generic-api-key keywords ends within 26 bytes before `sep_abs`.
        let look_start = sep_abs.saturating_sub(36);
        let Some(prefix) = bytes.get(look_start..sep_abs) else { return };
        let mut earliest_kw: Option<usize> = None;
        dfa.scan_with_positions(prefix, |pid, s, e| {
            let kw_abs_end = look_start.wrapping_add(e);
            if sep_abs.saturating_sub(kw_abs_end) > 25 {
                return;
            }
            let kw_abs_start = look_start.wrapping_add(s);
            // Pattern 1 is `"api"`: `generic-api-key` requires `(?-i:[Aa]pi|API)`.
            if pid == 1
                && !matches!(bytes.get(kw_abs_start..kw_abs_end), Some(b"api" | b"Api" | b"API"))
            {
                return;
            }
            earliest_kw = Some(earliest_kw.map_or(kw_abs_start, |cur| cur.min(kw_abs_start)));
        });
        let Some(kw_start) = earliest_kw else { return };
        let w_start = kw_start.saturating_sub(50);
        let min_end = vrange.end.max((sep_abs.wrapping_add(160)).min(len));
        let w_end = bytes
            .get(min_end..)
            .and_then(|t| memchr(b'\n', t))
            .map_or(len, |off| min_end.wrapping_add(off).wrapping_add(1));
        windows.push(w_start..w_end);
    };

    let mut pos = 0usize;
    while let Some(sep) = next_generic_sep(bytes, pos) {
        check_sep(sep);
        pos = sep.wrapping_add(1);
    }

    if windows.len() <= 1 {
        return Some(windows);
    }
    Some(merge_closed_spans(windows))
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
    let mut ch = 0u8;
    loop {
        t[ch as usize] =
            ch.is_ascii_alphanumeric() || matches!(ch, b'_' | b'+' | b'/' | b'=' | b'-');
        if ch == u8::MAX {
            break;
        }
        ch = ch.wrapping_add(1);
    }
    t
};

/// Lookup table for `LABEL_RUN` boundary check (`[A-Za-z0-9_/.:@+=-]`).
#[allow(clippy::indexing_slicing, reason = "const loop b < 256 indexes [bool; 256]")]
pub(super) const LABEL_EDGE_CHAR: [bool; 256] = {
    let mut t = [false; 256];
    let mut ch = 0u8;
    loop {
        t[ch as usize] = ch.is_ascii_alphanumeric()
            || matches!(ch, b'_' | b'/' | b'.' | b':' | b'@' | b'+' | b'=' | b'-');
        if ch == u8::MAX {
            break;
        }
        ch = ch.wrapping_add(1);
    }
    t
};

/// Byte class lookup table for `[A-Za-z0-9+_-]{32,}=*` (high-entropy fallback).
/// 0 = not in core class, 1 = upper, 2 = lower, 3 = digit, 4 = `+`/`_`/`-`.
#[allow(clippy::indexing_slicing, reason = "const loop b < 256 indexes [u8; 256]")]
pub(super) const ENTROPY_CLASS: [u8; 256] = {
    let mut t = [0u8; 256];
    let mut ch = 0u8;
    loop {
        t[ch as usize] = if ch.is_ascii_uppercase() {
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
        if ch == u8::MAX {
            break;
        }
        ch = ch.wrapping_add(1);
    }
    t
};

/// Merges closed intervals `[start, end]` in-place into sorted disjoint closed intervals (zero
/// allocation), so `point_in_merged(p)` matches `spans.iter().any(|s| s.start <= p && p <= s.end)`.
#[allow(clippy::indexing_slicing, reason = "write <= read < spans.len() in in-place compaction")]
pub(super) fn merge_closed_spans_in_place(spans: &mut Vec<Range<usize>>) {
    if spans.len() <= 1 {
        return;
    }
    let already_sorted = spans.windows(2).all(|w| w[0].start <= w[1].start);
    if !already_sorted {
        spans.sort_unstable_by_key(|s| (s.start, s.end));
    }
    let mut write = 0usize;
    for read in 1..spans.len() {
        let span = spans[read].clone();
        if span.start <= spans[write].end {
            if span.end > spans[write].end {
                spans[write].end = span.end;
            }
        } else {
            write = write.wrapping_add(1);
            spans[write] = span;
        }
    }
    spans.truncate(write.wrapping_add(1));
}

/// Merges closed intervals `[start, end]` into sorted disjoint closed intervals.
pub(super) fn merge_closed_spans(mut spans: Vec<Range<usize>>) -> Vec<Range<usize>> {
    merge_closed_spans_in_place(&mut spans);
    spans
}

#[inline]
#[allow(clippy::indexing_slicing, reason = "guarded by idx > 0 where idx <= merged.len()")]
pub(super) fn point_in_merged(merged: &[Range<usize>], point: usize) -> bool {
    let idx = merged.partition_point(|s| s.start <= point);
    idx > 0 && point <= merged[idx.wrapping_sub(1)].end
}

#[inline]
#[allow(clippy::indexing_slicing, reason = "guarded by idx > 0 where idx <= data.len()")]
pub(super) fn inside_data(data: &[Range<usize>], r: &Range<usize>) -> bool {
    if data.is_empty() {
        return false;
    }
    let idx = data.partition_point(|d| d.start <= r.start);
    idx > 0 && r.end <= data[idx.wrapping_sub(1)].end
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
    while pos.wrapping_add(32) <= len {
        if ENTROPY_CLASS[bytes[pos.wrapping_add(31)] as usize] == 0 {
            pos = pos.wrapping_add(32);
            continue;
        }
        let mut start = pos.wrapping_add(31);
        while start > pos && ENTROPY_CLASS[bytes[start.wrapping_sub(1)] as usize] != 0 {
            start = start.wrapping_sub(1);
        }
        let mut end = pos.wrapping_add(32);
        while end < len && ENTROPY_CLASS[bytes[end] as usize] != 0 {
            end = end.wrapping_add(1);
        }
        if end.wrapping_sub(start) >= 32 {
            let mut full_end = end;
            while full_end < len && bytes[full_end] == b'=' {
                full_end = full_end.wrapping_add(1);
            }
            let mut has_upper = false;
            let mut has_lower = false;
            let mut digits = 0u32;
            for &b in &bytes[start..end] {
                match ENTROPY_CLASS[b as usize] {
                    1 => has_upper = true,
                    2 => has_lower = true,
                    3 => digits = digits.wrapping_add(1),
                    _ => {}
                }
            }
            if has_upper && has_lower && digits >= 3 {
                on_candidate(start..full_end);
            }
            pos = full_end;
        } else {
            pos = end.wrapping_add(1);
        }
    }
}
