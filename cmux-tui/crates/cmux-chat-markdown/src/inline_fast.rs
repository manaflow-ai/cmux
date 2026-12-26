//! Zero-allocation inline and byte-scanning helpers: SWAR newline/backtick scans,
//! LUT-accelerated plain-text precheck, tracked byte-level backtick scan, and
//! ASCII-fast line-end trimming.

use crate::chars::{graphemes, lut256};
use crate::{Span, Text};

/// True if any byte in `w` is zero (standard SWAR zero-byte test).
#[inline]
pub(crate) const fn has_zero_byte(w: u64) -> bool {
    w.wrapping_sub(0x0101_0101_0101_0101) & !w & 0x8080_8080_8080_8080 != 0
}

/// SWAR 8-byte scan for the first `\n` or `\r` byte in `bytes`.
#[inline]
pub(crate) fn find_lf_or_cr(bytes: &[u8]) -> Option<usize> {
    const LF_MASK: u64 = 0x0A0A_0A0A_0A0A_0A0A;
    const CR_MASK: u64 = 0x0D0D_0D0D_0D0D_0D0D;
    let (chunks, rem) = bytes.as_chunks::<8>();
    for (ci, chunk) in chunks.iter().enumerate() {
        let w = u64::from_ne_bytes(*chunk);
        if has_zero_byte(w ^ LF_MASK) || has_zero_byte(w ^ CR_MASK) {
            let base = ci.saturating_mul(8);
            for (j, &b) in chunk.iter().enumerate() {
                if b == b'\n' || b == b'\r' {
                    return Some(base.saturating_add(j));
                }
            }
        }
    }
    let base = chunks.len().saturating_mul(8);
    for (j, &b) in rem.iter().enumerate() {
        if b == b'\n' || b == b'\r' {
            return Some(base.saturating_add(j));
        }
    }
    None
}

/// SWAR 8-byte scan for the first occurrence of `needle` in `bytes`.
#[inline]
pub(crate) fn find_byte(bytes: &[u8], needle: u8) -> Option<usize> {
    let mask = u64::from_ne_bytes([needle; 8]);
    let (chunks, rem) = bytes.as_chunks::<8>();
    for (ci, chunk) in chunks.iter().enumerate() {
        let w = u64::from_ne_bytes(*chunk);
        if has_zero_byte(w ^ mask) {
            let base = ci.saturating_mul(8);
            for (j, &b) in chunk.iter().enumerate() {
                if b == needle {
                    return Some(base.saturating_add(j));
                }
            }
        }
    }
    let base = chunks.len().saturating_mul(8);
    for (j, &b) in rem.iter().enumerate() {
        if b == needle {
            return Some(base.saturating_add(j));
        }
    }
    None
}

/// 256-byte LUT for `is_plain_inline`:
/// - bit 0 (1): direct inline syntax trigger (`\`, `` ` ``, `&`, `<`, `[`, `]`, `!`, `*`, `_`, `~`, `@`, `\n`)
/// - bit 1 (2): possible GFM extended autolink start (`w`, `W`, `h`, `H`)
const fn plain_entry(b: u8) -> u8 {
    match b {
        b'\\' | b'`' | b'&' | b'<' | b'[' | b']' | b'!' | b'*' | b'_' | b'~' | b'@' | b'\n' => 1,
        b'w' | b'W' | b'h' | b'H' => 2,
        _ => 0,
    }
}

const PLAIN_LUT: [u8; 256] = lut256!(plain_entry);

#[inline]
fn plain_class(b: u8) -> u8 {
    PLAIN_LUT.get(usize::from(b)).copied().unwrap_or(0)
}

#[inline]
fn is_autolink_lead(b: &[u8], i: usize, c: u8) -> bool {
    match c {
        b'w' | b'W' => b
            .get(i.saturating_add(1)..i.saturating_add(4))
            .is_some_and(|t| t.eq_ignore_ascii_case(b"ww.")),
        b'h' | b'H' => b
            .get(i.saturating_add(1)..i.saturating_add(4))
            .is_some_and(|t| t.eq_ignore_ascii_case(b"ttp")),
        _ => false,
    }
}

/// Fast byte-level precheck: true only when `s` has no inline syntax triggers, no line breaks,
/// and no edge spaces (so `trim_line_ends` is also a no-op).
pub(crate) fn is_plain_inline(s: &str) -> bool {
    let b = s.as_bytes();
    if b.first() == Some(&b' ') || b.last() == Some(&b' ') {
        return false;
    }
    let (chunks, rem) = b.as_chunks::<4>();
    for (ci, &[c0, c1, c2, c3]) in chunks.iter().enumerate() {
        let mask = plain_class(c0) | plain_class(c1) | plain_class(c2) | plain_class(c3);
        if mask != 0 {
            if (mask & 1) != 0 {
                return false;
            }
            let base = ci.saturating_mul(4);
            if (plain_class(c0) & 2) != 0 && is_autolink_lead(b, base, c0) {
                return false;
            }
            if (plain_class(c1) & 2) != 0 && is_autolink_lead(b, base.saturating_add(1), c1) {
                return false;
            }
            if (plain_class(c2) & 2) != 0 && is_autolink_lead(b, base.saturating_add(2), c2) {
                return false;
            }
            if (plain_class(c3) & 2) != 0 && is_autolink_lead(b, base.saturating_add(3), c3) {
                return false;
            }
        }
    }
    let base = chunks.len().saturating_mul(4);
    for (j, &c) in rem.iter().enumerate() {
        let cls = plain_class(c);
        if cls != 0 && ((cls & 1) != 0 || is_autolink_lead(b, base.saturating_add(j), c)) {
            return false;
        }
    }
    true
}

/// Count consecutive occurrences of ASCII byte `needle` starting at `from`.
#[inline(always)]
pub(crate) fn run_bytes(bytes: &[u8], from: usize, needle: u8) -> usize {
    let tail = bytes.get(from..).unwrap_or_default();
    if tail.first() != Some(&needle) {
        return 0;
    }
    if tail.get(1) != Some(&needle) {
        return 1;
    }
    if tail.get(2) != Some(&needle) {
        return 2;
    }
    let mut n = 0usize;
    let rep = u64::from_ne_bytes([needle; 8]);
    let (chunks, _) = tail.as_chunks::<8>();
    for chunk in chunks {
        if u64::from_ne_bytes(*chunk) == rep {
            n = n.saturating_add(8);
        } else {
            break;
        }
    }
    for &b in tail.get(n..).unwrap_or_default() {
        if b == needle {
            n = n.saturating_add(1);
        } else {
            break;
        }
    }
    n
}

/// The byte index of the next run of exactly `count` backticks at or after `from`, or on
/// failure the `(seen_twice_mask_1_to_64, max_seen_twice_len)` observed in `bytes[from..]` so
/// callers skip future unmatched lengths in O(1). Uses SWAR 8-byte scanning for `` ` ``.
pub(crate) fn closing_ticks_tracked_bytes(
    bytes: &[u8],
    from: usize,
    count: usize,
) -> Result<usize, (u64, usize)> {
    let mut i = from;
    let mut seen_once = 0u64;
    let mut seen_twice = 0u64;
    let mut max_seen_twice = 0usize;
    let mut big_seen: Vec<usize> = Vec::new();
    while let Some(tail) = bytes.get(i..) {
        let Some(rel) = find_byte(tail, b'`') else {
            break;
        };
        let pos = i.saturating_add(rel);
        let n = run_bytes(bytes, pos, b'`');
        if n == count {
            return Ok(pos);
        }
        if n <= 64 {
            let bit = 1u64 << n.saturating_sub(1);
            if seen_once & bit != 0 {
                seen_twice |= bit;
                max_seen_twice = max_seen_twice.max(n);
            } else {
                seen_once |= bit;
            }
        } else if big_seen.contains(&n) {
            max_seen_twice = max_seen_twice.max(n);
        } else {
            big_seen.push(n);
        }
        i = pos.saturating_add(n);
    }
    Err((seen_twice, max_seen_twice))
}

/// True when `bytes` contains the two-byte sequence `" \n"`.
#[inline]
fn has_space_before_newline(bytes: &[u8]) -> bool {
    let mut off = 0usize;
    while let Some(tail) = bytes.get(off..) {
        let Some(rel) = find_byte(tail, b'\n') else {
            return false;
        };
        let nl = off.saturating_add(rel);
        if nl > 0 && bytes.get(nl.saturating_sub(1)) == Some(&b' ') {
            return true;
        }
        off = nl.saturating_add(1);
    }
    false
}

/// Trailing spaces of a line are not drawn (hard breaks are "\n"): spaces before each "\n" and
/// at both ends go, and the spans move with the text.
///
/// `may_have_newline` is false when the caller already proved `t.string` contains no `'\n'`,
/// avoiding a linear scan over `t.string`.
pub(crate) fn trim_line_ends(mut t: Text, may_have_newline: bool) -> Text {
    let bytes = t.string.as_bytes();
    let has_line_space = may_have_newline && has_space_before_newline(bytes);
    if !(has_line_space || bytes.last() == Some(&b' ') || bytes.first() == Some(&b' ')) {
        return t;
    }
    if t.string.is_ascii() {
        return trim_line_ends_ascii(t, has_line_space);
    }
    let s = &t.string;
    let g = graphemes(s);
    let applies = g.windows(2).any(|w| w.first() == Some(&" ") && w.get(1) == Some(&"\n"))
        || g.last() == Some(&" ")
        || g.first() == Some(&" ");
    if !applies {
        return t;
    }
    let u: Vec<u16> = s.encode_utf16().collect();
    let mut keep = vec![true; u.len()];
    for (k, x) in keep.iter_mut().zip(&u).rev() {
        if *x != 32 {
            break;
        }
        *k = false;
    }
    for (k, x) in keep.iter_mut().zip(&u) {
        if *x != 32 {
            break;
        }
        *k = false;
    }
    let mut j = 0usize;
    while j < u.len() {
        if u.get(j) == Some(&10) {
            let mut y = j;
            while y > 0 && u.get(y.saturating_sub(1)) == Some(&32) {
                y = y.saturating_sub(1);
                if let Some(k) = keep.get_mut(y) {
                    *k = false;
                }
            }
        }
        j = j.saturating_add(1);
    }
    let mut map: Vec<usize> = Vec::with_capacity(u.len().saturating_add(1));
    let mut out: Vec<u16> = Vec::with_capacity(u.len());
    for (x, kept) in u.iter().zip(&keep) {
        map.push(out.len());
        if *kept {
            out.push(*x);
        }
    }
    map.push(out.len());
    t.spans = t
        .spans
        .into_iter()
        .filter_map(|sp| {
            let a = *map.get(sp.location)?;
            let b = *map.get(sp.location.checked_add(sp.length)?)?;
            (b > a).then(|| Span { location: a, length: b.saturating_sub(a), ..sp })
        })
        .collect();
    t.string = String::from_utf16_lossy(&out);
    t
}

/// Fast path for ASCII strings: byte offsets equal UTF-16 code-unit offsets and every byte is
/// its own grapheme, so no grapheme segmentation or UTF-16 roundtrip is needed.
fn trim_line_ends_ascii(mut t: Text, has_line_space: bool) -> Text {
    let bytes = t.string.as_bytes();
    let lead = bytes.iter().take_while(|&&b| b == b' ').count();
    let mut end = bytes.len();
    while end > lead && bytes.get(end.saturating_sub(1)) == Some(&b' ') {
        end = end.saturating_sub(1);
    }
    if !has_line_space {
        let new_len = end.saturating_sub(lead);
        t.spans.retain_mut(|sp| {
            let a = sp.location.saturating_sub(lead).min(new_len);
            let b = sp.location.saturating_add(sp.length).saturating_sub(lead).min(new_len);
            if b > a {
                sp.location = a;
                sp.length = b.saturating_sub(a);
                true
            } else {
                false
            }
        });
        if lead == 0 {
            t.string.truncate(end);
        } else {
            t.string = t.string.get(lead..end).unwrap_or_default().to_owned();
        }
        return t;
    }
    let len = bytes.len();
    let mut keep = vec![true; len];
    for slot in keep.get_mut(..lead).unwrap_or_default() {
        *slot = false;
    }
    for slot in keep.get_mut(end..).unwrap_or_default() {
        *slot = false;
    }
    for (j, &b) in bytes.iter().enumerate() {
        if b == b'\n' {
            let mut y = j;
            while y > lead && bytes.get(y.saturating_sub(1)) == Some(&b' ') {
                y = y.saturating_sub(1);
                if let Some(k) = keep.get_mut(y) {
                    *k = false;
                }
            }
        }
    }
    let mut out = String::with_capacity(end.saturating_sub(lead));
    if t.spans.is_empty() {
        for (&b, &kept) in bytes.iter().zip(&keep) {
            if kept {
                out.push(char::from(b));
            }
        }
        t.string = out;
        return t;
    }
    let mut map: Vec<usize> = Vec::with_capacity(len.saturating_add(1));
    for (&b, &kept) in bytes.iter().zip(&keep) {
        map.push(out.len());
        if kept {
            out.push(char::from(b));
        }
    }
    map.push(out.len());
    t.spans.retain_mut(|sp| {
        let Some(&a) = map.get(sp.location) else { return false };
        let Some(&b) = sp.location.checked_add(sp.length).and_then(|e| map.get(e)) else {
            return false;
        };
        if b > a {
            sp.location = a;
            sp.length = b.saturating_sub(a);
            true
        } else {
            false
        }
    });
    t.string = out;
    t
}

/// Compact 8-byte reference to either a borrowed slice of the input `&str` or a slice of the
/// single `arena: String` (for mutated/owned fragments).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct TextRef {
    start: u32,
    /// Bit 31: 0 = input `s`, 1 = `arena`. Bits 0..31 = byte length.
    tagged_len: u32,
}

const ARENA_BIT: u32 = 1u32 << 31;
const LEN_MASK: u32 = !ARENA_BIT;

impl TextRef {
    pub(crate) const EMPTY: Self = Self { start: 0, tagged_len: 0 };
    pub(crate) const NONE: Self = Self { start: u32::MAX, tagged_len: 0 };

    #[inline(always)]
    pub(crate) fn src(start: usize, end: usize) -> Self {
        let len = end.saturating_sub(start);
        Self {
            start: u32::try_from(start).unwrap_or(0),
            tagged_len: u32::try_from(len).unwrap_or(0) & LEN_MASK,
        }
    }

    #[inline]
    pub(crate) fn arena(start: usize, end: usize) -> Self {
        let len = end.saturating_sub(start);
        Self {
            start: u32::try_from(start).unwrap_or(0),
            tagged_len: (u32::try_from(len).unwrap_or(0) & LEN_MASK) | ARENA_BIT,
        }
    }

    #[inline]
    fn is_none(self) -> bool {
        self.start == u32::MAX && self.tagged_len == 0
    }

    #[inline(always)]
    pub(crate) fn resolve<'a>(self, s: &'a str, arena: &'a str) -> &'a str {
        let len = (self.tagged_len & LEN_MASK) as usize;
        if len == 0 {
            return "";
        }
        let start = self.start as usize;
        let end = start.saturating_add(len);
        if (self.tagged_len & ARENA_BIT) != 0 {
            arena.get(start..end).unwrap_or_default()
        } else {
            s.get(start..end).unwrap_or_default()
        }
    }

    #[inline(always)]
    pub(crate) fn resolve_opt<'a>(self, s: &'a str, arena: &'a str) -> Option<&'a str> {
        if self.is_none() { None } else { Some(self.resolve(s, arena)) }
    }
}

#[inline]
pub(crate) fn push_arena(arena: &mut String, text: &str) -> TextRef {
    let start = arena.len();
    arena.push_str(text);
    TextRef::arena(start, arena.len())
}

/// 256-byte LUT of bytes that require handling in the inline scanner loop.
/// Every non-ASCII byte (`>= 0x80`) is 0 so UTF-8 codepoint boundaries are always preserved.
const fn inline_entry(b: u8) -> u8 {
    match b {
        b'\\' | b'`' | b'&' | b'<' | b'\n' | b'*' | b'_' | b'~' | b'!' | b'[' | b']' | b'@'
        | b'w' | b'W' | b'h' | b'H' => 1,
        _ => 0,
    }
}

const INLINE_LUT: [u8; 256] = lut256!(inline_entry);

#[inline(always)]
pub(crate) fn is_inline_special(b: u8) -> bool {
    INLINE_LUT.get(usize::from(b)).copied().unwrap_or(0) != 0
}

/// Scan forward from `from` over plain bytes (where `INLINE_LUT[b] == 0`), with a 1-byte
/// fast path for short runs between delimiters and 4-byte chunking for longer prose.
#[inline]
pub(crate) fn scan_plain_end(bytes: &[u8], from: usize) -> usize {
    let mut i = from.saturating_add(1);
    let Some(&next) = bytes.get(i) else {
        return i;
    };
    if is_inline_special(next) {
        return i;
    }
    let tail = bytes.get(i..).unwrap_or_default();
    let (chunks, rem) = tail.as_chunks::<4>();
    for &[c0, c1, c2, c3] in chunks {
        let m = INLINE_LUT.get(usize::from(c0)).copied().unwrap_or(0)
            | INLINE_LUT.get(usize::from(c1)).copied().unwrap_or(0)
            | INLINE_LUT.get(usize::from(c2)).copied().unwrap_or(0)
            | INLINE_LUT.get(usize::from(c3)).copied().unwrap_or(0);
        if m == 0 {
            i = i.saturating_add(4);
            continue;
        }
        for c in [c0, c1, c2, c3] {
            if is_inline_special(c) {
                return i;
            }
            i = i.saturating_add(1);
        }
    }
    for &c in rem {
        if is_inline_special(c) {
            return i;
        }
        i = i.saturating_add(1);
    }
    i
}

/// 256-byte LUT for emphasis flanking classification:
/// - bit 0 (1): ASCII whitespace (`char::is_whitespace`)
/// - bit 1 (2): ASCII punctuation (`33..=47 | 58..=64 | 91..=96 | 123..=126`)
/// - bit 2 (4): non-ASCII byte (`>= 0x80`), requires Unicode scalar classification
const fn flank_entry(b: u8) -> u8 {
    if b >= 128 {
        4
    } else if matches!(b, b' ' | b'\t'..=b'\r') {
        1
    } else if matches!(b, 33..=47 | 58..=64 | 91..=96 | 123..=126) {
        2
    } else {
        0
    }
}

const FLANK_LUT: [u8; 256] = lut256!(flank_entry);

/// Return `(is_ws, is_punct)` for the scalar immediately before byte offset `i` (or `(true, false)` at start).
#[inline(always)]
pub(crate) fn flank_before(s: &str, i: usize) -> (bool, bool) {
    if i == 0 {
        return (true, false);
    }
    let b = s.as_bytes().get(i.saturating_sub(1)).copied().unwrap_or(0);
    let cls = FLANK_LUT.get(usize::from(b)).copied().unwrap_or(4);
    if cls != 4 {
        return ((cls & 1) != 0, (cls & 2) != 0);
    }
    match s.get(..i).and_then(|head| head.chars().next_back()) {
        None => (true, false),
        Some(c) => (crate::chars::is_ws(c), crate::chars::is_punct(c)),
    }
}

/// Return `(is_ws, is_punct)` for the scalar starting at byte offset `i` (or `(true, false)` at end).
#[inline(always)]
pub(crate) fn flank_after(s: &str, i: usize) -> (bool, bool) {
    let Some(&b) = s.as_bytes().get(i) else {
        return (true, false);
    };
    let cls = FLANK_LUT.get(usize::from(b)).copied().unwrap_or(4);
    if cls != 4 {
        return ((cls & 1) != 0, (cls & 2) != 0);
    }
    match s.get(i..).and_then(|tail| tail.chars().next()) {
        None => (true, false),
        Some(c) => (crate::chars::is_ws(c), crate::chars::is_punct(c)),
    }
}
