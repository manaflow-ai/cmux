//! Text folding, character classes, prepared fields and queries.
//!
//! Every rule here matches the TypeScript ranker this crate replaced
//! scalar for scalar, including the
//! JavaScript white space set and `String.prototype.trim`, so a query ranks
//! the same on every host.

use memchr::{memchr, memrchr};
use smallvec::SmallVec;
use unicode_general_category::{GeneralCategory, get_general_category};
use unicode_normalization::UnicodeNormalization;

/// Bit 7 of a `FoldedText::bonus` byte marks a delimiter scalar from the original text.
/// Word-start bonuses are at most 10 and live in bits 0..7 (`BONUS_MASK`).
pub(crate) const DELIMITER_FLAG: u8 = 0x80;
pub(crate) const BONUS_MASK: u8 = 0x7f;

/// The shortest stem a word is cut to (used by `tier` and precomputed in `Query`).
pub(crate) const MINIMUM_STEM: usize = 3;
/// The most letters `tier::stem` cuts from a word: a plural `es` and then `ing`.
pub(crate) const LONGEST_INFLECTION: usize = 5;

/// The class of one scalar, for word boundaries.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum CharClass {
    Lower,
    Upper,
    Digit,
    Delimiter,
    Ideograph,
    Other,
}

#[inline]
fn is_ascii_js_space(byte: u8) -> bool {
    matches!(byte, b' ' | b'\t' | b'\n' | b'\r' | 0x0b | 0x0c)
}

/// JavaScript's `\s` (and the set `trim` removes): white space plus line terminators.
pub(crate) fn is_js_space(c: char) -> bool {
    if c.is_ascii() {
        return is_ascii_js_space(c as u8);
    }
    matches!(
        c,
        '\u{a0}' | '\u{1680}' | '\u{2000}'
            ..='\u{200a}'
                | '\u{2028}'
                | '\u{2029}'
                | '\u{202f}'
                | '\u{205f}'
                | '\u{3000}'
                | '\u{feff}'
    )
}

/// `String.prototype.trim`.
pub(crate) fn js_trim(text: &str) -> &str {
    text.trim_matches(is_js_space)
}

/// `String.prototype.trimEnd`.
pub(crate) fn js_trim_end(text: &str) -> &str {
    text.trim_end_matches(is_js_space)
}

/// `text.trim().split(/\s+/u).filter(Boolean)`.
pub(crate) fn js_words(text: &str) -> impl Iterator<Item = &str> {
    text.split(is_js_space).filter(|word| !word.is_empty())
}

/// White space collapsed to one space, trimmed, lowercased.
pub(crate) fn collapsed_lower(text: &str) -> String {
    if text.is_ascii() {
        let mut out = String::with_capacity(text.len());
        let mut first = true;
        for word in text.split(|c: char| is_ascii_js_space(c as u8)).filter(|word| !word.is_empty())
        {
            if !first {
                out.push(' ');
            }
            first = false;
            for byte in word.bytes() {
                out.push(byte.to_ascii_lowercase() as char);
            }
        }
        return out;
    }
    js_words(text).collect::<Vec<_>>().join(" ").to_lowercase()
}

/// A scalar of general category Lu (`/\p{Lu}/u`).
pub(crate) fn is_lu(c: char) -> bool {
    get_general_category(c) == GeneralCategory::UppercaseLetter
}

fn is_ll(c: char) -> bool {
    get_general_category(c) == GeneralCategory::LowercaseLetter
}

/// One scalar folded for matching: compatibility-decomposed, lowercased, accents removed, the
/// first scalar left (the scalar itself when nothing is left).
pub(crate) fn fold_scalar(c: char) -> char {
    if c.is_ascii() {
        return c.to_ascii_lowercase();
    }
    let decomposed: String = std::iter::once(c).nfkd().collect();
    decomposed
        .to_lowercase()
        .chars()
        .find(|scalar| !('\u{300}'..='\u{36f}').contains(scalar))
        .unwrap_or(c)
}

#[inline]
fn ascii_char_class(byte: u8) -> CharClass {
    match byte {
        b'a'..=b'z' => CharClass::Lower,
        b'A'..=b'Z' => CharClass::Upper,
        b'0'..=b'9' => CharClass::Digit,
        b'-' | b'_' | b'.' | b'/' | b':' | b',' | b'(' | b')' | b'[' | b']' | b'<' | b'>'
        | b' ' | b'\t' | b'\n' | b'\r' | 0x0b | 0x0c => CharClass::Delimiter,
        _ => CharClass::Other,
    }
}

pub(crate) fn char_class(c: char) -> CharClass {
    if c.is_ascii() {
        return ascii_char_class(c as u8);
    }
    if matches!(c, '…' | '、' | '。' | '（' | '）') || is_js_space(c) {
        return CharClass::Delimiter;
    }
    let value = c as u32;
    if (0x3040..=0x30ff).contains(&value)
        || (0x3400..=0x9fff).contains(&value)
        || (0xac00..=0xd7af).contains(&value)
    {
        return CharClass::Ideograph;
    }
    if is_lu(c) {
        return CharClass::Upper;
    }
    if is_ll(c) {
        return CharClass::Lower;
    }
    CharClass::Other
}

const BYTE_MASK_BITS: [u64; 256] = [
    0x0000001000000000,
    0x0000002000000000,
    0x0000004000000000,
    0x0000008000000000,
    0x0000010000000000,
    0x0000020000000000,
    0x0000040000000000,
    0x0000080000000000,
    0x0000100000000000,
    0x0000200000000000,
    0x0000400000000000,
    0x0000800000000000,
    0x0001000000000000,
    0x0002000000000000,
    0x0004000000000000,
    0x0008000000000000,
    0x0010000000000000,
    0x0020000000000000,
    0x0040000000000000,
    0x0080000000000000,
    0x0100000000000000,
    0x0200000000000000,
    0x0400000000000000,
    0x0800000000000000,
    0x1000000000000000,
    0x2000000000000000,
    0x4000000000000000,
    0x8000000000000000,
    0x0000001000000000,
    0x0000002000000000,
    0x0000004000000000,
    0x0000008000000000,
    0x0000000000000000,
    0x0000020000000000,
    0x0000040000000000,
    0x0000080000000000,
    0x0000100000000000,
    0x0000200000000000,
    0x0000400000000000,
    0x0000800000000000,
    0x0001000000000000,
    0x0002000000000000,
    0x0004000000000000,
    0x0008000000000000,
    0x0010000000000000,
    0x0020000000000000,
    0x0040000000000000,
    0x0080000000000000,
    0x0000000004000000,
    0x0000000008000000,
    0x0000000010000000,
    0x0000000020000000,
    0x0000000040000000,
    0x0000000080000000,
    0x0000000100000000,
    0x0000000200000000,
    0x0000000400000000,
    0x0000000800000000,
    0x0000004000000000,
    0x0000008000000000,
    0x0000010000000000,
    0x0000020000000000,
    0x0000040000000000,
    0x0000080000000000,
    0x0000100000000000,
    0x0000200000000000,
    0x0000400000000000,
    0x0000800000000000,
    0x0001000000000000,
    0x0002000000000000,
    0x0004000000000000,
    0x0008000000000000,
    0x0010000000000000,
    0x0020000000000000,
    0x0040000000000000,
    0x0080000000000000,
    0x0100000000000000,
    0x0200000000000000,
    0x0400000000000000,
    0x0800000000000000,
    0x1000000000000000,
    0x2000000000000000,
    0x4000000000000000,
    0x8000000000000000,
    0x0000001000000000,
    0x0000002000000000,
    0x0000004000000000,
    0x0000008000000000,
    0x0000010000000000,
    0x0000020000000000,
    0x0000040000000000,
    0x0000080000000000,
    0x0000100000000000,
    0x0000200000000000,
    0x0000400000000000,
    0x0000800000000000,
    0x0001000000000000,
    0x0000000000000001,
    0x0000000000000002,
    0x0000000000000004,
    0x0000000000000008,
    0x0000000000000010,
    0x0000000000000020,
    0x0000000000000040,
    0x0000000000000080,
    0x0000000000000100,
    0x0000000000000200,
    0x0000000000000400,
    0x0000000000000800,
    0x0000000000001000,
    0x0000000000002000,
    0x0000000000004000,
    0x0000000000008000,
    0x0000000000010000,
    0x0000000000020000,
    0x0000000000040000,
    0x0000000000080000,
    0x0000000000100000,
    0x0000000000200000,
    0x0000000000400000,
    0x0000000000800000,
    0x0000000001000000,
    0x0000000002000000,
    0x0000800000000000,
    0x0001000000000000,
    0x0002000000000000,
    0x0004000000000000,
    0x0008000000000000,
    0x0010000000000000,
    0x0020000000000000,
    0x0040000000000000,
    0x0080000000000000,
    0x0100000000000000,
    0x0200000000000000,
    0x0400000000000000,
    0x0800000000000000,
    0x1000000000000000,
    0x2000000000000000,
    0x4000000000000000,
    0x8000000000000000,
    0x0000001000000000,
    0x0000002000000000,
    0x0000004000000000,
    0x0000008000000000,
    0x0000010000000000,
    0x0000020000000000,
    0x0000040000000000,
    0x0000080000000000,
    0x0000100000000000,
    0x0000200000000000,
    0x0000400000000000,
    0x0000800000000000,
    0x0001000000000000,
    0x0002000000000000,
    0x0004000000000000,
    0x0008000000000000,
    0x0010000000000000,
    0x0020000000000000,
    0x0040000000000000,
    0x0080000000000000,
    0x0100000000000000,
    0x0200000000000000,
    0x0400000000000000,
    0x0800000000000000,
    0x1000000000000000,
    0x2000000000000000,
    0x4000000000000000,
    0x8000000000000000,
    0x0000001000000000,
    0x0000002000000000,
    0x0000004000000000,
    0x0000008000000000,
    0x0000010000000000,
    0x0000020000000000,
    0x0000040000000000,
    0x0000080000000000,
    0x0000100000000000,
    0x0000200000000000,
    0x0000400000000000,
    0x0000800000000000,
    0x0001000000000000,
    0x0002000000000000,
    0x0004000000000000,
    0x0008000000000000,
    0x0010000000000000,
    0x0020000000000000,
    0x0040000000000000,
    0x0080000000000000,
    0x0100000000000000,
    0x0200000000000000,
    0x0400000000000000,
    0x0800000000000000,
    0x1000000000000000,
    0x2000000000000000,
    0x4000000000000000,
    0x8000000000000000,
    0x0000001000000000,
    0x0000002000000000,
    0x0000004000000000,
    0x0000008000000000,
    0x0000010000000000,
    0x0000020000000000,
    0x0000040000000000,
    0x0000080000000000,
    0x0000100000000000,
    0x0000200000000000,
    0x0000400000000000,
    0x0000800000000000,
    0x0001000000000000,
    0x0002000000000000,
    0x0004000000000000,
    0x0008000000000000,
    0x0010000000000000,
    0x0020000000000000,
    0x0040000000000000,
    0x0080000000000000,
    0x0100000000000000,
    0x0200000000000000,
    0x0400000000000000,
    0x0800000000000000,
    0x1000000000000000,
    0x2000000000000000,
    0x4000000000000000,
    0x8000000000000000,
    0x0000001000000000,
    0x0000002000000000,
    0x0000004000000000,
    0x0000008000000000,
    0x0000010000000000,
    0x0000020000000000,
    0x0000040000000000,
    0x0000080000000000,
    0x0000100000000000,
    0x0000200000000000,
    0x0000400000000000,
    0x0000800000000000,
    0x0001000000000000,
    0x0002000000000000,
    0x0004000000000000,
    0x0008000000000000,
    0x0010000000000000,
    0x0020000000000000,
    0x0040000000000000,
    0x0080000000000000,
    0x0100000000000000,
    0x0200000000000000,
    0x0400000000000000,
    0x0800000000000000,
    0x1000000000000000,
    0x2000000000000000,
    0x4000000000000000,
    0x8000000000000000,
    0x0000001000000000,
    0x0000002000000000,
    0x0000004000000000,
    0x0000008000000000,
];

#[inline]
pub(crate) fn mask_bit(folded: char) -> u64 {
    let value = folded as u32;
    match value {
        0x61..=0x7a => 1u64 << value.saturating_sub(0x61),
        0x30..=0x39 => 1u64 << 26u32.saturating_add(value.saturating_sub(0x30)),
        0x20 => 0,
        _ => 1u64 << 36u32.saturating_add(value % 28),
    }
}

#[inline]
pub(crate) fn mask_bit_byte(byte: u8) -> u64 {
    BYTE_MASK_BITS.get(usize::from(byte)).copied().unwrap_or(0)
}

pub(crate) fn mask_of(scalars: &[char]) -> u64 {
    scalars.iter().fold(0, |mask, &scalar| mask | mask_bit(scalar))
}

#[inline]
fn boundary_bonus(previous: CharClass, current: CharClass, first: bool) -> u8 {
    use CharClass::*;
    match (previous, current) {
        (_, Delimiter) => 0,
        (_, Ideograph) => {
            if first {
                10
            } else {
                3
            }
        }
        _ if first => 10,
        (Delimiter, _) => 9,
        (Lower, Upper) => 7,
        (Ideograph, _) => 9,
        (Lower | Upper, Digit) => 4,
        (Digit, Lower | Upper) => 4,
        _ => 0,
    }
}

#[inline]
pub(crate) fn bonus_val(raw: u8) -> u8 {
    raw & BONUS_MASK
}

/// Compact folded text buffer: 1 byte/char (`Ascii`) for the 99% ASCII common case so large
/// catalogs stay 4x denser in L1/L2 cache and use SIMD `memchr` scans; `Unicode` for non-ASCII.
pub(crate) enum FoldedChars {
    Ascii(Vec<u8>),
    Unicode(Vec<char>),
}

impl FoldedChars {
    #[inline]
    pub(crate) fn len(&self) -> usize {
        match self {
            Self::Ascii(bytes) => bytes.len(),
            Self::Unicode(chars) => chars.len(),
        }
    }
}

/// A field's text, folded once with its word-start bonuses and delimiter-separated word spans.
pub(crate) struct FoldedText {
    pub folded: FoldedChars,
    /// Word-start bonuses (at most 10) in bits 0..7; bit 7 (`DELIMITER_FLAG`) marks a delimiter
    /// scalar. One byte each, so a large catalog stays in cache.
    pub bonus: Vec<u8>,
    pub initials: FoldedChars,
    pub mask: u64,
    /// Bitmask of scalars in `initials`.
    pub initials_mask: u64,
    /// Bitmask of scalars at positions with bonus >= 7.
    pub word_start_mask: u64,
    /// Delimiter-separated word spans `(start, end)` into `folded`.
    pub word_spans: SmallVec<[(u32, u32); 4]>,
}

impl FoldedText {
    pub(crate) fn new(original_str: &str) -> Self {
        if original_str.is_ascii() {
            let bytes = original_str.as_bytes();
            let mut folded = Vec::with_capacity(bytes.len());
            let mut bonus = Vec::with_capacity(bytes.len());
            let mut initials = Vec::new();
            let mut word_spans: SmallVec<[(u32, u32); 4]> = SmallVec::new();
            let mut mask = 0u64;
            let mut initials_mask = 0u64;
            let mut word_start_mask = 0u64;
            let mut previous = CharClass::Delimiter;
            let mut word_start: Option<usize> = None;
            for (index, &byte) in bytes.iter().enumerate() {
                let folded_byte = byte.to_ascii_lowercase();
                let current = ascii_char_class(byte);
                let b = boundary_bonus(previous, current, index == 0);
                let bit = mask_bit_byte(folded_byte);
                folded.push(folded_byte);
                mask |= bit;
                if current == CharClass::Delimiter {
                    bonus.push(DELIMITER_FLAG);
                    if let Some(start) = word_start.take()
                        && let (Ok(s), Ok(e)) = (u32::try_from(start), u32::try_from(index))
                    {
                        word_spans.push((s, e));
                    }
                } else {
                    bonus.push(b);
                    if word_start.is_none() {
                        word_start = Some(index);
                    }
                    if b >= 7 {
                        word_start_mask |= bit;
                        initials_mask |= bit;
                        initials.push(folded_byte);
                    }
                }
                previous = current;
            }
            if let Some(start) = word_start
                && let (Ok(s), Ok(e)) = (u32::try_from(start), u32::try_from(bytes.len()))
            {
                word_spans.push((s, e));
            }
            return Self {
                folded: FoldedChars::Ascii(folded),
                bonus,
                initials: FoldedChars::Ascii(initials),
                mask,
                initials_mask,
                word_start_mask,
                word_spans,
            };
        }
        let mut folded = Vec::with_capacity(original_str.len());
        let mut bonus = Vec::with_capacity(original_str.len());
        let mut initials = Vec::new();
        let mut word_spans: SmallVec<[(u32, u32); 4]> = SmallVec::new();
        let mut mask = 0u64;
        let mut initials_mask = 0u64;
        let mut word_start_mask = 0u64;
        let mut previous = CharClass::Delimiter;
        let mut word_start: Option<usize> = None;
        for (index, scalar) in original_str.chars().enumerate() {
            let folded_scalar = fold_scalar(scalar);
            let current = char_class(scalar);
            let b = boundary_bonus(previous, current, index == 0);
            let bit = mask_bit(folded_scalar);
            folded.push(folded_scalar);
            mask |= bit;
            if current == CharClass::Delimiter {
                bonus.push(DELIMITER_FLAG);
                if let Some(start) = word_start.take()
                    && let (Ok(s), Ok(e)) = (u32::try_from(start), u32::try_from(index))
                {
                    word_spans.push((s, e));
                }
            } else {
                bonus.push(b);
                if word_start.is_none() {
                    word_start = Some(index);
                }
                if b >= 7 {
                    word_start_mask |= bit;
                    if current != CharClass::Ideograph {
                        initials_mask |= bit;
                        initials.push(folded_scalar);
                    }
                }
            }
            previous = current;
        }
        if let Some(start) = word_start
            && let (Ok(s), Ok(e)) = (u32::try_from(start), u32::try_from(folded.len()))
        {
            word_spans.push((s, e));
        }
        Self {
            folded: FoldedChars::Unicode(folded),
            bonus,
            initials: FoldedChars::Unicode(initials),
            mask,
            initials_mask,
            word_start_mask,
            word_spans,
        }
    }

    #[inline]
    pub(crate) fn len(&self) -> usize {
        self.folded.len()
    }

    #[inline]
    pub(crate) fn initials_len(&self) -> usize {
        self.initials.len()
    }

    #[inline]
    pub(crate) fn initials_has_prefix(&self, query: &Query) -> bool {
        match (&self.initials, query.ascii.as_deref()) {
            (FoldedChars::Ascii(init), Some(aq)) => init.starts_with(&aq.joined),
            (FoldedChars::Ascii(init), None) => {
                init.len() >= query.joined.len()
                    && init.iter().zip(&query.joined).all(|(&b, &c)| char::from(b) == c)
            }
            (FoldedChars::Unicode(init), _) => init.starts_with(&query.joined),
        }
    }

    #[inline]
    pub(crate) fn initials_contains_byte(&self, byte: u8) -> bool {
        match &self.initials {
            FoldedChars::Ascii(init) => memchr(byte, init).is_some(),
            FoldedChars::Unicode(init) => init.contains(&char::from(byte)),
        }
    }

    #[inline]
    pub(crate) fn initials_contains_char(&self, ch: char) -> bool {
        match &self.initials {
            FoldedChars::Ascii(init) => u8::try_from(ch as u32)
                .ok()
                .filter(|b| b.is_ascii())
                .is_some_and(|b| memchr(b, init).is_some()),
            FoldedChars::Unicode(init) => init.contains(&ch),
        }
    }

    #[inline]
    pub(crate) fn has_phrase_prefix(&self, query: &Query) -> bool {
        match (&self.folded, query.ascii.as_deref()) {
            (FoldedChars::Ascii(bytes), Some(aq)) => bytes.starts_with(&aq.phrase),
            (FoldedChars::Ascii(bytes), None) => {
                bytes.len() >= query.phrase.len()
                    && bytes.iter().zip(&query.phrase).all(|(&b, &c)| char::from(b) == c)
            }
            (FoldedChars::Unicode(chars), _) => chars.starts_with(&query.phrase),
        }
    }

    /// The folded Unicode words, split at delimiters (used on the Unicode path).
    pub(crate) fn unicode_words<'a>(
        &'a self,
        chars: &'a [char],
    ) -> impl Iterator<Item = &'a [char]> + 'a {
        self.word_spans.iter().filter_map(|&(start, end)| chars.get(start as usize..end as usize))
    }

    /// The folded ASCII words, split at delimiters (used on the ASCII fast path).
    pub(crate) fn ascii_words<'a>(
        &'a self,
        bytes: &'a [u8],
    ) -> impl Iterator<Item = &'a [u8]> + 'a {
        self.word_spans.iter().filter_map(|&(start, end)| bytes.get(start as usize..end as usize))
    }
}

/// SIMD `memchr`-accelerated byte search helpers for the ASCII `FoldedText` fast path.
#[inline]
pub(crate) fn has_substring_bytes(needle: &[u8], haystack: &[u8]) -> bool {
    let Some((&first, tail)) = needle.split_first() else {
        return true;
    };
    if needle.len() > haystack.len() {
        return false;
    }
    if tail.is_empty() {
        return memchr(first, haystack).is_some();
    }
    let limit = haystack.len().saturating_sub(needle.len()).saturating_add(1);
    let mut pos = 0usize;
    while pos < limit {
        let Some(search) = haystack.get(pos..limit) else {
            break;
        };
        let Some(rel) = memchr(first, search) else {
            return false;
        };
        let start = pos.saturating_add(rel);
        let next = start.saturating_add(1);
        if haystack.get(next..start.saturating_add(needle.len())) == Some(tail) {
            return true;
        }
        pos = next;
    }
    false
}

#[inline]
pub(crate) fn substring_start_bytes(
    needle: &[u8],
    haystack: &[u8],
    bonuses: &[u8],
    require_boundary: bool,
) -> Option<usize> {
    let (&first, tail) = needle.split_first()?;
    if needle.len() > haystack.len() {
        return None;
    }
    let limit = haystack.len().saturating_sub(needle.len()).saturating_add(1);
    let mut pos = 0usize;
    while pos < limit {
        let search = haystack.get(pos..limit)?;
        let rel = memchr(first, search)?;
        let start = pos.saturating_add(rel);
        let next = start.saturating_add(1);
        if (!require_boundary || bonuses.get(start).is_some_and(|&b| bonus_val(b) >= 7))
            && (tail.is_empty()
                || haystack.get(next..start.saturating_add(needle.len())) == Some(tail))
        {
            return Some(start);
        }
        pos = next;
    }
    None
}

#[inline]
pub(crate) fn forward_window_end_bytes(
    token: &[u8],
    haystack: &[u8],
    start: usize,
) -> Option<usize> {
    let mut pos = start;
    for &want in token {
        let rel = memchr(want, haystack.get(pos..)?)?;
        pos = pos.saturating_add(rel).saturating_add(1);
    }
    pos.checked_sub(1)
}

#[inline]
pub(crate) fn reverse_window_start_bytes(token: &[u8], haystack: &[u8], end: usize) -> usize {
    let mut bound = end.saturating_add(1);
    let mut start = end;
    for &want in token.iter().rev() {
        let Some(prefix) = haystack.get(..bound) else {
            break;
        };
        let Some(found) = memrchr(want, prefix) else {
            break;
        };
        start = found;
        bound = found;
    }
    start
}

/// Precomputed character bitmasks for one query token, packed into a single slice so `Query`
/// stays compact (avoiding bloating `Highlight` / `QueryRef` enum sizes).
#[derive(Clone, Copy, Default)]
pub(crate) struct TokenMasks {
    pub mask: u64,
    pub head: u64,
    pub first: u64,
    pub stem: u64,
}

/// Compact ASCII-byte copy of a query whose folded tokens are all ASCII, boxed (8 bytes inside
/// `Query`) so the 99% ASCII hot path avoids `char` (4-byte) scans and uses SIMD `memchr`.
pub(crate) struct AsciiQuery {
    pub phrase: Vec<u8>,
    pub joined: Vec<u8>,
    token_spans: SmallVec<[(u32, u32); 4]>,
}

impl AsciiQuery {
    #[inline]
    pub(crate) fn token(&self, idx: usize) -> Option<&[u8]> {
        let &(start, end) = self.token_spans.get(idx)?;
        self.phrase.get(start as usize..end as usize)
    }
}

/// A typed query, folded per token.
pub(crate) struct Query {
    pub raw: String,
    pub tokens: Vec<Vec<char>>,
    pub token_masks: Vec<TokenMasks>,
    pub mask: u64,
    pub joined: Vec<char>,
    pub phrase: Vec<char>,
    /// [`whole_key`] of the raw query, for whole-title comparisons.
    pub whole: String,
    /// Present when every folded token is pure ASCII.
    pub ascii: Option<Box<AsciiQuery>>,
}

impl Query {
    pub(crate) fn new(raw: &str) -> Self {
        if raw.is_ascii() {
            let mut tokens: Vec<Vec<char>> = Vec::new();
            let mut joined = Vec::with_capacity(raw.len());
            let mut phrase = Vec::with_capacity(raw.len());
            let mut ascii_joined = Vec::with_capacity(raw.len());
            let mut ascii_phrase = Vec::with_capacity(raw.len());
            let mut token_spans: SmallVec<[(u32, u32); 4]> = SmallVec::new();
            for word in raw.split(|c: char| is_ascii_js_space(c as u8)).filter(|w| !w.is_empty()) {
                if !phrase.is_empty() {
                    phrase.push(' ');
                    ascii_phrase.push(b' ');
                }
                let start = ascii_phrase.len();
                let mut token = Vec::with_capacity(word.len());
                for byte in word.bytes() {
                    let lb = byte.to_ascii_lowercase();
                    let scalar = lb as char;
                    token.push(scalar);
                    joined.push(scalar);
                    phrase.push(scalar);
                    ascii_joined.push(lb);
                    ascii_phrase.push(lb);
                }
                if let (Ok(s), Ok(e)) = (u32::try_from(start), u32::try_from(ascii_phrase.len())) {
                    token_spans.push((s, e));
                }
                tokens.push(token);
            }
            let ascii = Some(Box::new(AsciiQuery {
                phrase: ascii_phrase,
                joined: ascii_joined,
                token_spans,
            }));
            return Self::finish(raw.to_owned(), tokens, joined, phrase, ascii);
        }
        let words: Vec<&str> = js_words(raw).collect();
        let tokens: Vec<Vec<char>> =
            words.iter().map(|word| word.chars().map(fold_scalar).collect()).collect();
        let joined = tokens.concat();
        let phrase: Vec<char> = words.join(" ").chars().map(fold_scalar).collect();
        let ascii = build_ascii_from_tokens(&tokens);
        Self::finish(raw.to_owned(), tokens, joined, phrase, ascii)
    }

    /// Builds a query directly from already-folded ASCII token byte slices (typo/stem corrections).
    pub(crate) fn from_folded_ascii(slices: &[&[u8]]) -> Self {
        let total_bytes: usize = slices.iter().map(|s| s.len()).sum();
        let space_count = slices.len().saturating_sub(1);
        let all_valid = slices
            .iter()
            .all(|s| !s.is_empty() && s.iter().all(|&b| b.is_ascii() && !is_ascii_js_space(b)));
        if !all_valid {
            let mut raw = String::with_capacity(total_bytes.saturating_add(space_count));
            for (index, slice) in slices.iter().enumerate() {
                if index > 0 {
                    raw.push(' ');
                }
                for &b in *slice {
                    raw.push(char::from(b));
                }
            }
            return Self::new(&raw);
        }
        let phrase_cap = total_bytes.saturating_add(space_count);
        let mut raw = String::with_capacity(phrase_cap);
        let mut tokens = Vec::with_capacity(slices.len());
        let mut joined = Vec::with_capacity(total_bytes);
        let mut phrase = Vec::with_capacity(phrase_cap);
        let mut ascii_joined = Vec::with_capacity(total_bytes);
        let mut ascii_phrase = Vec::with_capacity(phrase_cap);
        let mut token_spans: SmallVec<[(u32, u32); 4]> = SmallVec::new();
        for (index, slice) in slices.iter().enumerate() {
            if index > 0 {
                raw.push(' ');
                phrase.push(' ');
                ascii_phrase.push(b' ');
            }
            let start = ascii_phrase.len();
            let mut token = Vec::with_capacity(slice.len());
            for &b in *slice {
                let lb = b.to_ascii_lowercase();
                let c = lb as char;
                raw.push(c);
                token.push(c);
                joined.push(c);
                phrase.push(c);
                ascii_joined.push(lb);
                ascii_phrase.push(lb);
            }
            if let (Ok(s), Ok(e)) = (u32::try_from(start), u32::try_from(ascii_phrase.len())) {
                token_spans.push((s, e));
            }
            tokens.push(token);
        }
        let ascii =
            Some(Box::new(AsciiQuery { phrase: ascii_phrase, joined: ascii_joined, token_spans }));
        Self::finish(raw, tokens, joined, phrase, ascii)
    }

    /// Builds a query directly from already-folded Unicode token slices (typo/stem corrections).
    pub(crate) fn from_folded_tokens(slices: &[&[char]]) -> Self {
        let total_chars: usize = slices.iter().map(|s| s.len()).sum();
        let space_count = slices.len().saturating_sub(1);
        let mut raw = String::with_capacity(total_chars.saturating_add(space_count));
        for (index, slice) in slices.iter().enumerate() {
            if index > 0 {
                raw.push(' ');
            }
            for &c in *slice {
                raw.push(c);
            }
        }
        Self::new(&raw)
    }

    fn finish(
        raw: String,
        tokens: Vec<Vec<char>>,
        joined: Vec<char>,
        phrase: Vec<char>,
        ascii: Option<Box<AsciiQuery>>,
    ) -> Self {
        let mut token_masks = Vec::with_capacity(tokens.len());
        let mut mask = 0u64;
        for token in &tokens {
            let token_mask = mask_of(token);
            mask |= token_mask;
            let stem =
                token.get(..token.len().saturating_sub(LONGEST_INFLECTION)).unwrap_or_default();
            token_masks.push(TokenMasks {
                mask: token_mask,
                head: mask_of(token.get(..MINIMUM_STEM).unwrap_or(token)),
                first: token.first().map_or(0, |&c| mask_bit(c)),
                stem: mask_of(stem),
            });
        }
        let whole = whole_key(&raw);
        Self { raw, tokens, token_masks, mask, joined, phrase, whole, ascii }
    }

    pub(crate) fn is_empty(&self) -> bool {
        self.tokens.is_empty()
    }
}

fn build_ascii_from_tokens(tokens: &[Vec<char>]) -> Option<Box<AsciiQuery>> {
    if !tokens.iter().all(|t| t.iter().all(char::is_ascii)) {
        return None;
    }
    let total: usize = tokens.iter().map(Vec::len).sum();
    let spaces = tokens.len().saturating_sub(1);
    let mut phrase = Vec::with_capacity(total.saturating_add(spaces));
    let mut joined = Vec::with_capacity(total);
    let mut token_spans: SmallVec<[(u32, u32); 4]> = SmallVec::new();
    for (idx, token) in tokens.iter().enumerate() {
        if idx > 0 {
            phrase.push(b' ');
        }
        let start = phrase.len();
        for &c in token {
            let b = c as u8;
            phrase.push(b);
            joined.push(b);
        }
        if let (Ok(s), Ok(e)) = (u32::try_from(start), u32::try_from(phrase.len())) {
            token_spans.push((s, e));
        }
    }
    Some(Box::new(AsciiQuery { phrase, joined, token_spans }))
}

pub(crate) fn has_prefix(value: &[char], prefix: &[char]) -> bool {
    value.starts_with(prefix)
}

/// The text a whole-title comparison reads: trimmed, without a trailing ellipsis, lowercased.
pub(crate) fn whole_key(text: &str) -> String {
    let trimmed = js_trim(text);
    let cut =
        trimmed.strip_suffix('\u{2026}').or_else(|| trimmed.strip_suffix("...")).unwrap_or(trimmed);
    let cut = js_trim(cut);
    if cut.is_ascii() { cut.to_ascii_lowercase() } else { cut.to_lowercase() }
}

/// `a < b` for JavaScript strings: UTF-16 code unit order.
pub(crate) fn js_string_cmp(a: &str, b: &str) -> std::cmp::Ordering {
    if a.is_ascii() && b.is_ascii() {
        return a.as_bytes().cmp(b.as_bytes());
    }
    a.encode_utf16().cmp(b.encode_utf16())
}
