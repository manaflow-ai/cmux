//! Ghostty's code point widths and grapheme clustering (DEC mode 2027, on by
//! default), so the model splits and sizes glyphs as the Mac's and the
//! phone's Ghostty do. Widths and grapheme-width properties come from the
//! UCD Ghostty's pinned uucode carries (`tools/gen_unicode.py`); cluster
//! boundaries are UAX #29 extended grapheme clusters.

use unicode_segmentation::GraphemeCursor;

#[path = "unicode_tables.rs"]
mod tables;

fn in_ranges(cp: u32, ranges: &[(u32, u32)]) -> bool {
    ranges
        .binary_search_by(|&(a, b)| {
            if b < cp {
                std::cmp::Ordering::Less
            } else if a > cp {
                std::cmp::Ordering::Greater
            } else {
                std::cmp::Ordering::Equal
            }
        })
        .is_ok()
}

/// A code point's cells when printed on its own: 0, 1 or 2 (Ghostty's
/// `unicode.table.get(c).width`; every code point up to U+00FF is 1).
#[inline]
pub fn width(ch: char) -> usize {
    let cp = u32::from(ch);
    if cp <= 0xFF {
        return 1;
    }
    // Contiguous width-2 script blocks in `tables::WIDTH` (CJK Unified Ideographs,
    // CJK Extension A, Hangul Syllables, Hiragana, Katakana): O(1) without binary search.
    if (0x3250..=0xA48C).contains(&cp)
        || (0xAC00..=0xD7A3).contains(&cp)
        || (0x3041..=0x3096).contains(&cp)
        || (0x309B..=0x30FF).contains(&cp)
    {
        return 2;
    }
    let found = tables::WIDTH.binary_search_by(|&(a, b, _)| {
        if b < cp {
            std::cmp::Ordering::Less
        } else if a > cp {
            std::cmp::Ordering::Greater
        } else {
            std::cmp::Ordering::Equal
        }
    });
    // `binary_search_by` only answers an index in the table, so `get` always finds it.
    found.ok().and_then(|i| tables::WIDTH.get(i)).map_or(1, |&(_, _, w)| usize::from(w))
}

/// How appending `ch` to a cluster ending in `prev` changes its width
/// (Ghostty's `graphemeWidthEffect`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WidthEffect {
    /// Not stored at all (a variation selector on a base it does not vary).
    Ignore,
    NoChange,
    Wide,
    Narrow,
}

pub fn width_effect(prev: char, ch: char) -> WidthEffect {
    if ch == '\u{FE0F}' || ch == '\u{FE0E}' {
        if !in_ranges(u32::from(prev), tables::EMOJI_VS_BASE) {
            return WidthEffect::Ignore;
        }
        return if ch == '\u{FE0F}' { WidthEffect::Wide } else { WidthEffect::Narrow };
    }
    if width(ch) == 0 || in_ranges(u32::from(ch), tables::ZERO_IN_GRAPHEME) {
        WidthEffect::NoChange
    } else {
        WidthEffect::Wide
    }
}

/// Emoji modifiers are the only ranges in `ZERO_IN_GRAPHEME` besides the
/// prepends.
#[inline]
fn is_prepend(cp: u32) -> bool {
    if !(0x0600..=0x0D4E).contains(&cp) && !(0x110BD..=0x11F02).contains(&cp) {
        return false;
    }
    in_ranges(cp, tables::ZERO_IN_GRAPHEME)
}

/// Letters and symbols that start a cluster after anything but a prepend
/// (grapheme break property Other, not extended pictographic, not an Indic
/// conjunct consonant): no segmentation needed for the common case.
#[inline]
fn starts_cluster(cp: u32) -> bool {
    matches!(cp,
        0x100..=0x2FF
        | 0x370..=0x482
        | 0x2500..=0x259F
        | 0x2800..=0x28FF
        | 0x3041..=0x3096
        | 0x30A0..=0x30FF
        | 0x3400..=0x4DBF
        | 0x4E00..=0x9FFF
        | 0xE000..=0xF8FF
        | 0xFF01..=0xFF60)
}

/// Whether `ch` starts a new cluster after the single code point `prev`,
/// without heap allocation.
#[inline]
pub fn is_break_char(prev: char, ch: char) -> bool {
    if starts_cluster(u32::from(ch)) {
        return !is_prepend(u32::from(prev));
    }
    let mut buf = [0u8; 8];
    let prev_len = prev.encode_utf8(&mut buf).len();
    let ch_len = buf.get_mut(prev_len..).map_or(0, |tail| ch.encode_utf8(tail).len());
    let total = prev_len.saturating_add(ch_len);
    let joined = buf.get(..total).and_then(|s| std::str::from_utf8(s).ok()).unwrap_or_default();
    let mut cursor = GraphemeCursor::new(prev_len, joined.len(), true);
    cursor.is_boundary(joined, 0).unwrap_or(true)
}

/// Whether `ch` starts a new cluster after the cluster `text` (Ghostty's
/// `graphemeBreak` run over the cell's code points, then `ch`).
pub fn is_break(text: &str, ch: char) -> bool {
    let mut chars = text.chars();
    if let (Some(only), None) = (chars.next(), chars.next()) {
        return is_break_char(only, ch);
    }
    let mut ch_buf = [0u8; 4];
    let ch_bytes = ch.encode_utf8(&mut ch_buf).as_bytes();
    let total = text.len().saturating_add(ch_bytes.len());
    if total <= 64 {
        let mut buf = [0u8; 64];
        if let Some(head) = buf.get_mut(..text.len()) {
            head.copy_from_slice(text.as_bytes());
        }
        if let Some(tail) = buf.get_mut(text.len()..total) {
            tail.copy_from_slice(ch_bytes);
        }
        if let Some(joined) = buf.get(..total).and_then(|s| std::str::from_utf8(s).ok()) {
            let mut cursor = GraphemeCursor::new(text.len(), joined.len(), true);
            return cursor.is_boundary(joined, 0).unwrap_or(true);
        }
    }
    let mut joined = String::with_capacity(total);
    joined.push_str(text);
    joined.push(ch);
    let mut cursor = GraphemeCursor::new(text.len(), joined.len(), true);
    cursor.is_boundary(&joined, 0).unwrap_or(true)
}

#[cfg(test)]
#[path = "unicode_tests.rs"]
mod tests;
