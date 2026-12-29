//! `conversation-search` (the local owner) and `home.search` (the cloud
//! read): one read model, shared with the cloud reducer through the corpus
//! `backend/packages/home-core/conformance/conversation-search-cases.json`.
//!
//! Home messages only, in conversations where the actor is a participant. The
//! match is a case-insensitive substring of the text parts: both sides are
//! lower-cased per code point (`char::to_lowercase`), so every script works
//! without a tokenizer. Order: newest `created_at` first, then conversation id
//! ascending, then seq descending. A retracted message never matches.

use std::borrow::Cow;
use std::cmp::Ordering;
use std::collections::BinaryHeap;

use serde::{Deserialize, Serialize};

use crate::types::{ConversationHead, Message, Part};

pub const MAX_QUERY_CHARS: usize = 200;
pub const SNIPPET_CHARS: usize = 120;
pub const MIN_SEARCH_LIMIT: u32 = 1;
pub const MAX_SEARCH_LIMIT: u32 = 100;

const SWAR_LO: u64 = 0x0101_0101_0101_0101;
const SWAR_HI: u64 = 0x8080_8080_8080_8080;
const SWAR_CASE: u64 = 0x2020_2020_2020_2020;

/// Approximate English/code byte frequency ranks (lower = rarer, better SWAR anchor).
#[inline]
const fn byte_freq_rank(b: u8) -> u8 {
    match b {
        b' ' => 255,
        b'e' => 250,
        b't' => 245,
        b'a' => 240,
        b'o' => 235,
        b'i' => 230,
        b'n' => 225,
        b's' => 220,
        b'r' => 215,
        b'h' => 210,
        b'l' => 205,
        b'd' => 200,
        b'c' => 195,
        b'u' => 190,
        b'm' => 185,
        b'f' | b'p' => 175,
        b'g' | b'w' | b'y' => 165,
        b'b' | b'v' => 150,
        b'k' => 135,
        b'0'..=b'9' => 120,
        b'j' | b'x' | b'q' | b'z' => 40,
        b'-' | b'_' | b'.' | b'/' => 90,
        _ => 30,
    }
}

/// Picks the offset of the rarest byte in `needle_lower` for single-byte SWAR anchoring.
fn rarest_byte_offset(needle_lower: &[u8]) -> usize {
    let mut best_off = 0usize;
    let mut best_rank = u8::MAX;
    for (idx, &b) in needle_lower.iter().enumerate() {
        let rank = byte_freq_rank(b);
        if rank < best_rank {
            best_rank = rank;
            best_off = idx;
        }
    }
    best_off
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SearchInput {
    pub query: String,
    pub limit: u32,
}

/// One conversation and its messages (any order).
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct SearchSource {
    pub head: ConversationHead,
    pub messages: Vec<Message>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SearchHit {
    pub conversation: String,
    pub title: String,
    pub seq: u64,
    pub message_id: String,
    pub author: String,
    pub created_at: String,
    pub snippet: String,
}

/// Why a search was refused (the corpus `reject` codes).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SearchReject {
    InvalidQuery,
    InvalidLimit,
}

impl SearchReject {
    pub fn code(self) -> &'static str {
        match self {
            Self::InvalidQuery => "invalid_query",
            Self::InvalidLimit => "invalid_limit",
        }
    }
}

/// The trimmed query, or why it is refused.
pub fn validate_search(input: &SearchInput) -> Result<String, SearchReject> {
    let query = input.query.trim();
    if query.is_empty()
        || query.chars().count() > MAX_QUERY_CHARS
        || query.chars().any(|ch| ch <= '\u{1f}' || ch == '\u{7f}')
    {
        return Err(SearchReject::InvalidQuery);
    }
    if !(MIN_SEARCH_LIMIT..=MAX_SEARCH_LIMIT).contains(&input.limit) {
        return Err(SearchReject::InvalidLimit);
    }
    Ok(query.to_string())
}

#[inline]
fn part_text(part: &Part) -> Option<&str> {
    match part {
        Part::Text { text, .. } => Some(text.as_str()),
        // A link preview is found by its title (the URL is in the text part that carries it).
        Part::LinkPreview { title, .. } => title.as_deref(),
        Part::Question(question) => question.items.first().map(|item| item.prompt.as_str()),
        Part::Widget(widget) => Some(widget.fallback.as_str()),
        Part::Work { .. } | Part::Attachment { .. } | Part::Unknown(_) => None,
    }
}

/// Matches `char::is_whitespace` for every ASCII byte (including `\x0b` vertical tab,
/// which `u8::is_ascii_whitespace` excludes).
#[inline(always)]
const fn is_ascii_unicode_ws(b: u8) -> bool {
    matches!(b, b' ' | b'\t'..=b'\r')
}

/// Fast 16-byte SWAR check that `bytes` is pure ASCII (all high bits zero).
#[inline(always)]
fn is_ascii_swar(bytes: &[u8]) -> bool {
    let (chunks8, rem8) = bytes.as_chunks::<8>();
    let (pairs, tail8) = chunks8.as_chunks::<2>();
    let mut acc = 0u64;
    for [c0, c1] in pairs {
        acc |= u64::from_le_bytes(*c0) | u64::from_le_bytes(*c1);
    }
    for c in tail8 {
        acc |= u64::from_le_bytes(*c);
    }
    if (acc & SWAR_HI) != 0 {
        return false;
    }
    rem8.iter().all(|&b| b < 0x80)
}

/// True when `s` is pure ASCII and already whitespace-collapsed: no leading/trailing
/// whitespace, no non-space ASCII whitespace (`\t`, `\n`, `\x0b`, `\x0c`, `\r`), and
/// no consecutive spaces (`"  "`).
#[inline]
fn is_collapsed_ascii(s: &str) -> bool {
    let bytes = s.as_bytes();
    if bytes.is_empty() {
        return true;
    }
    if bytes.first().is_some_and(|&b| is_ascii_unicode_ws(b))
        || bytes.last().is_some_and(|&b| is_ascii_unicode_ws(b))
    {
        return false;
    }
    let mut prev_space = false;
    for &b in bytes {
        if b >= 0x80 {
            return false;
        }
        if b == b' ' {
            if prev_space {
                return false;
            }
            prev_space = true;
        } else if is_ascii_unicode_ws(b) {
            return false;
        } else {
            prev_space = false;
        }
    }
    true
}

/// Appends whitespace-collapsed words from `s` into `out`, using a byte-level slice copy
/// fast path when `s` is ASCII.
fn push_collapsed_text(s: &str, out: &mut String) {
    if is_ascii_swar(s.as_bytes()) {
        let bytes = s.as_bytes();
        let mut i = 0usize;
        while i < bytes.len() {
            while bytes.get(i).is_some_and(|&b| is_ascii_unicode_ws(b)) {
                i = i.saturating_add(1);
            }
            let start = i;
            while bytes.get(i).is_some_and(|&b| !is_ascii_unicode_ws(b)) {
                i = i.saturating_add(1);
            }
            if start < i {
                if !out.is_empty() {
                    out.push(' ');
                }
                if let Some(word) = s.get(start..i) {
                    out.push_str(word);
                }
            }
        }
        return;
    }
    for word in s.split_whitespace() {
        if !out.is_empty() {
            out.push(' ');
        }
        out.push_str(word);
    }
}

/// The text of a message for matching and snippets: its text parts joined
/// by one space, whitespace collapsed.
pub fn message_text(message: &Message) -> String {
    let mut cap = 0usize;
    for part in &message.parts {
        if let Some(s) = part_text(part) {
            cap = cap.saturating_add(s.len()).saturating_add(1);
        }
    }
    let mut out = String::with_capacity(cap);
    for part in &message.parts {
        let Some(s) = part_text(part) else { continue };
        push_collapsed_text(s, &mut out);
    }
    out
}

/// Borrowed when the message has a single text part that is already ASCII-collapsed;
/// otherwise builds the collapsed string with [`message_text`].
#[inline]
fn message_text_cow(message: &Message) -> Cow<'_, str> {
    let mut only: Option<&str> = None;
    for part in &message.parts {
        let Some(s) = part_text(part) else { continue };
        if only.is_some() {
            return Cow::Owned(message_text(message));
        }
        only = Some(s);
    }
    match only {
        None => Cow::Borrowed(""),
        Some(s) if is_collapsed_ascii(s) => Cow::Borrowed(s),
        Some(_) => Cow::Owned(message_text(message)),
    }
}

fn fold(ch: char) -> String {
    ch.to_lowercase().collect()
}

/// Pre-decoded per-code-point lowercase target so Unicode matching never re-decodes UTF-8
/// strings on each haystack character.
#[derive(Debug, Clone, PartialEq, Eq)]
enum FoldedChar {
    /// Common case: `char::to_lowercase()` produces a single code point (ASCII or Unicode).
    Single(char),
    /// Multi-code-point lowercase expansion (e.g., U+0130 `'İ'` -> `"i\u{307}"`).
    Multi(String),
}

impl FoldedChar {
    fn from_folded(s: &str) -> Self {
        let mut chars = s.chars();
        if let (Some(c), None) = (chars.next(), chars.next()) {
            Self::Single(c)
        } else {
            Self::Multi(s.to_owned())
        }
    }

    #[inline]
    fn matches(&self, ch: char) -> bool {
        match self {
            Self::Single(want) => {
                if ch == *want {
                    return true;
                }
                if ch.is_ascii() {
                    return ch.to_ascii_lowercase() == *want;
                }
                let mut lower = ch.to_lowercase();
                lower.next() == Some(*want) && lower.next().is_none()
            }
            Self::Multi(want) => {
                if ch.is_ascii() {
                    return false;
                }
                let mut lower = ch.to_lowercase();
                let mut want_chars = want.chars();
                loop {
                    match (lower.next(), want_chars.next()) {
                        (Some(a), Some(b)) if a == b => {}
                        (None, None) => return true,
                        _ => return false,
                    }
                }
            }
        }
    }
}

#[inline(always)]
fn byte_eq_ascii_lower(hay: u8, needle_lower: u8) -> bool {
    if needle_lower.is_ascii_lowercase() {
        (hay | 0x20) == needle_lower
    } else {
        hay == needle_lower
    }
}

#[inline(always)]
fn eq_ascii_ci(hay: &[u8], needle_lower: &[u8]) -> bool {
    hay.len() == needle_lower.len()
        && hay.iter().zip(needle_lower).all(|(&h, &w)| byte_eq_ascii_lower(h, w))
}

/// Result of a single-pass 16-byte SWAR ASCII case-insensitive scan.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum AsciiScan {
    /// Found an exact ASCII case-insensitive match at byte offset `usize`.
    Found(usize),
    /// Scanned every byte of `haystack`: all bytes are ASCII and no match exists.
    NotFoundAscii,
    /// No ASCII match found, and `haystack` contains at least one non-ASCII byte
    /// (caller must fall back to Unicode matching in case a non-ASCII char like
    /// U+212A `'K'` folds to an ASCII letter).
    NotFoundNonAscii,
}

/// Single-pass 16-byte rarest-byte SWAR ASCII case-insensitive search (`needle_lower`
/// is already ASCII lowercased and `anchor_off < needle_lower.len()`).
///
/// Processes 16 bytes per iteration with ONE branch on `hits0 | hits1` and
/// simultaneously tracks ASCII-ness across the anchor window, checking prefix/suffix
/// margins only on miss so non-matching ASCII messages pay a single SWAR pass.
#[inline]
fn scan_ascii_ci_swar(
    haystack: &[u8],
    needle_lower: &[u8],
    anchor_off: usize,
    kmp_next: &[usize],
) -> AsciiScan {
    let n = needle_lower.len();
    if n == 0 {
        return if haystack.is_empty() { AsciiScan::NotFoundAscii } else { AsciiScan::Found(0) };
    }
    if haystack.len() < n {
        return if is_ascii_swar(haystack) {
            AsciiScan::NotFoundAscii
        } else {
            AsciiScan::NotFoundNonAscii
        };
    }

    let Some(&anchor) = needle_lower.get(anchor_off) else {
        return AsciiScan::NotFoundAscii;
    };
    let tail_margin = n - 1 - anchor_off;
    let search_len = haystack.len() - (n - 1);
    let scan = haystack.get(anchor_off..anchor_off + search_len).unwrap_or_default();

    let mask = if anchor.is_ascii_lowercase() { SWAR_CASE } else { 0 };
    let want = SWAR_LO.wrapping_mul(u64::from(anchor));

    let mut non_ascii = 0u64;
    let mut partial_checks = 0usize;

    let second_off = if anchor_off == 0 { n - 1 } else { 0 };
    let second_byte = needle_lower.get(second_off).copied().unwrap_or(0);

    let (all_chunks8, rem8) = scan.as_chunks::<8>();
    let (pairs, chunks8) = all_chunks8.as_chunks::<2>();
    for (ci, [c0, c1]) in pairs.iter().enumerate() {
        let w0 = u64::from_le_bytes(*c0);
        let w1 = u64::from_le_bytes(*c1);
        non_ascii |= w0 | w1;
        let d0 = (w0 | mask) ^ want;
        let d1 = (w1 | mask) ^ want;
        let mut h0 = d0.wrapping_sub(SWAR_LO) & !d0 & SWAR_HI;
        let mut h1 = d1.wrapping_sub(SWAR_LO) & !d1 & SWAR_HI;
        if (h0 | h1) == 0 {
            continue;
        }
        let chunk_base = ci << 4;
        while h0 != 0 {
            let pos = chunk_base + ((h0.trailing_zeros() >> 3) as usize);
            if n == 1
                || (haystack
                    .get(pos + second_off)
                    .is_some_and(|&b| byte_eq_ascii_lower(b, second_byte))
                    && haystack.get(pos..pos + n).is_some_and(|win| eq_ascii_ci(win, needle_lower)))
            {
                return AsciiScan::Found(pos);
            }
            partial_checks += 1;
            if partial_checks >= 32 && !kmp_next.is_empty() {
                let from = pos + 1;
                if let Some(rest) = haystack.get(from..) {
                    if let Some(off) = find_ascii_ci_kmp(rest, needle_lower, kmp_next) {
                        return AsciiScan::Found(from + off);
                    }
                    return if (non_ascii & SWAR_HI) == 0 && is_ascii_swar(haystack) {
                        AsciiScan::NotFoundAscii
                    } else {
                        AsciiScan::NotFoundNonAscii
                    };
                }
            }
            h0 &= h0 - 1;
        }
        while h1 != 0 {
            let pos = chunk_base + 8 + ((h1.trailing_zeros() >> 3) as usize);
            if n == 1
                || (haystack
                    .get(pos + second_off)
                    .is_some_and(|&b| byte_eq_ascii_lower(b, second_byte))
                    && haystack.get(pos..pos + n).is_some_and(|win| eq_ascii_ci(win, needle_lower)))
            {
                return AsciiScan::Found(pos);
            }
            partial_checks += 1;
            if partial_checks >= 32 && !kmp_next.is_empty() {
                let from = pos + 1;
                if let Some(rest) = haystack.get(from..) {
                    if let Some(off) = find_ascii_ci_kmp(rest, needle_lower, kmp_next) {
                        return AsciiScan::Found(from + off);
                    }
                    return if (non_ascii & SWAR_HI) == 0 && is_ascii_swar(haystack) {
                        AsciiScan::NotFoundAscii
                    } else {
                        AsciiScan::NotFoundNonAscii
                    };
                }
            }
            h1 &= h1 - 1;
        }
    }

    let base8 = pairs.len() << 4;
    for (ci, chunk) in chunks8.iter().enumerate() {
        let w = u64::from_le_bytes(*chunk);
        non_ascii |= w;
        let d = (w | mask) ^ want;
        let mut h = d.wrapping_sub(SWAR_LO) & !d & SWAR_HI;
        while h != 0 {
            let pos = base8 + (ci << 3) + ((h.trailing_zeros() >> 3) as usize);
            if n == 1
                || haystack.get(pos..pos + n).is_some_and(|win| eq_ascii_ci(win, needle_lower))
            {
                return AsciiScan::Found(pos);
            }
            h &= h - 1;
        }
    }

    let base_rem = base8 + (chunks8.len() << 3);
    let mut rem_non_ascii = 0u8;
    for (j, &b) in rem8.iter().enumerate() {
        rem_non_ascii |= b;
        if byte_eq_ascii_lower(b, anchor) {
            let pos = base_rem + j;
            if n == 1
                || haystack.get(pos..pos + n).is_some_and(|win| eq_ascii_ci(win, needle_lower))
            {
                return AsciiScan::Found(pos);
            }
        }
    }

    if (non_ascii & SWAR_HI) != 0 || (rem_non_ascii & 0x80) != 0 {
        return AsciiScan::NotFoundNonAscii;
    }
    if anchor_off > 0 && !is_ascii_swar(haystack.get(..anchor_off).unwrap_or_default()) {
        return AsciiScan::NotFoundNonAscii;
    }
    if tail_margin > 0
        && !is_ascii_swar(haystack.get(haystack.len() - tail_margin..).unwrap_or_default())
    {
        return AsciiScan::NotFoundNonAscii;
    }
    AsciiScan::NotFoundAscii
}

/// Zero-allocation ASCII case-insensitive substring search (`needle_lower` is already ASCII
/// lowercased). Uses 16-byte rarest-byte SWAR with KMP fallback so both common prose and
/// repetitive adversarial inputs run in linear time.
#[inline]
fn find_ascii_ci(
    haystack: &[u8],
    needle_lower: &[u8],
    anchor_off: usize,
    kmp_next: &[usize],
) -> Option<usize> {
    match scan_ascii_ci_swar(haystack, needle_lower, anchor_off, kmp_next) {
        AsciiScan::Found(pos) => Some(pos),
        AsciiScan::NotFoundAscii | AsciiScan::NotFoundNonAscii => None,
    }
}

/// The length of the needle's prefix matched after one more item, from `at` matched before it.
/// `matches(k)` says whether the item is the needle's item `k`.
#[inline]
fn kmp_step(mut at: usize, kmp_next: &[usize], matches: impl Fn(usize) -> bool) -> usize {
    loop {
        if matches(at) {
            return at.saturating_add(1);
        }
        let Some(before) = at.checked_sub(1) else { return 0 };
        at = kmp_next.get(before).copied().unwrap_or(0);
    }
}

fn find_ascii_ci_kmp(haystack: &[u8], needle_lower: &[u8], kmp_next: &[usize]) -> Option<usize> {
    let n = needle_lower.len();
    let mut j = 0usize;
    for (i, &b) in haystack.iter().enumerate() {
        j = kmp_step(j, kmp_next, |k| {
            needle_lower.get(k).is_some_and(|&w| byte_eq_ascii_lower(b, w))
        });
        if j == n {
            return Some(i.saturating_add(1).saturating_sub(n));
        }
    }
    None
}

/// Zero-allocation code-point KMP search over UTF-8 `text`, matching `ch.to_lowercase()` against
/// each pre-decoded [`FoldedChar`] in `needle`.
fn find_unicode_kmp(text: &str, needle: &[FoldedChar], kmp_next: &[usize]) -> Option<usize> {
    let n = needle.len();
    if n == 0 {
        return (!text.is_empty()).then_some(0);
    }
    let mut j = 0usize;
    for (char_idx, ch) in text.chars().enumerate() {
        j = kmp_step(j, kmp_next, |k| needle.get(k).is_some_and(|want| want.matches(ch)));
        if j == n {
            return Some(char_idx.saturating_add(1).saturating_sub(n));
        }
    }
    None
}

fn build_kmp_next<T: PartialEq>(needle: &[T]) -> Vec<usize> {
    let mut next = Vec::with_capacity(needle.len());
    let mut j = 0usize;
    for (i, item) in needle.iter().enumerate() {
        if i > 0 {
            j = kmp_step(j, &next, |k| needle.get(k) == Some(item));
        }
        next.push(j);
    }
    next
}

/// Precompiled query for repeated matching across many messages with zero per-character
/// allocations and zero-allocation rejection of non-matching messages directly on `message.parts`.
#[derive(Debug, Clone)]
pub struct CompiledQuery {
    folded: Vec<FoldedChar>,
    kmp_next: Vec<usize>,
    /// Present when every folded code point is a single ASCII byte.
    ascii_lower: Option<Vec<u8>>,
    ascii_anchor: usize,
    /// Longest contiguous non-whitespace word in `ascii_lower`, used to reject all-ASCII messages
    /// directly on `message.parts` without allocating `message_text`.
    ascii_prefilter: Option<Vec<u8>>,
    ascii_prefilter_anchor: usize,
    ascii_prefilter_kmp: Vec<usize>,
    /// Longest contiguous non-whitespace word in `folded`, used to reject non-ASCII messages
    /// directly on `message.parts` without allocating `message_text`.
    unicode_prefilter: Option<Vec<FoldedChar>>,
    unicode_prefilter_kmp: Vec<usize>,
}

impl CompiledQuery {
    /// Compiles a validated (or arbitrary) query string for repeated search.
    pub fn new(query: &str) -> Self {
        Self::from_folded(&fold_query(query))
    }

    /// Compiles a pre-folded query slice (from [`fold_query`]).
    pub fn from_folded(folded_strings: &[String]) -> Self {
        let folded: Vec<FoldedChar> =
            folded_strings.iter().map(|s| FoldedChar::from_folded(s)).collect();
        let kmp_next = build_kmp_next(&folded);
        let ascii_lower = if folded_strings.iter().all(|s| s.len() == 1 && s.is_ascii()) {
            Some(folded_strings.iter().filter_map(|s| s.bytes().next()).collect::<Vec<u8>>())
        } else {
            None
        };
        let ascii_anchor = ascii_lower.as_deref().map_or(0, rarest_byte_offset);
        let ascii_prefilter = ascii_lower.as_deref().and_then(|bytes| {
            bytes
                .split(|&b| (b as char).is_whitespace())
                .filter(|w| !w.is_empty())
                .max_by_key(|w| w.len())
                .map(|w| w.to_vec())
        });
        let ascii_prefilter_anchor = ascii_prefilter.as_deref().map_or(0, rarest_byte_offset);
        let ascii_prefilter_kmp =
            ascii_prefilter.as_deref().map(build_kmp_next).unwrap_or_default();
        let unicode_prefilter = folded
            .split(|fc| matches!(fc, FoldedChar::Single(c) if c.is_whitespace()))
            .filter(|w| !w.is_empty())
            .max_by_key(|w| w.len())
            .map(|w| w.to_vec());
        let unicode_prefilter_kmp =
            unicode_prefilter.as_deref().map(build_kmp_next).unwrap_or_default();
        Self {
            folded,
            kmp_next,
            ascii_lower,
            ascii_anchor,
            ascii_prefilter,
            ascii_prefilter_anchor,
            ascii_prefilter_kmp,
            unicode_prefilter,
            unicode_prefilter_kmp,
        }
    }

    /// Number of code points in the query.
    #[inline]
    pub fn len(&self) -> usize {
        self.folded.len()
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.folded.is_empty()
    }

    /// Code-point offset of the first case-insensitive match in collapsed `text`.
    #[inline]
    pub fn find_in_text(&self, text: &str) -> Option<usize> {
        if let Some(ascii) = &self.ascii_lower
            && is_ascii_swar(text.as_bytes())
        {
            return find_ascii_ci(text.as_bytes(), ascii, self.ascii_anchor, &self.kmp_next);
        }
        find_unicode_kmp(text, &self.folded, &self.kmp_next)
    }

    /// Fast zero-allocation necessary check on raw `message.parts`. Returns `false` only when
    /// `message_text(message)` is guaranteed not to match.
    #[inline]
    fn may_match_message(&self, message: &Message) -> bool {
        if let Some(word) = &self.ascii_prefilter {
            for part in &message.parts {
                let Some(s) = part_text(part) else { continue };
                match scan_ascii_ci_swar(
                    s.as_bytes(),
                    word,
                    self.ascii_prefilter_anchor,
                    &self.ascii_prefilter_kmp,
                ) {
                    AsciiScan::Found(_) => return true,
                    AsciiScan::NotFoundAscii => {}
                    AsciiScan::NotFoundNonAscii => {
                        if let Some(uword) = &self.unicode_prefilter {
                            if find_unicode_kmp(s, uword, &self.unicode_prefilter_kmp).is_some() {
                                return true;
                            }
                        } else {
                            return true;
                        }
                    }
                }
            }
            return false;
        }
        let Some(uword) = &self.unicode_prefilter else {
            return true;
        };
        for part in &message.parts {
            let Some(s) = part_text(part) else { continue };
            if find_unicode_kmp(s, uword, &self.unicode_prefilter_kmp).is_some() {
                return true;
            }
        }
        false
    }

    /// Whether `message` matches this compiled query, with its hit.
    pub fn search_hit(&self, head: &ConversationHead, message: &Message) -> Option<SearchHit> {
        if message.conversation != head.id || message.retracted_at.is_some() {
            return None;
        }
        if !self.may_match_message(message) {
            return None;
        }
        let text = message_text_cow(message);
        let at = self.find_in_text(&text)?;
        Some(SearchHit {
            conversation: head.id.clone(),
            title: head.title.clone(),
            seq: message.seq,
            message_id: message.id.clone(),
            author: message.author.clone(),
            created_at: message.created_at.clone(),
            snippet: snippet_of(&text, at, self.folded.len()),
        })
    }
}

/// Up to `SNIPPET_CHARS` characters centered on the match at `at` (a code
/// point offset), with an ellipsis where it cuts.
pub fn snippet_of(text: &str, at: usize, length: usize) -> String {
    if text.len() <= SNIPPET_CHARS {
        return text.to_string();
    }
    if is_ascii_swar(text.as_bytes()) {
        let char_len = text.len();
        let half = (SNIPPET_CHARS as i64).saturating_sub(length as i64).div_euclid(2);
        let centered = (at as i64).saturating_sub(half);
        let max_start = char_len.saturating_sub(SNIPPET_CHARS) as i64;
        let start = usize::try_from(centered.clamp(0, max_start)).unwrap_or(0);
        let end = start.saturating_add(SNIPPET_CHARS).min(char_len);
        let mut snippet = String::with_capacity(end.saturating_sub(start).saturating_add(6));
        if start > 0 {
            snippet.push('…');
        }
        snippet.push_str(text.get(start..end).unwrap_or_default());
        if end < char_len {
            snippet.push('…');
        }
        return snippet;
    }
    let char_len = text.chars().count();
    if char_len <= SNIPPET_CHARS {
        return text.to_string();
    }
    let half = (SNIPPET_CHARS as i64).saturating_sub(length as i64).div_euclid(2);
    let centered = (at as i64).saturating_sub(half);
    let max_start = char_len.saturating_sub(SNIPPET_CHARS) as i64;
    let start = usize::try_from(centered.clamp(0, max_start)).unwrap_or(0);
    let end = start.saturating_add(SNIPPET_CHARS).min(char_len);
    let mut start_byte = 0usize;
    let mut end_byte = text.len();
    for (ci, (bi, _)) in text.char_indices().enumerate() {
        if ci == start {
            start_byte = bi;
        }
        if ci == end {
            end_byte = bi;
            break;
        }
    }
    let mut snippet = String::with_capacity(end_byte.saturating_sub(start_byte).saturating_add(6));
    if start > 0 {
        snippet.push('…');
    }
    snippet.push_str(text.get(start_byte..end_byte).unwrap_or_default());
    if end < char_len {
        snippet.push('…');
    }
    snippet
}

/// Whether `message` matches `needle` (folded per code point), with its hit.
pub fn search_hit(
    head: &ConversationHead,
    message: &Message,
    needle: &[String],
) -> Option<SearchHit> {
    if message.conversation != head.id || message.retracted_at.is_some() {
        return None;
    }
    let is_ascii_needle = needle.iter().all(|s| s.len() == 1 && s.is_ascii());
    if is_ascii_needle {
        let ascii: Vec<u8> = needle.iter().filter_map(|s| s.bytes().next()).collect();
        if let Some(word) = ascii
            .split(|&b| (b as char).is_whitespace())
            .filter(|w| !w.is_empty())
            .max_by_key(|w| w.len())
        {
            let word_anchor = rarest_byte_offset(word);
            let mut all_ascii = true;
            let mut any_hit = false;
            for part in &message.parts {
                let Some(s) = part_text(part) else { continue };
                match scan_ascii_ci_swar(s.as_bytes(), word, word_anchor, &[]) {
                    AsciiScan::Found(_) => {
                        any_hit = true;
                        break;
                    }
                    AsciiScan::NotFoundAscii => {}
                    AsciiScan::NotFoundNonAscii => {
                        all_ascii = false;
                        break;
                    }
                }
            }
            if all_ascii && !any_hit {
                return None;
            }
        }
        let text = message_text_cow(message);
        let at = if is_ascii_swar(text.as_bytes()) {
            let kmp = if ascii.len() > 16 { build_kmp_next(&ascii) } else { Vec::new() };
            let anchor = rarest_byte_offset(&ascii);
            find_ascii_ci(text.as_bytes(), &ascii, anchor, &kmp)?
        } else {
            let folded: Vec<FoldedChar> =
                needle.iter().map(|s| FoldedChar::from_folded(s)).collect();
            let kmp = build_kmp_next(&folded);
            find_unicode_kmp(&text, &folded, &kmp)?
        };
        return Some(SearchHit {
            conversation: head.id.clone(),
            title: head.title.clone(),
            seq: message.seq,
            message_id: message.id.clone(),
            author: message.author.clone(),
            created_at: message.created_at.clone(),
            snippet: snippet_of(&text, at, needle.len()),
        });
    }
    let folded: Vec<FoldedChar> = needle.iter().map(|s| FoldedChar::from_folded(s)).collect();
    let kmp = build_kmp_next(&folded);
    let text = message_text_cow(message);
    let at = find_unicode_kmp(&text, &folded, &kmp)?;
    Some(SearchHit {
        conversation: head.id.clone(),
        title: head.title.clone(),
        seq: message.seq,
        message_id: message.id.clone(),
        author: message.author.clone(),
        created_at: message.created_at.clone(),
        snippet: snippet_of(&text, at, needle.len()),
    })
}

/// The query folded per code point, for `search_hit`.
pub fn fold_query(query: &str) -> Vec<String> {
    query.chars().map(fold).collect()
}

#[derive(Clone, Copy)]
struct HitKey<'a> {
    created_at: &'a str,
    conversation: &'a str,
    seq: u64,
    order: usize,
}

#[inline]
fn cmp_hit_keys(a: HitKey<'_>, b: HitKey<'_>) -> Ordering {
    b.created_at
        .cmp(a.created_at)
        .then_with(|| a.conversation.cmp(b.conversation))
        .then_with(|| b.seq.cmp(&a.seq))
        .then_with(|| a.order.cmp(&b.order))
}

/// Newest first, then conversation id ascending, then seq descending.
pub fn sort_hits(hits: &mut [SearchHit]) {
    hits.sort_by(|a, b| {
        b.created_at
            .cmp(&a.created_at)
            .then_with(|| a.conversation.cmp(&b.conversation))
            .then_with(|| b.seq.cmp(&a.seq))
    });
}

#[derive(Debug, Eq, PartialEq)]
struct RankedHit {
    hit: SearchHit,
    order: usize,
}

impl Ord for RankedHit {
    #[inline]
    fn cmp(&self, other: &Self) -> Ordering {
        cmp_hit_keys(
            HitKey {
                created_at: &self.hit.created_at,
                conversation: &self.hit.conversation,
                seq: self.hit.seq,
                order: self.order,
            },
            HitKey {
                created_at: &other.hit.created_at,
                conversation: &other.hit.conversation,
                seq: other.hit.seq,
                order: other.order,
            },
        )
    }
}

impl PartialOrd for RankedHit {
    #[inline]
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

/// Bounded top-K accumulator in exact [`sort_hits`] order (including input-order stability for
/// ties). Once full, candidate messages ranked worse than the current worst kept hit are skipped
/// before text scanning or snippet allocation.
#[derive(Debug)]
pub struct TopKHits {
    limit: usize,
    seen: usize,
    heap: BinaryHeap<RankedHit>,
}

impl TopKHits {
    pub fn new(limit: usize) -> Self {
        Self {
            limit,
            seen: 0,
            heap: BinaryHeap::with_capacity(limit.min(MAX_SEARCH_LIMIT as usize).saturating_add(1)),
        }
    }

    /// Evaluates `message` against `query` only if its rank can enter the top-K set.
    #[inline]
    pub fn consider(&mut self, head: &ConversationHead, message: &Message, query: &CompiledQuery) {
        if self.limit == 0 || message.conversation != head.id || message.retracted_at.is_some() {
            return;
        }
        let order = self.seen;
        self.seen = self.seen.saturating_add(1);
        if self.heap.len() == self.limit
            && let Some(worst) = self.heap.peek()
            && cmp_hit_keys(
                HitKey {
                    created_at: &message.created_at,
                    conversation: &head.id,
                    seq: message.seq,
                    order,
                },
                HitKey {
                    created_at: &worst.hit.created_at,
                    conversation: &worst.hit.conversation,
                    seq: worst.hit.seq,
                    order: worst.order,
                },
            ) != Ordering::Less
        {
            return;
        }
        if let Some(hit) = query.search_hit(head, message) {
            if self.heap.len() == self.limit {
                self.heap.pop();
            }
            self.heap.push(RankedHit { hit, order });
        }
    }

    /// Consumes the accumulator and returns hits in exact [`sort_hits`] order.
    pub fn into_sorted_hits(self) -> Vec<SearchHit> {
        self.heap.into_sorted_vec().into_iter().map(|entry| entry.hit).collect()
    }
}

/// The search over in-memory sources (the corpus form).
pub fn search_conversations(
    actor: &str,
    input: &SearchInput,
    sources: &[SearchSource],
) -> Result<Vec<SearchHit>, SearchReject> {
    let query = CompiledQuery::new(&validate_search(input)?);
    let mut top = TopKHits::new(input.limit as usize);
    for source in sources {
        if source.head.participant(actor).is_none() {
            continue;
        }
        for message in &source.messages {
            top.consider(&source.head, message, &query);
        }
    }
    Ok(top.into_sorted_hits())
}
