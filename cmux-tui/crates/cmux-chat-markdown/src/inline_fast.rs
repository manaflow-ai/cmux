//! Zero-allocation inline helpers: plain-text precheck, inline style-mark stack,
//! tracked backtick scan, and ASCII-fast line-end trimming.

use crate::chars::{at, graphemes};
use crate::{Span, Text};

/// Fast byte-level precheck: true only when `s` has no inline syntax triggers, no line breaks,
/// and no edge spaces (so `trim_line_ends` is also a no-op).
pub(crate) fn is_plain_inline(s: &str) -> bool {
    let b = s.as_bytes();
    if b.first() == Some(&b' ') || b.last() == Some(&b' ') {
        return false;
    }
    for (i, &c) in b.iter().enumerate() {
        match c {
            b'\\' | b'`' | b'&' | b'<' | b'[' | b']' | b'!' | b'*' | b'_' | b'~' | b'@' | b'\n' => {
                return false;
            }
            b'w' | b'W' if b.get(i + 1..i + 4).is_some_and(|t| t.eq_ignore_ascii_case(b"ww.")) => {
                return false;
            }
            b'h' | b'H' if b.get(i + 1..i + 4).is_some_and(|t| t.eq_ignore_ascii_case(b"ttp")) => {
                return false;
            }
            _ => {}
        }
    }
    true
}

/// Inline stack of emphasis/strong/strike style marks attached to a delimiter node.
/// Stores up to 8 marks inline with zero heap allocation; deeper nesting spills to a boxed Vec.
#[derive(Clone, Debug, Default)]
pub(crate) struct MarkStack {
    inline: [u8; 8],
    len: u8,
    overflow: Vec<u16>,
}

impl MarkStack {
    #[inline]
    pub(crate) fn push(&mut self, mark: u16) {
        if let Some(slot) = self.inline.get_mut(usize::from(self.len))
            && mark <= u16::from(u8::MAX)
        {
            *slot = mark as u8;
            self.len += 1;
            return;
        }
        self.overflow.push(mark);
    }

    #[inline]
    pub(crate) fn for_each_fifo(&self, mut f: impl FnMut(u16)) {
        for &m in self.inline.get(..usize::from(self.len)).unwrap_or_default() {
            f(u16::from(m));
        }
        for &m in &self.overflow {
            f(m);
        }
    }

    #[inline]
    pub(crate) fn for_each_lifo(&self, mut f: impl FnMut(u16)) {
        for &m in self.overflow.iter().rev() {
            f(m);
        }
        for &m in self.inline.get(..usize::from(self.len)).unwrap_or_default().iter().rev() {
            f(u16::from(m));
        }
    }
}

/// The index of the next run of exactly `count` backticks at or after `from`, or on failure the
/// `(seen_twice_mask_1_to_64, max_seen_twice_len)` observed in `t[from..]` so callers skip future
/// unmatched lengths in O(1).
pub(crate) fn closing_ticks_tracked(
    t: &[char],
    from: usize,
    count: usize,
) -> Result<usize, (u64, usize)> {
    let mut i = from;
    let mut seen_once = 0u64;
    let mut seen_twice = 0u64;
    let mut max_seen_twice = 0usize;
    let mut big_seen: Vec<usize> = Vec::new();
    while let Some(c) = at(t, i) {
        if c == '`' {
            let n = t.get(i..).unwrap_or_default().iter().take_while(|&&x| x == '`').count();
            if n == count {
                return Ok(i);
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
            i = i.saturating_add(n);
        } else {
            i = i.saturating_add(1);
        }
    }
    Err((seen_twice, max_seen_twice))
}

/// Trailing spaces of a line are not drawn (hard breaks are "\n"): spaces before each "\n" and
/// at both ends go, and the spans move with the text.
pub(crate) fn trim_line_ends(mut t: Text) -> Text {
    let s = &t.string;
    let has_line_space = s.contains(" \n");
    if !(has_line_space || s.ends_with(' ') || s.starts_with(' ')) {
        return t;
    }
    if s.is_ascii() {
        return trim_line_ends_ascii(t, has_line_space);
    }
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
