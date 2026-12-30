//! Low-level token/substring/edit matching over `FoldedText` (ASCII `memchr` fast path +
//! Unicode fallback).

use crate::text::{
    FoldedChars, FoldedText, MINIMUM_STEM, bonus_val, forward_window_end_bytes,
    has_substring_bytes, reverse_window_start_bytes, substring_start_bytes,
};
use memchr::memchr;
use smallvec::SmallVec;

pub(super) struct TokenMatch {
    pub score: i64,
    pub start: usize,
    pub end: usize,
}

#[inline]
fn start_penalty(start: usize) -> i64 {
    i64::try_from(start.min(12)).unwrap_or(12)
}

/// Copies an all-ASCII `&[char]` token into a stack buffer; `None` if any char is non-ASCII.
#[inline]
pub(super) fn chars_to_ascii(token: &[char]) -> Option<SmallVec<[u8; 32]>> {
    let mut out = SmallVec::with_capacity(token.len());
    for &c in token {
        if !c.is_ascii() {
            return None;
        }
        out.push(c as u8);
    }
    Some(out)
}

pub(super) fn substring_start_chars(
    needle: &[char],
    folded: &[char],
    bonuses: &[u8],
    require_boundary: bool,
) -> Option<usize> {
    let (&first, tail) = needle.split_first()?;
    if needle.len() > folded.len() {
        return None;
    }
    let limit = folded.len().saturating_sub(needle.len()).saturating_add(1);
    if require_boundary {
        for (start, (&ch, &b)) in folded.iter().zip(bonuses).take(limit).enumerate() {
            if bonus_val(b) >= 7
                && ch == first
                && folded.get(start.saturating_add(1)..start.saturating_add(needle.len()))
                    == Some(tail)
            {
                return Some(start);
            }
        }
    } else {
        for (start, &ch) in folded.iter().take(limit).enumerate() {
            if ch == first
                && folded.get(start.saturating_add(1)..start.saturating_add(needle.len()))
                    == Some(tail)
            {
                return Some(start);
            }
        }
    }
    None
}

/// Specialized score for a contiguous match of length `len` at `start`: every position matches
/// consecutively, avoiding per-character equality checks and `token` reads.
#[inline]
fn contiguous_window_score(bonuses: &[u8], start: usize, len: usize) -> i64 {
    let Some(bonus_win) = bonuses.get(start..start.saturating_add(len).min(bonuses.len())) else {
        return start_penalty(start).saturating_neg();
    };
    let Some((&first_raw, rest)) = bonus_win.split_first() else {
        return start_penalty(start).saturating_neg();
    };
    let first_bonus = i64::from(bonus_val(first_raw));
    let run_bonus = first_bonus;
    // First matched character gets 2x bonus + 16 base.
    let mut score = 16i64.saturating_add(first_bonus.saturating_mul(2));
    for &raw_bonus in rest {
        let bonus = i64::from(bonus_val(raw_bonus)).max(run_bonus);
        // Each consecutive match adds +5 run bonus + 16 base + bonus.
        score = score.saturating_add(21i64.saturating_add(bonus));
    }
    score.saturating_sub(start_penalty(start))
}

#[inline]
fn window_score<T: Copy + Eq>(
    token: &[T],
    folded: &[T],
    bonuses: &[u8],
    start: usize,
    end: usize,
) -> i64 {
    let slice_end = end.saturating_add(1).min(folded.len()).min(bonuses.len());
    let (Some(folded_win), Some(bonus_win)) =
        (folded.get(start..slice_end), bonuses.get(start..slice_end))
    else {
        return start_penalty(start).saturating_neg();
    };
    let mut score = 0i64;
    let mut token_index = 0usize;
    let mut prev_matched = false;
    let mut run_bonus = 0i64;
    for (&ch, &raw_bonus) in folded_win.iter().zip(bonus_win) {
        let Some(&want) = token.get(token_index) else {
            break;
        };
        if ch == want {
            let mut bonus = i64::from(bonus_val(raw_bonus));
            if prev_matched {
                bonus = bonus.max(run_bonus);
                score = score.saturating_add(5);
            } else {
                run_bonus = bonus;
            }
            if token_index == 0 {
                bonus = bonus.saturating_mul(2);
            }
            score = score.saturating_add(16i64.saturating_add(bonus));
            prev_matched = true;
            token_index = token_index.saturating_add(1);
        } else {
            score = score.saturating_sub(if prev_matched { 3 } else { 1 });
            prev_matched = false;
        }
    }
    score.saturating_sub(start_penalty(start))
}

fn forward_window_end_chars(token: &[char], folded: &[char], start: usize) -> Option<usize> {
    let mut token_index = 0usize;
    let mut want = *token.first()?;
    for (offset, &scalar) in folded.get(start..)?.iter().enumerate() {
        if scalar == want {
            token_index = token_index.saturating_add(1);
            match token.get(token_index) {
                Some(&next) => want = next,
                None => return Some(start.saturating_add(offset)),
            }
        }
    }
    None
}

pub(super) fn token_score_bytes(
    token: &[u8],
    first_mask: u64,
    text: &FoldedText,
    bytes: &[u8],
) -> Option<TokenMatch> {
    let Some(&first) = token.first() else {
        return Some(TokenMatch { score: 0, start: 0, end: 0 });
    };
    if token.len() > bytes.len() {
        return None;
    }
    let has_word_start = text.word_start_mask & first_mask == first_mask;
    if has_word_start && let Some(start) = substring_start_bytes(token, bytes, &text.bonus, true) {
        let end = start.saturating_add(token.len()).saturating_sub(1);
        return Some(TokenMatch {
            score: contiguous_window_score(&text.bonus, start, token.len()),
            start,
            end,
        });
    }
    let end = forward_window_end_bytes(token, bytes, 0)?;
    let mut start = reverse_window_start_bytes(token, bytes, end);
    let mut end = end;
    let mut best = if end.saturating_sub(start).saturating_add(1) == token.len() {
        contiguous_window_score(&text.bonus, start, token.len())
    } else {
        window_score(token, bytes, &text.bonus, start, end)
    };
    if has_word_start && text.bonus.get(start).is_some_and(|&b| bonus_val(b) < 9) {
        let mut pos = 0usize;
        let mut alt_index = None;
        while pos < bytes.len() {
            let Some(tail) = bytes.get(pos..) else { break };
            let Some(rel) = memchr(first, tail) else { break };
            let idx = pos.saturating_add(rel);
            if idx != start && text.bonus.get(idx).is_some_and(|&b| bonus_val(b) >= 7) {
                alt_index = Some(idx);
                break;
            }
            pos = idx.saturating_add(1);
        }
        if let Some(index) = alt_index
            && let Some(alternate_end) = forward_window_end_bytes(token, bytes, index)
        {
            let alternate = window_score(token, bytes, &text.bonus, index, alternate_end);
            if alternate > best {
                best = alternate;
                start = index;
                end = alternate_end;
            }
        }
    }
    Some(TokenMatch { score: best, start, end })
}

pub(super) fn token_score(
    token: &[char],
    token_bytes: Option<&[u8]>,
    first_mask: u64,
    text: &FoldedText,
) -> Option<TokenMatch> {
    match &text.folded {
        FoldedChars::Ascii(bytes) => {
            if let Some(tb) = token_bytes {
                return token_score_bytes(tb, first_mask, text, bytes);
            }
            let buf = chars_to_ascii(token)?;
            token_score_bytes(&buf, first_mask, text, bytes)
        }
        FoldedChars::Unicode(chars) => {
            let Some(&first) = token.first() else {
                return Some(TokenMatch { score: 0, start: 0, end: 0 });
            };
            if token.len() > chars.len() {
                return None;
            }
            let has_word_start = text.word_start_mask & first_mask == first_mask;
            if has_word_start
                && let Some(start) = substring_start_chars(token, chars, &text.bonus, true)
            {
                let end = start.saturating_add(token.len()).saturating_sub(1);
                return Some(TokenMatch {
                    score: contiguous_window_score(&text.bonus, start, token.len()),
                    start,
                    end,
                });
            }
            let end = forward_window_end_chars(token, chars, 0)?;
            let mut token_index = token.len().saturating_sub(1);
            let mut start = end;
            if let Some(prefix) = chars.get(..=end) {
                let mut want = token.get(token_index).copied();
                for (index, &ch) in prefix.iter().enumerate().rev() {
                    if Some(ch) == want {
                        if token_index == 0 {
                            start = index;
                            break;
                        }
                        token_index = token_index.saturating_sub(1);
                        want = token.get(token_index).copied();
                    }
                }
            }
            let mut end = end;
            let mut best = window_score(token, chars, &text.bonus, start, end);
            if has_word_start
                && text.bonus.get(start).is_some_and(|&b| bonus_val(b) < 9)
                && let Some(index) =
                    chars.iter().zip(&text.bonus).enumerate().find_map(|(index, (&ch, &b))| {
                        (ch == first && bonus_val(b) >= 7 && index != start).then_some(index)
                    })
                && let Some(alternate_end) = forward_window_end_chars(token, chars, index)
            {
                let alternate = window_score(token, chars, &text.bonus, index, alternate_end);
                if alternate > best {
                    best = alternate;
                    start = index;
                    end = alternate_end;
                }
            }
            Some(TokenMatch { score: best, start, end })
        }
    }
}

#[inline]
pub(super) fn has_substring(
    token: &[char],
    token_bytes: Option<&[u8]>,
    token_mask: u64,
    text: &FoldedText,
) -> bool {
    if token.is_empty() {
        return true;
    }
    if text.mask & token_mask != token_mask || token.len() > text.len() {
        return false;
    }
    match &text.folded {
        FoldedChars::Ascii(bytes) => {
            if let Some(tb) = token_bytes {
                return has_substring_bytes(tb, bytes);
            }
            chars_to_ascii(token).is_some_and(|buf| has_substring_bytes(&buf, bytes))
        }
        FoldedChars::Unicode(chars) => {
            let Some((&first, tail)) = token.split_first() else {
                return true;
            };
            let limit = chars.len().saturating_sub(token.len()).saturating_add(1);
            for (start, &ch) in chars.iter().take(limit).enumerate() {
                if ch == first
                    && chars.get(start.saturating_add(1)..start.saturating_add(token.len()))
                        == Some(tail)
                {
                    return true;
                }
            }
            false
        }
    }
}

#[inline]
fn keyword_level_bytes(needle: &[u8], haystack: &[u8], bonuses: &[u8], can_start_word: bool) -> u8 {
    let Some((&first, tail)) = needle.split_first() else {
        return 3;
    };
    if !can_start_word {
        return if has_substring_bytes(needle, haystack) { 2 } else { 0 };
    }
    let limit = haystack.len().saturating_sub(needle.len()).saturating_add(1);
    let mut contiguous = false;
    let mut pos = 0usize;
    while pos < limit {
        let Some(search) = haystack.get(pos..limit) else { break };
        let Some(rel) = memchr(first, search) else { break };
        let start = pos.saturating_add(rel);
        if tail.is_empty()
            || haystack.get(start.saturating_add(1)..start.saturating_add(needle.len()))
                == Some(tail)
        {
            if bonuses.get(start).is_some_and(|&b| bonus_val(b) >= 7) {
                return 3;
            }
            contiguous = true;
        }
        pos = start.saturating_add(1);
    }
    if contiguous { 2 } else { 0 }
}

/// How well one token matches a keyword field: 3 starts a word, 2 contiguous, 0 otherwise.
#[inline]
pub(super) fn keyword_level(
    token: &[char],
    token_bytes: Option<&[u8]>,
    token_mask: u64,
    first_mask: u64,
    text: &FoldedText,
) -> u8 {
    if token.is_empty() {
        return 3;
    }
    if text.mask & token_mask != token_mask || token.len() > text.len() {
        return 0;
    }
    let can_start_word = text.word_start_mask & first_mask == first_mask;
    match &text.folded {
        FoldedChars::Ascii(bytes) => {
            if let Some(tb) = token_bytes {
                return keyword_level_bytes(tb, bytes, &text.bonus, can_start_word);
            }
            chars_to_ascii(token)
                .map_or(0, |buf| keyword_level_bytes(&buf, bytes, &text.bonus, can_start_word))
        }
        FoldedChars::Unicode(chars) => {
            let Some((&first, tail)) = token.split_first() else {
                return 3;
            };
            let limit = chars.len().saturating_sub(token.len()).saturating_add(1);
            if !can_start_word {
                for (start, &ch) in chars.iter().take(limit).enumerate() {
                    if ch == first
                        && chars.get(start.saturating_add(1)..start.saturating_add(token.len()))
                            == Some(tail)
                    {
                        return 2;
                    }
                }
                return 0;
            }
            let mut contiguous = false;
            for (start, (&ch, &b)) in chars.iter().zip(&text.bonus).take(limit).enumerate() {
                if ch == first
                    && chars.get(start.saturating_add(1)..start.saturating_add(token.len()))
                        == Some(tail)
                {
                    if bonus_val(b) >= 7 {
                        return 3;
                    }
                    contiguous = true;
                }
            }
            if contiguous { 2 } else { 0 }
        }
    }
}

#[inline]
fn token_level_bytes(needle: &[u8], haystack: &[u8], bonuses: &[u8], can_start_word: bool) -> u8 {
    let level = keyword_level_bytes(needle, haystack, bonuses, can_start_word);
    if level >= 2 || !can_start_word {
        return level;
    }
    let Some(&first) = needle.first() else {
        return 3;
    };
    let mut pos = 0usize;
    while pos < haystack.len() {
        let Some(search) = haystack.get(pos..) else { break };
        let Some(rel) = memchr(first, search) else { break };
        let start = pos.saturating_add(rel);
        if bonuses.get(start).is_some_and(|&b| bonus_val(b) >= 7)
            && forward_window_end_bytes(needle, haystack, start).is_some()
        {
            return 1;
        }
        pos = start.saturating_add(1);
    }
    0
}

/// How well one token matches one field: 3 starts a word, 2 contiguous, 1 in order from a word
/// start, 0 none.
pub(super) fn token_level(
    token: &[char],
    token_bytes: Option<&[u8]>,
    token_mask: u64,
    first_mask: u64,
    text: &FoldedText,
) -> u8 {
    if token.is_empty() {
        return 3;
    }
    if text.mask & token_mask != token_mask || token.len() > text.len() {
        return 0;
    }
    let can_start_word = text.word_start_mask & first_mask == first_mask;
    match &text.folded {
        FoldedChars::Ascii(bytes) => {
            if let Some(tb) = token_bytes {
                return token_level_bytes(tb, bytes, &text.bonus, can_start_word);
            }
            chars_to_ascii(token)
                .map_or(0, |buf| token_level_bytes(&buf, bytes, &text.bonus, can_start_word))
        }
        FoldedChars::Unicode(chars) => {
            let level = keyword_level(token, None, token_mask, first_mask, text);
            if level >= 2 || !can_start_word {
                return level;
            }
            let Some(&first) = token.first() else {
                return 3;
            };
            let from_word_start =
                chars.iter().zip(&text.bonus).enumerate().any(|(index, (&ch, &b))| {
                    bonus_val(b) >= 7
                        && ch == first
                        && forward_window_end_chars(token, chars, index).is_some()
                });
            u8::from(from_word_start)
        }
    }
}

#[inline]
pub(super) fn is_transposition_3<T: Copy + Eq>(token: &[T], word: &[T]) -> bool {
    let (Some(&t0), Some(&t1), Some(&t2)) = (token.first(), token.get(1), token.get(2)) else {
        return false;
    };
    let (Some(&w0), Some(&w1), Some(&w2)) = (word.first(), word.get(1), word.get(2)) else {
        return false;
    };
    (t0 == w1 && t1 == w0 && t2 == w2 && t0 != t1) || (t0 == w0 && t1 == w2 && t2 == w1 && t1 != t2)
}

#[inline]
fn common_prefix_len<T: Eq>(a: &[T], b: &[T]) -> usize {
    a.iter().zip(b).position(|(x, y)| x != y).unwrap_or_else(|| a.len().min(b.len()))
}

/// Whether `token` (length >= 4) is within one edit of `word`, `word[..token.len()]`, or
/// `word[..token.len() + 1]` — computed in a single common-prefix pass.
#[inline]
pub(super) fn within_one_edit_of_word<T: Copy + Eq>(token: &[T], word: &[T]) -> bool {
    let tlen = token.len();
    let wlen = word.len();
    if wlen.saturating_add(1) < tlen {
        return false;
    }
    if let (Some(&t0), Some(&t1), Some(&w0), Some(&w1)) =
        (token.first(), token.get(1), word.first(), word.get(1))
        && t0 != w0
        && t1 != w0
        && t0 != w1
        && t1 != w1
    {
        return false;
    }
    let i = common_prefix_len(token, word);
    if i == tlen {
        return true;
    }
    let i1 = i.saturating_add(1);
    let i2 = i.saturating_add(2);
    if wlen.saturating_add(1) == tlen {
        return token.get(i1..) == word.get(i..);
    }
    if token.get(i1..) == word.get(i1..tlen) {
        return true;
    }
    if i1 < tlen
        && token.get(i) == word.get(i1)
        && token.get(i1) == word.get(i)
        && token.get(i2..) == word.get(i2..tlen)
    {
        return true;
    }
    wlen > tlen && token.get(i..) == word.get(i1..tlen.saturating_add(1))
}

#[inline]
pub(super) fn near_a_word_start<T: Copy + Eq>(token: &[T], word: &[T]) -> bool {
    let tlen = token.len();
    if tlen <= 1 {
        return true;
    }
    let wlen = word.len();
    if wlen.saturating_add(1) < tlen {
        return false;
    }
    if let (Some(&t0), Some(&t1), Some(&w0), Some(&w1)) =
        (token.first(), token.get(1), word.first(), word.get(1))
        && t0 != w0
        && t1 != w0
        && t0 != w1
        && t1 != w1
    {
        return false;
    }
    let i = common_prefix_len(token, word);
    if i == tlen {
        return true;
    }
    let i1 = i.saturating_add(1);
    let i2 = i.saturating_add(2);
    if token.get(i1..) == word.get(i..tlen.saturating_sub(1)) {
        return true;
    }
    if wlen < tlen {
        return false;
    }
    if token.get(i1..) == word.get(i1..tlen) {
        return true;
    }
    if i1 < tlen
        && token.get(i) == word.get(i1)
        && token.get(i1) == word.get(i)
        && token.get(i2..) == word.get(i2..tlen)
    {
        return true;
    }
    wlen > tlen && token.get(i..) == word.get(i1..tlen.saturating_add(1))
}

#[inline]
fn ends_with_bytes(word: &[u8], suffix: &[u8]) -> bool {
    word.len().saturating_sub(suffix.len()) >= MINIMUM_STEM && word.ends_with(suffix)
}

#[inline]
pub(super) fn stem_bytes(mut word: &[u8]) -> &[u8] {
    if ends_with_bytes(word, b"es") && !ends_with_bytes(word, b"ses") {
        word = word.get(..word.len().saturating_sub(2)).unwrap_or(word);
    } else if ends_with_bytes(word, b"s") && !ends_with_bytes(word, b"ss") {
        word = word.get(..word.len().saturating_sub(1)).unwrap_or(word);
    }
    for suffix in [b"ing".as_slice(), b"ion", b"ed", b"er", b"e"] {
        if ends_with_bytes(word, suffix) {
            return word.get(..word.len().saturating_sub(suffix.len())).unwrap_or(word);
        }
    }
    word
}

fn ends_with_chars(word: &[char], suffix: &str) -> bool {
    word.len().saturating_sub(suffix.len()) >= MINIMUM_STEM
        && word.iter().rev().copied().take(suffix.len()).eq(suffix.chars().rev())
}

pub(super) fn stem_chars(mut word: &[char]) -> &[char] {
    if ends_with_chars(word, "es") && !ends_with_chars(word, "ses") {
        word = word.get(..word.len().saturating_sub(2)).unwrap_or(word);
    } else if ends_with_chars(word, "s") && !ends_with_chars(word, "ss") {
        word = word.get(..word.len().saturating_sub(1)).unwrap_or(word);
    }
    for suffix in ["ing", "ion", "ed", "er", "e"] {
        if ends_with_chars(word, suffix) {
            return word.get(..word.len().saturating_sub(suffix.len())).unwrap_or(word);
        }
    }
    word
}

#[inline]
pub(super) fn push_matched_positions<T: Copy + Eq>(
    haystack: &[T],
    token: &[T],
    found: TokenMatch,
    positions: &mut SmallVec<[usize; 32]>,
) {
    let mut matched = 0usize;
    if let Some(window) = haystack.get(found.start..=found.end) {
        for (offset, &ch) in window.iter().enumerate() {
            let Some(&want) = token.get(matched) else { break };
            if ch == want {
                positions.push(found.start.saturating_add(offset));
                matched = matched.saturating_add(1);
            }
        }
    }
}
