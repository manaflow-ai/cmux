//! Encoding helpers and bigram-indexed string/byte masking for [`crate::secrets`].

use std::borrow::Cow;
use std::fmt;

pub(super) const BIGRAM_TAG_PAIR: u8 = 1;
pub(super) const BIGRAM_TAG_NUM: u8 = 2;

#[inline]
pub(super) const fn bigram_slot(b0: u8, b1: u8) -> usize {
    (b0.wrapping_mul(31) ^ b1) as usize
}

/// 2-byte prefix bigram index for fast single-pass rejection of non-matching
/// strings. Guarantees zero false negatives: any match of length >= 2 must
/// contain its first two consecutive bytes in the input.
#[derive(Clone)]
pub(super) struct MaskIndex {
    pub(super) min_pair_len: usize,
    pub(super) min_num_len: usize,
    pub(super) min_any_len: usize,
    pub(super) len1_tag: u8,
    pub(super) pair_len1_bits: u64,
    pub(super) num_len1_bits: u64,
    /// L1-hot 256-byte presence tag (bit 0: pairs, bit 1: numbers).
    pub(super) bigram_tag: [u8; 256],
    pub(super) pair_bigram_bits: [u64; 256],
    pub(super) num_bigram_bits: [u64; 256],
    pub(super) has_overflow_pairs: bool,
    pub(super) has_overflow_nums: bool,
}

impl Default for MaskIndex {
    fn default() -> Self {
        Self {
            min_pair_len: usize::MAX,
            min_num_len: usize::MAX,
            min_any_len: usize::MAX,
            len1_tag: 0,
            pair_len1_bits: 0,
            num_len1_bits: 0,
            bigram_tag: [0u8; 256],
            pair_bigram_bits: [0u64; 256],
            num_bigram_bits: [0u64; 256],
            has_overflow_pairs: false,
            has_overflow_nums: false,
        }
    }
}

impl fmt::Debug for MaskIndex {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("MaskIndex")
            .field("min_pair_len", &self.min_pair_len)
            .field("min_num_len", &self.min_num_len)
            .finish()
    }
}

impl MaskIndex {
    pub(super) fn rebuild(&mut self, pairs: &[(String, String)], numbers: &[(String, String)]) {
        self.min_pair_len = usize::MAX;
        self.min_num_len = usize::MAX;
        self.len1_tag = 0;
        self.pair_len1_bits = 0;
        self.num_len1_bits = 0;
        self.bigram_tag.fill(0);
        self.pair_bigram_bits.fill(0);
        self.num_bigram_bits.fill(0);
        self.has_overflow_pairs = pairs.len() > 64;
        self.has_overflow_nums = numbers.len() > 64;

        for (i, (variant, _)) in pairs.iter().enumerate() {
            let bytes = variant.as_bytes();
            if bytes.len() < self.min_pair_len {
                self.min_pair_len = bytes.len();
            }
            match (bytes.first(), bytes.get(1)) {
                (Some(&b0), Some(&b1)) => {
                    let slot = bigram_slot(b0, b1);
                    if let Some(tag) = self.bigram_tag.get_mut(slot) {
                        *tag |= BIGRAM_TAG_PAIR;
                    }
                    if i < 64
                        && let Some(bits) = self.pair_bigram_bits.get_mut(slot)
                    {
                        *bits |= 1u64 << i;
                    }
                }
                (Some(_), None) => {
                    self.len1_tag |= BIGRAM_TAG_PAIR;
                    if i < 64 {
                        self.pair_len1_bits |= 1u64 << i;
                    }
                }
                _ => {}
            }
        }
        for (i, (code, _)) in numbers.iter().enumerate() {
            let bytes = code.as_bytes();
            if bytes.len() < self.min_num_len {
                self.min_num_len = bytes.len();
            }
            match (bytes.first(), bytes.get(1)) {
                (Some(&b0), Some(&b1)) => {
                    let slot = bigram_slot(b0, b1);
                    if let Some(tag) = self.bigram_tag.get_mut(slot) {
                        *tag |= BIGRAM_TAG_NUM;
                    }
                    if i < 64
                        && let Some(bits) = self.num_bigram_bits.get_mut(slot)
                    {
                        *bits |= 1u64 << i;
                    }
                }
                (Some(_), None) => {
                    self.len1_tag |= BIGRAM_TAG_NUM;
                    if i < 64 {
                        self.num_len1_bits |= 1u64 << i;
                    }
                }
                _ => {}
            }
        }
        self.min_any_len = self.min_pair_len.min(self.min_num_len);
    }

    /// Scans `bytes` against the L1-hot 256-byte bigram tag table in one tight
    /// pass. Returns `0` when no pair or number can match.
    #[inline]
    pub(super) fn quick_tag(&self, bytes: &[u8]) -> u8 {
        let mut tag = self.len1_tag;
        let Some((&first, rest)) = bytes.split_first() else {
            return tag;
        };
        let mut prev = first;
        for &b in rest {
            if let Some(&t) = self.bigram_tag.get(bigram_slot(prev, b)) {
                tag |= t;
            }
            prev = b;
        }
        tag
    }
}

pub(super) fn secret_variants(value: &str) -> Vec<String> {
    if value.is_empty() {
        return Vec::new();
    }
    let mut variants = Vec::with_capacity(5);
    variants.push(value.to_owned());
    if let Some(uri) = uri_component_if_changed(value) {
        if uri.contains("%20") {
            variants.push(uri.replace("%20", "+"));
        }
        variants.push(uri);
    }
    if let Some(escaped) = json_escaped_if_changed(value) {
        variants.push(escaped);
    }
    if let Some(escaped) = html_escaped_if_changed(value) {
        variants.push(escaped);
    }
    if variants.len() > 1 {
        variants.sort();
        variants.dedup();
    }
    variants
}

pub(super) fn mask_with_index<'a>(
    pairs: &[(String, String)],
    numbers: &[(String, String)],
    idx: &MaskIndex,
    text: &'a str,
) -> Cow<'a, str> {
    let len = text.len();
    if len < idx.min_any_len {
        return Cow::Borrowed(text);
    }
    let bytes = text.as_bytes();
    let tag = idx.quick_tag(bytes);
    if tag == 0 {
        return Cow::Borrowed(text);
    }

    let check_pairs = (tag & BIGRAM_TAG_PAIR) != 0 && len >= idx.min_pair_len;
    let check_nums = (tag & BIGRAM_TAG_NUM) != 0 && len >= idx.min_num_len;
    if !check_pairs && !check_nums {
        return Cow::Borrowed(text);
    }

    let mut out = Cow::Borrowed(text);

    if check_pairs {
        if !idx.has_overflow_pairs {
            let mut pair_hits = idx.pair_len1_bits;
            if let Some((&first, rest)) = bytes.split_first() {
                let mut prev = first;
                for &b in rest {
                    if let Some(&pb) = idx.pair_bigram_bits.get(bigram_slot(prev, b)) {
                        pair_hits |= pb;
                    }
                    prev = b;
                }
            }
            let mut mutated_after: Option<usize> = None;
            let mut rem = pair_hits;
            while rem != 0 {
                let i = rem.trailing_zeros() as usize;
                rem &= rem.wrapping_sub(1);
                let Some((variant, mask)) = pairs.get(i) else { continue };
                if out.len() >= variant.len() && out.contains(variant.as_str()) {
                    out = Cow::Owned(out.replace(variant.as_str(), mask));
                    mutated_after = Some(i.saturating_add(1));
                    break;
                }
            }
            if let Some(start_idx) = mutated_after {
                for (variant, mask) in pairs.get(start_idx..).unwrap_or_default() {
                    if out.len() >= variant.len() && out.contains(variant.as_str()) {
                        out = Cow::Owned(out.replace(variant.as_str(), mask));
                    }
                }
            }
        } else {
            for (variant, mask) in pairs {
                if out.len() >= variant.len() && out.contains(variant.as_str()) {
                    out = Cow::Owned(out.replace(variant.as_str(), mask));
                }
            }
        }
    }

    if !numbers.is_empty() && out.len() >= idx.min_num_len {
        if matches!(out, Cow::Borrowed(_)) {
            if check_nums {
                if !idx.has_overflow_nums {
                    let mut num_hits = idx.num_len1_bits;
                    if let Some((&first, rest)) = bytes.split_first() {
                        let mut prev = first;
                        for &b in rest {
                            if let Some(&nb) = idx.num_bigram_bits.get(bigram_slot(prev, b)) {
                                num_hits |= nb;
                            }
                            prev = b;
                        }
                    }
                    let mut mutated_after: Option<usize> = None;
                    let mut rem = num_hits;
                    while rem != 0 {
                        let i = rem.trailing_zeros() as usize;
                        rem &= rem.wrapping_sub(1);
                        let Some((code, mask)) = numbers.get(i) else { continue };
                        if let Some(replaced) = replace_number(&out, code, mask) {
                            out = Cow::Owned(replaced);
                            mutated_after = Some(i.saturating_add(1));
                            break;
                        }
                    }
                    if let Some(start_idx) = mutated_after {
                        for (code, mask) in numbers.get(start_idx..).unwrap_or_default() {
                            if let Some(replaced) = replace_number(&out, code, mask) {
                                out = Cow::Owned(replaced);
                            }
                        }
                    }
                } else {
                    for (code, mask) in numbers {
                        if let Some(replaced) = replace_number(&out, code, mask) {
                            out = Cow::Owned(replaced);
                        }
                    }
                }
            }
        } else {
            for (code, mask) in numbers {
                if let Some(replaced) = replace_number(&out, code, mask) {
                    out = Cow::Owned(replaced);
                }
            }
        }
    }

    out
}

pub(super) fn find_bytes(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    let (&first, rest_needle) = needle.split_first()?;
    if needle.len() > haystack.len() {
        return None;
    }
    let last_start = haystack.len().saturating_sub(needle.len());
    let mut offset = 0usize;
    while offset <= last_start {
        let search = haystack.get(offset..last_start.saturating_add(1))?;
        let rel = search.iter().position(|&b| b == first)?;
        let pos = offset.saturating_add(rel);
        if haystack
            .get(pos.saturating_add(1)..pos.saturating_add(needle.len()))
            .is_some_and(|s| s == rest_needle)
        {
            return Some(pos);
        }
        offset = pos.saturating_add(1);
    }
    None
}

/// `text` with every whole-number occurrence of `code` replaced by `mask`.
fn replace_number(text: &str, code: &str, mask: &str) -> Option<String> {
    if code.is_empty() || text.len() < code.len() {
        return None;
    }
    let bytes = text.as_bytes();
    let mut out: Option<String> = None;
    let mut last = 0usize;
    let mut from = 0usize;
    while let Some(tail) = text.get(from..) {
        let Some(found) = tail.find(code) else { break };
        let at = from.saturating_add(found);
        let end = at.saturating_add(code.len());
        let digit_before =
            at > 0 && bytes.get(at.saturating_sub(1)).is_some_and(u8::is_ascii_digit);
        let digit_after = bytes.get(end).is_some_and(u8::is_ascii_digit);
        if !digit_before && !digit_after {
            let buf = out.get_or_insert_with(|| String::with_capacity(text.len()));
            if let Some(prefix) = text.get(last..at) {
                buf.push_str(prefix);
            }
            buf.push_str(mask);
            last = end;
            from = end;
        } else {
            from = at.saturating_add(1);
        }
    }
    out.map(|mut buf| {
        if let Some(tail) = text.get(last..) {
            buf.push_str(tail);
        }
        buf
    })
}

const HEX_UPPER: [char; 16] =
    ['0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'A', 'B', 'C', 'D', 'E', 'F'];

fn is_uri_unreserved(byte: u8) -> bool {
    byte.is_ascii_alphanumeric()
        || matches!(byte, b'-' | b'_' | b'.' | b'!' | b'~' | b'*' | b'\'' | b'(' | b')')
}

fn uri_component_if_changed(text: &str) -> Option<String> {
    let bytes = text.as_bytes();
    let first = bytes.iter().position(|&b| !is_uri_unreserved(b))?;
    let mut out = String::with_capacity(text.len().saturating_add(12));
    if let Some(head) = text.get(..first) {
        out.push_str(head);
    }
    for &byte in bytes.get(first..).unwrap_or_default() {
        if is_uri_unreserved(byte) {
            out.push(char::from(byte));
        } else {
            out.push('%');
            out.push(HEX_UPPER.get(usize::from(byte >> 4)).copied().unwrap_or('0'));
            out.push(HEX_UPPER.get(usize::from(byte & 0x0f)).copied().unwrap_or('0'));
        }
    }
    Some(out)
}

fn json_escaped_if_changed(text: &str) -> Option<String> {
    if !text.bytes().any(|b| b < 0x20 || b == b'"' || b == b'\\') {
        return None;
    }
    let quoted = serde_json::to_string(text).unwrap_or_default();
    let inner = quoted.get(1..quoted.len().saturating_sub(1)).unwrap_or("");
    (inner != text).then(|| inner.to_owned())
}

fn html_escaped_if_changed(text: &str) -> Option<String> {
    let bytes = text.as_bytes();
    let first = bytes.iter().position(|&b| matches!(b, b'&' | b'<' | b'>' | b'"'))?;
    let mut out = String::with_capacity(text.len().saturating_add(16));
    let mut copied = 0usize;
    let mut i = first;
    while let Some(&b) = bytes.get(i) {
        let rep = match b {
            b'&' => "&amp;",
            b'<' => "&lt;",
            b'>' => "&gt;",
            b'"' => "&quot;",
            _ => {
                i = i.saturating_add(1);
                continue;
            }
        };
        if let Some(chunk) = text.get(copied..i) {
            out.push_str(chunk);
        }
        out.push_str(rep);
        i = i.saturating_add(1);
        copied = i;
    }
    if let Some(tail) = text.get(copied..) {
        out.push_str(tail);
    }
    Some(out)
}

/// RFC 4648 base32 (no padding needed, case-insensitive, spaces ignored).
pub fn base32_decode(text: &str) -> Option<Vec<u8>> {
    let mut bits: u64 = 0;
    let mut count: u32 = 0;
    let mut out = Vec::with_capacity(text.len().saturating_mul(5) / 8);
    for c in text.chars().filter(|c| !c.is_whitespace() && *c != '=') {
        let v = match c.to_ascii_uppercase() {
            c @ 'A'..='Z' => u64::from(u32::from(c).wrapping_sub(u32::from('A'))),
            c @ '2'..='7' => u64::from(u32::from(c).wrapping_sub(u32::from('2')).wrapping_add(26)),
            _ => return None,
        };
        bits = (bits << 5) | v;
        count = count.saturating_add(5);
        if count >= 8 {
            count = count.saturating_sub(8);
            let shifted = bits.checked_shr(count).unwrap_or(0);
            out.push((shifted & 0xff) as u8);
            let mask = 1u64.checked_shl(count).map_or(0, |m| m.saturating_sub(1));
            bits &= mask;
        }
    }
    (!out.is_empty()).then_some(out)
}

/// RFC 6238 TOTP with HMAC-SHA1.
pub fn totp(key: &[u8], unix_ms: u64, digits: u32, period_s: u64) -> String {
    use hmac::{Hmac, Mac};
    let counter = (unix_ms / 1000).checked_div(period_s.max(1)).unwrap_or(0);
    let Ok(mut mac) = <Hmac<sha1::Sha1> as Mac>::new_from_slice(key) else {
        return String::new();
    };
    mac.update(&counter.to_be_bytes());
    let hash = mac.finalize().into_bytes();
    let offset = usize::from(hash.last().copied().unwrap_or(0) & 0x0f);
    let b0 = u32::from(hash.get(offset).copied().unwrap_or(0) & 0x7f);
    let b1 = u32::from(hash.get(offset.saturating_add(1)).copied().unwrap_or(0));
    let b2 = u32::from(hash.get(offset.saturating_add(2)).copied().unwrap_or(0));
    let b3 = u32::from(hash.get(offset.saturating_add(3)).copied().unwrap_or(0));
    let code = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3;
    let modulus = 10u32.checked_pow(digits).unwrap_or(1_000_000).max(1);
    let value = code.checked_rem(modulus).unwrap_or(0);
    format!("{value:0width$}", width = digits as usize)
}
