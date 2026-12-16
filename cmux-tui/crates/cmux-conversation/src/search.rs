//! `conversation-search` (the local owner) and `home.search` (the cloud
//! read): one read model, shared with the cloud reducer through the corpus
//! `backend/packages/home-core/conformance/conversation-search-cases.json`.
//!
//! Home messages only, in conversations where the actor is a participant. The
//! match is a case-insensitive substring of the text parts: both sides are
//! lower-cased per code point (`char::to_lowercase`), so every script works
//! without a tokenizer. Order: newest `created_at` first, then conversation id
//! ascending, then seq descending. A retracted message never matches.

use std::cmp::Ordering;
use std::collections::BinaryHeap;

use serde::{Deserialize, Serialize};

use crate::types::{ConversationHead, Message, Part};

pub const MAX_QUERY_CHARS: usize = 200;
pub const SNIPPET_CHARS: usize = 120;
pub const MIN_SEARCH_LIMIT: u32 = 1;
pub const MAX_SEARCH_LIMIT: u32 = 100;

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
        for word in s.split_whitespace() {
            if !out.is_empty() {
                out.push(' ');
            }
            out.push_str(word);
        }
    }
    out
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

#[inline]
fn byte_eq_ascii_lower(hay: u8, needle_lower: u8) -> bool {
    if needle_lower.is_ascii_lowercase() {
        (hay | 0x20) == needle_lower
    } else {
        hay == needle_lower
    }
}

/// Zero-allocation ASCII case-insensitive substring search (`needle_lower` is already ASCII
/// lowercased). Uses first+last byte anchoring with KMP fallback so both common prose and
/// repetitive adversarial inputs run in linear time.
fn find_ascii_ci(haystack: &[u8], needle_lower: &[u8], kmp_next: &[usize]) -> Option<usize> {
    let n = needle_lower.len();
    if n == 0 {
        return (!haystack.is_empty()).then_some(0);
    }
    if n > haystack.len() {
        return None;
    }
    let first = needle_lower[0];
    let first_is_alpha = first.is_ascii_lowercase();
    if n == 1 {
        return if first_is_alpha {
            haystack.iter().position(|&b| (b | 0x20) == first)
        } else {
            haystack.iter().position(|&b| b == first)
        };
    }
    let last = needle_lower[n - 1];
    let last_is_alpha = last.is_ascii_lowercase();
    let max_start = haystack.len() - n;
    let mid = &needle_lower[1..n - 1];
    let mut partial_checks = 0usize;
    let mut i = 0usize;
    while i <= max_start {
        let b0 = haystack[i];
        let first_ok = if first_is_alpha { (b0 | 0x20) == first } else { b0 == first };
        if !first_ok {
            i += 1;
            continue;
        }
        let bl = haystack[i + n - 1];
        let last_ok = if last_is_alpha { (bl | 0x20) == last } else { bl == last };
        if last_ok {
            if mid.is_empty()
                || haystack[i + 1..i + n - 1]
                    .iter()
                    .zip(mid.iter())
                    .all(|(&h, &w)| byte_eq_ascii_lower(h, w))
            {
                return Some(i);
            }
            partial_checks += 1;
            if partial_checks >= 32 && !kmp_next.is_empty() {
                return find_ascii_ci_kmp(&haystack[i + 1..], needle_lower, kmp_next)
                    .map(|off| i + 1 + off);
            }
        }
        i += 1;
    }
    None
}

fn find_ascii_ci_kmp(haystack: &[u8], needle_lower: &[u8], kmp_next: &[usize]) -> Option<usize> {
    let n = needle_lower.len();
    let mut j = 0usize;
    for (i, &b) in haystack.iter().enumerate() {
        while j > 0 && !byte_eq_ascii_lower(b, needle_lower[j]) {
            j = kmp_next[j - 1];
        }
        if byte_eq_ascii_lower(b, needle_lower[j]) {
            j += 1;
            if j == n {
                return Some(i + 1 - n);
            }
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
        while j > 0 && !needle[j].matches(ch) {
            j = kmp_next[j - 1];
        }
        if needle[j].matches(ch) {
            j += 1;
            if j == n {
                return Some(char_idx + 1 - n);
            }
        }
    }
    None
}

fn build_kmp_next<T: PartialEq>(needle: &[T]) -> Vec<usize> {
    let n = needle.len();
    let mut next = vec![0usize; n];
    let mut j = 0usize;
    for i in 1..n {
        while j > 0 && needle[i] != needle[j] {
            j = next[j - 1];
        }
        if needle[i] == needle[j] {
            j += 1;
        }
        next[i] = j;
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
    /// Longest contiguous non-whitespace word in `ascii_lower`, used to reject all-ASCII messages
    /// directly on `message.parts` without allocating `message_text`.
    ascii_prefilter: Option<Vec<u8>>,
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
            Some(folded_strings.iter().map(|s| s.as_bytes()[0]).collect::<Vec<u8>>())
        } else {
            None
        };
        let ascii_prefilter = ascii_lower.as_deref().and_then(|bytes| {
            bytes
                .split(|&b| (b as char).is_whitespace())
                .filter(|w| !w.is_empty())
                .max_by_key(|w| w.len())
                .map(|w| w.to_vec())
        });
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
            ascii_prefilter,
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
            && text.is_ascii()
        {
            return find_ascii_ci(text.as_bytes(), ascii, &self.kmp_next);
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
                if s.is_ascii() {
                    if find_ascii_ci(s.as_bytes(), word, &self.ascii_prefilter_kmp).is_some() {
                        return true;
                    }
                } else if let Some(uword) = &self.unicode_prefilter {
                    if find_unicode_kmp(s, uword, &self.unicode_prefilter_kmp).is_some() {
                        return true;
                    }
                } else {
                    return true;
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
        let text = message_text(message);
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
    if text.is_ascii() {
        let char_len = text.len();
        let centered = at as i64 - ((SNIPPET_CHARS as i64 - length as i64).div_euclid(2));
        let start = centered.clamp(0, (char_len - SNIPPET_CHARS) as i64) as usize;
        let end = (start + SNIPPET_CHARS).min(char_len);
        let mut snippet = String::with_capacity(end - start + 6);
        if start > 0 {
            snippet.push('…');
        }
        snippet.push_str(&text[start..end]);
        if end < char_len {
            snippet.push('…');
        }
        return snippet;
    }
    let char_len = text.chars().count();
    if char_len <= SNIPPET_CHARS {
        return text.to_string();
    }
    let centered = at as i64 - ((SNIPPET_CHARS as i64 - length as i64).div_euclid(2));
    let start = centered.clamp(0, (char_len - SNIPPET_CHARS) as i64) as usize;
    let end = (start + SNIPPET_CHARS).min(char_len);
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
    let mut snippet = String::with_capacity(end_byte - start_byte + 6);
    if start > 0 {
        snippet.push('…');
    }
    snippet.push_str(&text[start_byte..end_byte]);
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
        let ascii: Vec<u8> = needle.iter().map(|s| s.as_bytes()[0]).collect();
        if let Some(word) = ascii
            .split(|&b| (b as char).is_whitespace())
            .filter(|w| !w.is_empty())
            .max_by_key(|w| w.len())
        {
            let mut all_ascii = true;
            let mut any_hit = false;
            for part in &message.parts {
                let Some(s) = part_text(part) else { continue };
                if !s.is_ascii() {
                    all_ascii = false;
                    break;
                }
                if !any_hit && find_ascii_ci(s.as_bytes(), word, &[]).is_some() {
                    any_hit = true;
                }
            }
            if all_ascii && !any_hit {
                return None;
            }
        }
        let text = message_text(message);
        let at = if text.is_ascii() {
            let kmp = if ascii.len() > 16 { build_kmp_next(&ascii) } else { Vec::new() };
            find_ascii_ci(text.as_bytes(), &ascii, &kmp)?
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
    let text = message_text(message);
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
            heap: BinaryHeap::with_capacity(limit.min(MAX_SEARCH_LIMIT as usize) + 1),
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
