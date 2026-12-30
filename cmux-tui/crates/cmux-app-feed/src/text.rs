//! What a person sees of agent text: secrets scrubbed (`FeedSecretScrubber`), bidi and zero-width
//! controls shown (`AcpmuxPermissionPrompt.visible`), and cuts that count grapheme clusters as
//! Swift's `String.count` and `prefix` do.

use crate::scrub_ascii;
use regex::{Captures, NoExpand, Regex, RegexSet, Replacer};
use std::borrow::Cow;
use std::sync::LazyLock;
use unicode_segmentation::UnicodeSegmentation;

/// What a scrubbed secret becomes.
pub const MARKER: &str = "[redacted]";

/// How many characters of unbounded program output [`scrub_prefix`] reads.
pub const WINDOW: usize = 16 * 1024;

const HIGH_BITS: u64 = 0x8080_8080_8080_8080;
const LO_BYTES: u64 = 0x0101_0101_0101_0101;

const WHOLE: &[&str] = &[
    r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?(-----END [A-Z0-9 ]*PRIVATE KEY-----|$)",
    r"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}",
    r"\b(sk|pk|rk)-[A-Za-z0-9_-]{16,}",
    r"\b(ghp|gho|ghs|ghu|ghr)_[A-Za-z0-9]{20,}",
    r"\bgithub_pat_[A-Za-z0-9_]{20,}",
    r"\bglpat-[A-Za-z0-9_-]{16,}",
    r"\bxox[abposr]-[A-Za-z0-9-]{10,}",
    r"\b(AKIA|ASIA)[0-9A-Z]{16}\b",
    r"\bAIza[0-9A-Za-z_-]{30,}",
    r"\bnpm_[A-Za-z0-9]{30,}",
    r"(?i)\b[a-z][a-z0-9+.-]*://[^\s/:@]+:[^\s/@]+@",
];

const BEARER: &str = r#"(?i)(\b(?:bearer|basic)\s+)([^\s"',;]{4,})"#;
const VALUED: &str = r#"(?i)(\b[a-z0-9_.-]*(?:api[_-]?key|token|secret|passw(?:or)?d|pwd|credential|auth(?:orization)?)[a-z0-9_.-]*["']?\s*[:=]\s*["']?)([^\s"',;]{4,})"#;

/// Unicode-aware 1-to-1 triggers for non-ASCII inputs (handles Kelvin sign `K` and Long S `ſ`).
const UNICODE_TRIGGERS: &[&str] = &[
    r"-----BEGIN ",
    r"eyJ",
    r"(?:sk|pk|rk)-",
    r"gh[posur]_",
    r"github_pat_",
    r"glpat-",
    r"xox",
    r"A[KS]IA",
    r"AIza",
    r"npm_",
    r"://",
    r"(?i)(?:bearer|basic)",
    r"(?i)(?:api[_-]?key|token|secret|passw(?:or)?d|pwd|credential|auth)",
];

struct Patterns {
    whole: Vec<Regex>,
    kept_prefix: Vec<Regex>,
    unicode_triggers: Option<RegexSet>,
}

static PATTERNS: LazyLock<Patterns> = LazyLock::new(|| Patterns {
    whole: WHOLE.iter().filter_map(|pattern| Regex::new(pattern).ok()).collect(),
    kept_prefix: [BEARER, VALUED].iter().filter_map(|pattern| Regex::new(pattern).ok()).collect(),
    unicode_triggers: RegexSet::new(UNICODE_TRIGGERS).ok(),
});

struct KeptPrefix;

impl Replacer for KeptPrefix {
    #[inline]
    fn replace_append(&mut self, caps: &Captures<'_>, dst: &mut String) {
        if let Some(prefix_match) = caps.get(1) {
            dst.push_str(prefix_match.as_str());
        }
        dst.push_str(MARKER);
    }
}

/// 8-byte SWAR check that every byte is ASCII (`< 0x80`).
#[inline]
pub(crate) fn is_ascii_swar(bytes: &[u8]) -> bool {
    let (chunks, tail) = bytes.as_chunks::<8>();
    let mut acc = 0u64;
    for chunk in chunks {
        acc |= u64::from_ne_bytes(*chunk);
    }
    if (acc & HIGH_BITS) != 0 {
        return false;
    }
    tail.iter().all(|&b| b < 0x80)
}

/// 8-byte SWAR check that every byte is ASCII (`< 0x80`) and not `\r` (`0x0D`).
/// Every byte in such a slice is its own UAX #29 extended grapheme cluster.
#[inline]
fn is_ascii_no_cr_swar(bytes: &[u8]) -> bool {
    let (chunks, tail) = bytes.as_chunks::<8>();
    let cr_mask = u64::from_ne_bytes([b'\r'; 8]);
    let mut acc = 0u64;
    for chunk in chunks {
        let w = u64::from_ne_bytes(*chunk);
        acc |= w;
        let x = w ^ cr_mask;
        if (x.wrapping_sub(LO_BYTES) & !x & HIGH_BITS) != 0 {
            return false;
        }
    }
    if (acc & HIGH_BITS) != 0 {
        return false;
    }
    tail.iter().all(|&b| b < 0x80 && b != b'\r')
}

/// 8-byte SWAR check for presence of a single byte.
#[inline]
pub(crate) fn has_byte_swar(bytes: &[u8], needle: u8) -> bool {
    let (chunks, tail) = bytes.as_chunks::<8>();
    let mask = u64::from_ne_bytes([needle; 8]);
    for chunk in chunks {
        let x = u64::from_ne_bytes(*chunk) ^ mask;
        if (x.wrapping_sub(LO_BYTES) & !x & HIGH_BITS) != 0 {
            return true;
        }
    }
    tail.contains(&needle)
}

#[inline]
fn has_colon_or_eq_swar(bytes: &[u8]) -> bool {
    let (chunks, tail) = bytes.as_chunks::<8>();
    let colon = u64::from_ne_bytes([b':'; 8]);
    let eq = u64::from_ne_bytes([b'='; 8]);
    for chunk in chunks {
        let w = u64::from_ne_bytes(*chunk);
        let xc = w ^ colon;
        let xe = w ^ eq;
        let hit = (xc.wrapping_sub(LO_BYTES) & !xc) | (xe.wrapping_sub(LO_BYTES) & !xe);
        if (hit & HIGH_BITS) != 0 {
            return true;
        }
    }
    tail.iter().any(|&b| b == b':' || b == b'=')
}

#[inline]
fn apply_regex_pattern<'a>(out: Cow<'a, str>, idx: usize) -> Cow<'a, str> {
    let patterns = &*PATTERNS;
    if idx < patterns.whole.len() {
        let Some(re) = patterns.whole.get(idx) else {
            return out;
        };
        match re.replace_all(&out, NoExpand(MARKER)) {
            Cow::Borrowed(_) => out,
            Cow::Owned(s) => Cow::Owned(s),
        }
    } else {
        let Some(re) = patterns.kept_prefix.get(idx - patterns.whole.len()) else {
            return out;
        };
        match re.replace_all(&out, KeptPrefix) {
            Cow::Borrowed(_) => out,
            Cow::Owned(s) => Cow::Owned(s),
        }
    }
}

fn scrub_unicode<'a>(text: &'a str) -> Cow<'a, str> {
    let bytes = text.as_bytes();
    let patterns = &*PATTERNS;
    let Some(unicode_triggers) = patterns.unicode_triggers.as_ref() else {
        let mut out = Cow::Borrowed(text);
        for idx in 0..(patterns.whole.len() + patterns.kept_prefix.len()) {
            out = apply_regex_pattern(out, idx);
        }
        return out;
    };
    let trigger_matches = unicode_triggers.matches(text);
    if !trigger_matches.matched_any() {
        return Cow::Borrowed(text);
    }
    let has_at = has_byte_swar(bytes, b'@');
    let has_sep = trigger_matches.matched(12) && has_colon_or_eq_swar(bytes);

    let mut out = Cow::Borrowed(text);
    let mut pem_changed = false;
    if trigger_matches.matched(0)
        && let Some(re) = patterns.whole.first()
        && let Cow::Owned(replaced) = re.replace_all(&out, NoExpand(MARKER))
    {
        out = Cow::Owned(replaced);
        pem_changed = true;
    }

    if pem_changed {
        let cur_bytes = out.as_bytes();
        let cur_triggers = unicode_triggers.matches(&out);
        let cur_has_at = has_byte_swar(cur_bytes, b'@');
        let cur_has_sep = has_colon_or_eq_swar(cur_bytes);
        for idx in cur_triggers.iter() {
            if idx == 0 || (idx == 10 && !cur_has_at) || (idx == 12 && !cur_has_sep) {
                continue;
            }
            out = apply_regex_pattern(out, idx);
        }
        return out;
    }

    for idx in trigger_matches.iter() {
        if idx == 0 || (idx == 10 && !has_at) || (idx == 12 && !has_sep) {
            continue;
        }
        out = apply_regex_pattern(out, idx);
    }
    out
}

/// Borrowing variant of [`scrub`]: returns `Cow::Borrowed(text)` when nothing was redacted.
pub(crate) fn scrub_cow(text: &str) -> Cow<'_, str> {
    if text.is_empty() {
        return Cow::Borrowed(text);
    }
    let bytes = text.as_bytes();
    if !is_ascii_swar(bytes) {
        return scrub_unicode(text);
    }
    let mut mask = scrub_ascii::scan_mask(bytes);
    if mask == 0 {
        return Cow::Borrowed(text);
    }

    let mut out = Cow::Borrowed(text);
    if (mask & 1) != 0 {
        if let Some(re) = PATTERNS.whole.first()
            && let Cow::Owned(replaced) = re.replace_all(&out, NoExpand(MARKER))
        {
            out = Cow::Owned(replaced);
            // Multi-line private key replacement removes internal whitespace, which may bridge
            // a surrounding URL credential or other token; rescan the updated ASCII text.
            mask = scrub_ascii::scan_mask(out.as_bytes()) & !1u16;
        } else {
            mask &= !1u16;
        }
    }

    while mask != 0 {
        let idx = mask.trailing_zeros() as usize;
        mask &= mask - 1;
        out = scrub_ascii::apply_pattern(out, idx);
    }
    out
}

/// `text` with every secret the patterns know replaced by [`MARKER`]: whole tokens (keys, JWTs,
/// URL credentials) go entirely; a bearer or a `name=value` keeps its name.
pub fn scrub(text: &str) -> String {
    scrub_cow(text).into_owned()
}

/// [`scrub`] of the first [`WINDOW`] characters.
pub fn scrub_prefix(text: &str) -> String {
    scrub(prefix_slice(text, WINDOW))
}

#[inline]
const fn is_hidden_scalar(value: u32) -> bool {
    matches!(
        value,
        0x061C
            | 0x180E
            | 0x200B..=0x200F
            | 0x202A..=0x202E
            | 0x2060..=0x2064
            | 0x2066..=0x2069
            | 0xFEFF
    )
}

#[inline]
const fn hex_upper_nibble(n: u8) -> u8 {
    if n < 10 { b'0' + n } else { b'A' + (n - 10) }
}

#[inline]
fn push_hidden_escape(out: &mut String, value: u32) {
    let buf = [
        b'<',
        b'U',
        b'+',
        hex_upper_nibble(((value >> 12) & 0xF) as u8),
        hex_upper_nibble(((value >> 8) & 0xF) as u8),
        hex_upper_nibble(((value >> 4) & 0xF) as u8),
        hex_upper_nibble((value & 0xF) as u8),
        b'>',
    ];
    if let Ok(s) = std::str::from_utf8(&buf) {
        out.push_str(s);
    }
}

/// 8-byte SWAR check for any UTF-8 lead byte of the 20 hidden scalars
/// (`0xD8` for U+061C, `0xE1` for U+180E, `0xE2` for U+200B..=U+2069, `0xEF` for U+FEFF).
#[inline]
fn has_hidden_lead_byte_swar(bytes: &[u8]) -> bool {
    let (chunks, tail) = bytes.as_chunks::<8>();
    let m_d8 = u64::from_ne_bytes([0xD8; 8]);
    let m_e1 = u64::from_ne_bytes([0xE1; 8]);
    let m_e2 = u64::from_ne_bytes([0xE2; 8]);
    let m_ef = u64::from_ne_bytes([0xEF; 8]);
    for chunk in chunks {
        let w = u64::from_ne_bytes(*chunk);
        if (w & HIGH_BITS) == 0 {
            continue;
        }
        let x1 = w ^ m_d8;
        let x2 = w ^ m_e1;
        let x3 = w ^ m_e2;
        let x4 = w ^ m_ef;
        let hit = (x1.wrapping_sub(LO_BYTES) & !x1)
            | (x2.wrapping_sub(LO_BYTES) & !x2)
            | (x3.wrapping_sub(LO_BYTES) & !x3)
            | (x4.wrapping_sub(LO_BYTES) & !x4);
        if (hit & HIGH_BITS) != 0 {
            return true;
        }
    }
    tail.iter().any(|&b| matches!(b, 0xD8 | 0xE1 | 0xE2 | 0xEF))
}

/// Borrowing variant of [`visible`]: returns `Cow::Borrowed(text)` when no hidden control exists.
pub(crate) fn visible_cow(text: &str) -> Cow<'_, str> {
    if !has_hidden_lead_byte_swar(text.as_bytes()) {
        return Cow::Borrowed(text);
    }
    let mut out: Option<String> = None;
    let mut copied = 0usize;
    for (idx, scalar) in text.char_indices() {
        let value = scalar as u32;
        if is_hidden_scalar(value) {
            let buf = out.get_or_insert_with(|| String::with_capacity(text.len() + 16));
            if let Some(clean) = text.get(copied..idx) {
                buf.push_str(clean);
            }
            push_hidden_escape(buf, value);
            copied = idx + scalar.len_utf8();
        }
    }
    match out {
        Some(mut buf) => {
            if let Some(tail) = text.get(copied..) {
                buf.push_str(tail);
            }
            Cow::Owned(buf)
        }
        None => Cow::Borrowed(text),
    }
}

/// `text` with each invisible bidi or zero-width control written as `<U+XXXX>`.
pub fn visible(text: &str) -> String {
    visible_cow(text).into_owned()
}

/// Counts extended grapheme clusters in a pure-ASCII slice (`\r\n` counts as 1 cluster).
#[inline]
fn count_ascii_graphemes(bytes: &[u8]) -> usize {
    let mut crlf = 0usize;
    let mut prev_cr = false;
    for &b in bytes {
        if prev_cr && b == b'\n' {
            crlf += 1;
            prev_cr = false;
        } else {
            prev_cr = b == b'\r';
        }
    }
    bytes.len() - crlf
}

/// Swift's `String.count`: grapheme clusters.
pub fn count(text: &str) -> usize {
    let bytes = text.as_bytes();
    if is_ascii_no_cr_swar(bytes) {
        return bytes.len();
    }
    if is_ascii_swar(bytes) {
        return count_ascii_graphemes(bytes);
    }
    text.graphemes(true).count()
}

/// Zero-allocation slice of the first `limit` extended grapheme clusters.
pub(crate) fn prefix_slice(text: &str, limit: usize) -> &str {
    if limit == 0 || text.is_empty() {
        return "";
    }
    let bytes = text.as_bytes();
    // If all bytes in `0..=limit` (or the whole string if shorter) are ASCII without `\r`,
    // then every byte up to `limit` is its own grapheme and cannot be extended by byte `limit`.
    let check_len = limit.saturating_add(1).min(bytes.len());
    if let Some(head) = bytes.get(..check_len)
        && is_ascii_no_cr_swar(head)
    {
        let end = limit.min(bytes.len());
        return text.get(..end).unwrap_or(text);
    }
    if is_ascii_swar(bytes) {
        let mut graphemes = 0usize;
        let mut i = 0usize;
        while i < bytes.len() {
            if graphemes == limit {
                return text.get(..i).unwrap_or(text);
            }
            let step = if bytes.get(i) == Some(&b'\r') && bytes.get(i + 1) == Some(&b'\n') {
                2
            } else {
                1
            };
            i += step;
            graphemes += 1;
        }
        return text;
    }
    match text.grapheme_indices(true).nth(limit) {
        Some((end, _)) => text.get(..end).unwrap_or(text),
        None => text,
    }
}

/// Swift's `String(text.prefix(limit))`: the first `limit` grapheme clusters.
pub fn prefix(text: &str, limit: usize) -> String {
    prefix_slice(text, limit).to_owned()
}

/// Single-pass cut returning `(result, was_truncated)`.
pub(crate) fn cut_cow(text: &str, limit: usize) -> (Cow<'_, str>, bool) {
    let bytes = text.as_bytes();
    // Every grapheme cluster is at least 1 byte, so `bytes.len() <= limit` can never exceed `limit`.
    if bytes.len() <= limit {
        return (Cow::Borrowed(text), false);
    }
    if limit == 0 {
        return (Cow::Borrowed("…"), true);
    }
    let keep = limit - 1;
    // Fast path: if the first `limit + 1` bytes are ASCII without `\r`, there are guaranteed
    // `> limit` graphemes and the first `keep` graphemes are `text[..keep]`.
    if let Some(head) = bytes.get(..=limit)
        && is_ascii_no_cr_swar(head)
    {
        let mut out = String::with_capacity(keep + '…'.len_utf8());
        if let Some(kept) = text.get(..keep) {
            out.push_str(kept);
        }
        out.push('…');
        return (Cow::Owned(out), true);
    }
    if is_ascii_swar(bytes) {
        let mut graphemes = 0usize;
        let mut keep_end = 0usize;
        let mut i = 0usize;
        while i < bytes.len() {
            if graphemes == keep {
                keep_end = i;
            }
            if graphemes == limit {
                let mut out = String::with_capacity(keep_end + '…'.len_utf8());
                if let Some(kept) = text.get(..keep_end) {
                    out.push_str(kept);
                }
                out.push('…');
                return (Cow::Owned(out), true);
            }
            let step = if bytes.get(i) == Some(&b'\r') && bytes.get(i + 1) == Some(&b'\n') {
                2
            } else {
                1
            };
            i += step;
            graphemes += 1;
        }
        return (Cow::Borrowed(text), false);
    }
    let mut keep_end = 0usize;
    for (grapheme_idx, (byte_idx, _)) in text.grapheme_indices(true).enumerate() {
        if grapheme_idx == keep {
            keep_end = byte_idx;
        }
        if grapheme_idx == limit {
            let mut out = String::with_capacity(keep_end + '…'.len_utf8());
            if let Some(kept) = text.get(..keep_end) {
                out.push_str(kept);
            }
            out.push('…');
            return (Cow::Owned(out), true);
        }
    }
    (Cow::Borrowed(text), false)
}

/// `text` cut to `limit` characters, the last one an ellipsis when it was longer.
pub fn cut(text: &str, limit: usize) -> String {
    cut_cow(text, limit).0.into_owned()
}

/// Foundation's `CharacterSet.whitespaces`: space separators and tab, never a line break.
pub fn is_inline_space(scalar: char) -> bool {
    scalar == '\t'
        || (scalar.is_whitespace()
            && !matches!(
                scalar,
                '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}'
            ))
}

/// `text.trimmingCharacters(in: .whitespaces)`.
pub fn trim_inline(text: &str) -> &str {
    let bytes = text.as_bytes();
    let mut start = 0usize;
    while let Some(&b) = bytes.get(start) {
        if b == b' ' || b == b'\t' {
            start += 1;
        } else {
            break;
        }
    }
    let mut end = bytes.len();
    while end > start {
        match bytes.get(end - 1) {
            Some(b' ' | b'\t') => end -= 1,
            _ => break,
        }
    }
    let sliced = text.get(start..end).unwrap_or("");
    let sb = sliced.as_bytes();
    let edge_non_ascii =
        sb.first().is_some_and(|&b| b >= 0x80) || sb.last().is_some_and(|&b| b >= 0x80);
    if edge_non_ascii { sliced.trim_matches(is_inline_space) } else { sliced }
}

/// `a.caseInsensitiveCompare(b) == .orderedSame`.
pub fn same_ignoring_case(a: &str, b: &str) -> bool {
    if a == b {
        return true;
    }
    let ab = a.as_bytes();
    let bb = b.as_bytes();
    if is_ascii_swar(ab) && is_ascii_swar(bb) {
        return a.eq_ignore_ascii_case(b);
    }
    // Outside Greek capital sigma `Σ` (`U+03A3`, UTF-8 `0xCE 0xA3`), `str::to_lowercase()` is
    // strictly per-scalar `char::to_lowercase()`, so lazy iterator comparison avoids both heap
    // allocations and exits at the first differing scalar.
    if !has_byte_swar(ab, 0xCE) && !has_byte_swar(bb, 0xCE) {
        return a.chars().flat_map(char::to_lowercase).eq(b.chars().flat_map(char::to_lowercase));
    }
    a.to_lowercase() == b.to_lowercase()
}

const fn build_shell_plain_mask() -> u128 {
    let mut mask = 0u128;
    let mut b = 0u8;
    while b < 128 {
        let plain = b.is_ascii_alphanumeric()
            || matches!(b, b'-' | b'_' | b'.' | b'/' | b'=' | b':' | b',' | b'+' | b'@' | b'%');
        if plain {
            mask |= 1u128 << b;
        }
        b += 1;
    }
    mask
}

const SHELL_PLAIN_MASK: u128 = build_shell_plain_mask();

#[inline]
const fn is_shell_plain_byte(b: u8) -> bool {
    b < 128 && ((SHELL_PLAIN_MASK >> b) & 1) != 0
}

#[inline]
pub(crate) fn write_shell_quoted(word: &str, out: &mut String) {
    if !word.is_empty() && word.bytes().all(is_shell_plain_byte) {
        out.push_str(word);
    } else {
        write_single_quoted(word, out);
    }
}

#[inline]
pub(crate) fn write_single_quoted(word: &str, out: &mut String) {
    out.push('\'');
    if !has_byte_swar(word.as_bytes(), b'\'') {
        out.push_str(word);
    } else {
        let mut first = true;
        for part in word.split('\'') {
            if !first {
                out.push_str(r"'\''");
            }
            first = false;
            out.push_str(part);
        }
    }
    out.push('\'');
}

/// `word` as a shell reads it: as is when every scalar is plain, else single-quoted.
pub fn shell_quoted(word: &str) -> String {
    if !word.is_empty() && word.bytes().all(is_shell_plain_byte) {
        word.to_owned()
    } else {
        single_quoted(word)
    }
}

/// `word` always single-quoted (`'` written `'\''`).
pub fn single_quoted(word: &str) -> String {
    let mut out = String::with_capacity(word.len() + 2);
    write_single_quoted(word, &mut out);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn reference_scrub(text: &str) -> String {
        if text.is_empty() {
            return String::new();
        }
        let mut out = text.to_owned();
        for pattern in &PATTERNS.whole {
            out = pattern.replace_all(&out, NoExpand(MARKER)).into_owned();
        }
        for pattern in &PATTERNS.kept_prefix {
            out = pattern.replace_all(&out, format!("${{1}}{MARKER}").as_str()).into_owned();
        }
        out
    }

    fn reference_visible(text: &str) -> String {
        let mut out = String::with_capacity(text.len());
        for scalar in text.chars() {
            let value = scalar as u32;
            if is_hidden_scalar(value) {
                out.push_str(&format!("<U+{value:04X}>"));
            } else {
                out.push(scalar);
            }
        }
        out
    }

    fn reference_cut(text: &str, limit: usize) -> String {
        if text.graphemes(true).count() > limit {
            let mut out: String = text.graphemes(true).take(limit.saturating_sub(1)).collect();
            out.push('…');
            out
        } else {
            text.to_owned()
        }
    }

    #[test]
    fn scrub_replaces_whole_tokens_and_keeps_names() {
        assert_eq!(scrub("key ghp_abcdefghijklmnopqrstuvwxyz0123"), "key [redacted]");
        assert_eq!(scrub("curl -H Bearer abcdef123"), "curl -H Bearer [redacted]");
        assert_eq!(scrub("curl -H 'x' --token=hunter22 ok"), "curl -H 'x' --token=[redacted] ok");
        assert_eq!(scrub("git clone https://me:pw@host/x"), "git clone [redacted]host/x");
        assert_eq!(scrub("AKIAABCDEFGHIJKLMNOP"), "[redacted]");
        assert_eq!(
            scrub("-----BEGIN RSA PRIVATE KEY-----\nabc\n-----END RSA PRIVATE KEY----- tail"),
            "[redacted] tail"
        );
        assert_eq!(scrub("swift test --filter Login"), "swift test --filter Login");
        assert_eq!(scrub(""), "");
    }

    #[test]
    fn scrub_matches_reference_oracle_on_edge_cases() {
        let cases = [
            "",
            "plain text without any trigger bytes",
            "https://github.com/manaflow-ai/cmux/pull/89351",
            "user@example.com without scheme",
            concat!(
                "http://user:-----BEGIN ",
                "PRIVATE KEY-----foo bar-----END ",
                "PRIVATE KEY-----@host/path"
            ),
            "http://u:p:q@host/path https://a:b@c@d/x http://:pw@host http://u:@host",
            "123http://alice:pass@host/x foo-http://alice:pass@host/x",
            "curl -H 'baſic abcd1234'",
            "toKen=secret1234",
            "ſecret: myvalue99",
            "httpſ://alice:pass@example.com/repo",
            "sk-short",
            "sk-1234567890abcdef",
            "ask-1234567890abcdef",
            "pk-1234567890abcdef rk-1234567890abcdef",
            "gho_1234567890abcdefghij ghs_1234567890abcdefghij ghu_1234567890abcdefghij ghr_1234567890abcdefghij",
            "github_pat_1234567890abcdefghij",
            "glpat-1234567890abcdef xoxb-1234567890 xoxp-1234567890",
            "ASIA1234567890ABCDEF AKIA1234567890ABCDEFX AIzaSyDaGmWKa4JsXZ-HjGw7ISLn_3namBGewQe",
            "npm_1234567890abcdefghijklmnopqrstuv",
            "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3OCJ9.SflKxwRJSMeKKF2QT4fwpMeJf36POk6y",
            "api_key: \"supersecret\" api-key=abcd1234 apikey=wxyz9876",
            "my_token': 'abcd1234' token=\"\"abcd1234 token:a=b token:abcd=efgh",
            "token=\"token\"=1234 token=\"a-token\"=1234",
            "authorization: Bearer ghp_1234567890abcdefghij",
            "Authorization: Basic dXNlcjpwYXNz && BEARER   tok_987654",
            "pwd=pass1234 credential=cred5678 passwd=abcd1234 password=efgh5678",
            "token without separator",
            "---token=1234 foo-token=1234 xtoken=1234 token=a secret=1234",
            "bearer abcd bearer efg bearer \"abcd\" bearer 'abcd'",
        ];
        for case in cases {
            assert_eq!(scrub(case), reference_scrub(case), "scrub mismatch for: {case:?}");
        }
    }

    #[test]
    fn visible_writes_hidden_controls() {
        assert_eq!(visible("a\u{202E}b\u{FEFF}"), "a<U+202E>b<U+FEFF>");
        assert_eq!(visible("plain é"), "plain é");
        let cases = [
            "",
            "0123456789abcdef pure ascii longer than 8 bytes",
            "café naïve 日本語 without hidden controls",
            "\u{061C}\u{180E}\u{200B}\u{200F}\u{202A}\u{202E}\u{2060}\u{2064}\u{2066}\u{2069}\u{FEFF}",
            "prefix \u{200B} middle \u{202E} suffix",
        ];
        for case in cases {
            assert_eq!(visible(case), reference_visible(case), "visible mismatch for: {case:?}");
        }
    }

    #[test]
    fn cut_counts_graphemes() {
        assert_eq!(cut("abcdef", 4), "abc…");
        assert_eq!(cut("abcd", 4), "abcd");
        assert_eq!(cut("👨‍👩‍👧e\u{301}xy", 3), "👨‍👩‍👧e\u{301}…");
        assert_eq!(count("e\u{301}"), 1);
        let cases = [
            "",
            "a",
            "abcdef0123456789",
            "a\r\nb\r\nc",
            "\r\n\r\n",
            "e\u{0301}x",
            "abcdefgh\u{0301}yz",
            "👨‍👩‍👧‍👦a\r\nb",
        ];
        for case in cases {
            assert_eq!(count(case), case.graphemes(true).count(), "count mismatch: {case:?}");
            for limit in [0, 1, 2, 3, 4, 8, 9, 16, 32] {
                let ref_pref: String = case.graphemes(true).take(limit).collect();
                assert_eq!(prefix(case, limit), ref_pref, "prefix({case:?}, {limit})");
                assert_eq!(cut(case, limit), reference_cut(case, limit), "cut({case:?}, {limit})");
            }
        }
    }

    #[test]
    fn shell_quoting() {
        assert_eq!(shell_quoted("swift"), "swift");
        assert_eq!(shell_quoted("a b"), "'a b'");
        assert_eq!(shell_quoted(""), "''");
        assert_eq!(shell_quoted("it's"), r"'it'\''s'");
        assert_eq!(trim_inline(" \tx \n"), "x \n");
        assert_eq!(trim_inline("\u{00A0} \thi\u{2003} "), "hi");
        assert!(same_ignoring_case("AbC-123", "abc-123"));
        assert!(same_ignoring_case("CAFÉ", "café"));
        assert!(same_ignoring_case("ΟΔΥΣΣΕΥΣ", "οδυσσευς"));
        assert!(!same_ignoring_case("abc", "abd"));
    }
}
