//! Inline syntax pieces: named & numeric HTML entities, angle and GFM extended autolinks,
//! inline link tails, backslash unescaping, and UTF-8 neighbor-scalar helpers.

use std::borrow::Cow;

use unicode_segmentation::UnicodeSegmentation;

use crate::chars::{
    grapheme_is_letter, grapheme_is_number, graphemes, is_alnum, is_ascii_punct_byte,
    is_ascii_ws_byte, is_line_terminator, is_ws,
};
use crate::inline_fast::find_byte;

#[inline]
pub(crate) fn prev_char(s: &str, i: usize) -> Option<char> {
    if i == 0 {
        return None;
    }
    let bytes = s.as_bytes();
    let b = *bytes.get(i.saturating_sub(1))?;
    if b < 0x80 {
        Some(char::from(b))
    } else {
        s.get(..i).and_then(|head| head.chars().next_back())
    }
}

#[inline]
pub(crate) fn prev_char_pos(s: &str, i: usize) -> Option<(usize, char)> {
    if i == 0 {
        return None;
    }
    let bytes = s.as_bytes();
    let p = i.saturating_sub(1);
    let b = *bytes.get(p)?;
    if b < 0x80 {
        Some((p, char::from(b)))
    } else {
        s.get(..i).and_then(|head| head.char_indices().next_back())
    }
}

/// A code span's one leading and trailing space go when both are there and the span is not all
/// spaces. Returns `(lo, hi)` byte offsets within `code`.
#[inline]
pub(crate) fn strip_code_space_bounds(code: &str) -> (usize, usize) {
    let bytes = code.as_bytes();
    if bytes.len() < 2
        || bytes.first() != Some(&b' ')
        || bytes.last() != Some(&b' ')
        || !bytes.iter().any(|&b| b != b' ')
    {
        return (0, bytes.len());
    }
    if code.is_ascii() {
        return (1, bytes.len().saturating_sub(1));
    }
    let mut gs = code.graphemes(true);
    if gs.next() == Some(" ") && gs.next_back() == Some(" ") {
        (1, bytes.len().saturating_sub(1))
    } else {
        (0, bytes.len())
    }
}

// MARK: Pieces

fn named_entity(name: &str) -> Option<char> {
    match name {
        "amp" => Some('&'),
        "lt" => Some('<'),
        "gt" => Some('>'),
        "quot" => Some('"'),
        "apos" => Some('\''),
        "nbsp" => Some('\u{00A0}'),
        "copy" => Some('©'),
        "reg" => Some('®'),
        "trade" => Some('™'),
        "hellip" => Some('…'),
        "mdash" => Some('—'),
        "ndash" => Some('–'),
        "lsquo" => Some('‘'),
        "rsquo" => Some('’'),
        "ldquo" => Some('“'),
        "rdquo" => Some('”'),
        "bull" => Some('•'),
        "middot" => Some('·'),
        "times" => Some('×'),
        "divide" => Some('÷'),
        "deg" => Some('°'),
        "plusmn" => Some('±'),
        "larr" => Some('←'),
        "rarr" => Some('→'),
        "uarr" => Some('↑'),
        "darr" => Some('↓'),
        "harr" => Some('↔'),
        "check" => Some('✓'),
        "euro" => Some('€'),
        "pound" => Some('£'),
        "yen" => Some('¥'),
        "cent" => Some('¢'),
        "sect" => Some('§'),
        "para" => Some('¶'),
        "laquo" => Some('«'),
        "raquo" => Some('»'),
        "le" => Some('≤'),
        "ge" => Some('≥'),
        "ne" => Some('≠'),
        "infin" => Some('∞'),
        _ => None,
    }
}

/// Find the byte offset of `needle` within the first `max_chars` Unicode scalars of `s[from..]`.
#[inline]
fn find_ascii_within_chars(s: &str, from: usize, needle: u8, max_chars: usize) -> Option<usize> {
    let tail = s.get(from..)?;
    let bytes = tail.as_bytes();
    // Fast path: scan ASCII bytes directly until either `needle`, `max_chars`, or a non-ASCII byte.
    let limit = bytes.len().min(max_chars);
    let mut k = 0usize;
    while let Some(&b) = bytes.get(k) {
        if k >= limit {
            return None;
        }
        if b == needle {
            return Some(from.saturating_add(k));
        }
        if b >= 0x80 {
            let mut chars_seen = k;
            for (rel, ch) in tail.get(k..)?.char_indices() {
                if chars_seen >= max_chars {
                    return None;
                }
                if ch == char::from(needle) {
                    return Some(from.saturating_add(k).saturating_add(rel));
                }
                chars_seen = chars_seen.saturating_add(1);
            }
            return None;
        }
        k = k.saturating_add(1);
    }
    None
}

/// An entity at `i` ("&name;", "&#123;", "&#x7B;"): its character and byte length.
pub(crate) fn entity(s: &str, i: usize) -> Option<(char, usize)> {
    let from = i.saturating_add(1);
    let semi = find_ascii_within_chars(s, from, b';', 34)?;
    let body = s.get(from..semi)?;
    let len = semi.saturating_sub(i).saturating_add(1);
    if body.is_ascii() {
        if let Some(rest) = body.strip_prefix('#') {
            let (hex, digits) = match rest.as_bytes().first() {
                Some(&b'x' | &b'X') => (true, rest.get(1..).unwrap_or_default()),
                _ => (false, rest),
            };
            let v = parse_u32(digits, hex)?;
            let scalar = if v == 0 { None } else { char::from_u32(v) };
            return Some((scalar.unwrap_or('\u{FFFD}'), len));
        }
        return named_entity(body).map(|c| (c, len));
    }
    let g = graphemes(body);
    if g.first() == Some(&"#") {
        let hex = matches!(g.get(1), Some(&"x" | &"X"));
        let digits = g.get(if hex { 2 } else { 1 }..).unwrap_or_default().concat();
        let v = parse_u32(&digits, hex)?;
        let scalar = if v == 0 { None } else { char::from_u32(v) };
        return Some((scalar.unwrap_or('\u{FFFD}'), len));
    }
    named_entity(body).map(|c| (c, len))
}

/// Swift's `UInt32(digits, radix:)` for at most 7 decimal or 6 hex characters: an optional
/// sign, then digits.
fn parse_u32(digits: &str, hex: bool) -> Option<u32> {
    let n = if digits.is_ascii() { digits.len() } else { digits.chars().count() };
    if n == 0 || n > if hex { 6 } else { 7 } {
        return None;
    }
    let (negative, body) = match digits.strip_prefix('-') {
        Some(rest) => (true, rest),
        None => (false, digits.strip_prefix('+').unwrap_or(digits)),
    };
    if body.is_empty() {
        return None;
    }
    let v = u32::from_str_radix(body, if hex { 16 } else { 10 }).ok()?;
    if body.starts_with(['+', '-']) || (negative && v != 0) {
        return None;
    }
    Some(v)
}

/// `<scheme:...>` or `<email>` at `i`: `(body_range, is_mailto, byte_len)`.
pub(crate) fn angle_autolink(s: &str, i: usize) -> Option<((usize, usize), bool, usize)> {
    let from = i.saturating_add(1);
    let end = find_ascii_within_chars(s, from, b'>', 2048)?;
    let body = s.get(from..end)?;
    let len = end.saturating_sub(i).saturating_add(1);
    if body.is_empty() {
        return None;
    }
    if body.is_ascii() && find_byte(body.as_bytes(), b'\r').is_none() {
        let bb = body.as_bytes();
        if bb.iter().any(|&b| matches!(b, b' ' | b'<' | b'\n')) {
            return None;
        }
        if let Some(colon) = find_byte(bb, b':') {
            let scheme = bb.get(..colon)?;
            if !(2..=32).contains(&scheme.len())
                || !scheme.first().is_some_and(u8::is_ascii_alphabetic)
                || !scheme
                    .iter()
                    .all(|&b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'.' | b'-'))
            {
                return None;
            }
            return Some(((from, end), false, len));
        }
        if find_byte(bb, b'@').is_some() && is_email(body) {
            return Some(((from, end), true, len));
        }
        return None;
    }
    let g = graphemes(body);
    if g.is_empty() || g.iter().any(|x| *x == " " || *x == "<" || *x == "\n") {
        return None;
    }
    if let Some(colon) = g.iter().position(|x| *x == ":") {
        let scheme = g.get(..colon)?;
        if !(2..=32).contains(&scheme.len())
            || !scheme.first().is_some_and(|x| grapheme_is_letter(x))
            || !scheme.iter().all(|x| {
                grapheme_is_letter(x) || grapheme_is_number(x) || matches!(*x, "+" | "." | "-")
            })
        {
            return None;
        }
        return Some(((from, end), false, len));
    }
    if body.contains('@') && is_email(body) {
        return Some(((from, end), true, len));
    }
    None
}

/// `^[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@label(\.label)*$` with labels of 1 to 63 letters, digits
/// and inner hyphens; `$` also matches before a final line terminator.
fn is_email(body: &str) -> bool {
    let mut s = body;
    if let Some(c) = s.chars().next_back()
        && is_line_terminator(c)
    {
        s = s.get(..s.len().saturating_sub(c.len_utf8())).unwrap_or_default();
    }
    let Some((local, domain)) = s.split_once('@') else { return false };
    let local_ok = !local.is_empty()
        && local
            .as_bytes()
            .iter()
            .all(|&b| b.is_ascii_alphanumeric() || b".!#$%&'*+/=?^_`{|}~-".contains(&b));
    local_ok
        && domain.split('.').all(|l| {
            let b = l.as_bytes();
            (1..=63).contains(&b.len())
                && b.iter().all(|c| c.is_ascii_alphanumeric() || *c == b'-')
                && b.first().is_some_and(u8::is_ascii_alphanumeric)
                && b.last().is_some_and(u8::is_ascii_alphanumeric)
        })
}

/// GFM extended autolink at `i`: "www." or "http(s)://", a valid domain, then anything up to
/// whitespace or "<", minus trailing punctuation, an unbalanced ")" and a trailing entity-like
/// "&x;". Returns `(prefix, byte_len)`.
pub(crate) fn extended_autolink(s: &str, i: usize) -> Option<(&'static str, usize)> {
    let bytes = s.as_bytes();
    let tail = bytes.get(i..).unwrap_or_default();
    let (start, prefix) = match tail.first().copied() {
        Some(b'h' | b'H') if tail.get(..8).is_some_and(|p| p.eq_ignore_ascii_case(b"https://")) => {
            (i.saturating_add(8), "")
        }
        Some(b'h' | b'H') if tail.get(..7).is_some_and(|p| p.eq_ignore_ascii_case(b"http://")) => {
            (i.saturating_add(7), "")
        }
        Some(b'w' | b'W') if tail.get(..4).is_some_and(|p| p.eq_ignore_ascii_case(b"www.")) => {
            (i, "http://")
        }
        _ => return None,
    };
    // Domain: alphanumerics, "-", "_", "."; at least one "."; no "_" in the last two labels.
    let mut j = start;
    while let Some(&b) = bytes.get(j) {
        if b < 0x80 {
            if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.') {
                j = j.saturating_add(1);
            } else {
                break;
            }
        } else if let Some(ch) = s.get(j..).and_then(|r| r.chars().next())
            && is_alnum(Some(ch))
        {
            j = j.saturating_add(ch.len_utf8());
        } else {
            break;
        }
    }
    let domain = s.get(start..j).unwrap_or_default();
    if domain.is_empty() {
        return None;
    }
    let port = bytes.get(j) == Some(&b':');
    if domain.is_ascii() {
        if domain.as_bytes().first() == Some(&b'.') {
            return None;
        }
        let mut label_count = 0usize;
        let mut prev_has_us = false;
        let mut last_has_us = false;
        let mut last_empty = true;
        for part in domain.split('.') {
            label_count = label_count.saturating_add(1);
            prev_has_us = last_has_us;
            last_has_us = find_byte(part.as_bytes(), b'_').is_some();
            last_empty = part.is_empty();
        }
        if prev_has_us || last_has_us {
            return None;
        }
        if (label_count < 2 || last_empty)
            && !(prefix.is_empty() && (domain == "localhost" || port))
        {
            return None;
        }
    } else {
        let g = graphemes(domain);
        let labels: Vec<&[&str]> = g.split(|x| *x == ".").collect();
        let last_two = labels.get(labels.len().saturating_sub(2)..).unwrap_or_default();
        if g.first() == Some(&".") || last_two.iter().any(|l| l.contains(&"_")) {
            return None;
        }
        if (labels.len() < 2 || labels.last().is_none_or(|l| l.is_empty()))
            && !(prefix.is_empty() && (domain == "localhost" || port))
        {
            return None;
        }
    }
    while let Some(&b) = bytes.get(j) {
        if b < 0x80 {
            if is_ascii_ws_byte(b) || b == b'<' {
                break;
            }
            j = j.saturating_add(1);
        } else if let Some(ch) = s.get(j..).and_then(|r| r.chars().next()) {
            if is_ws(ch) {
                break;
            }
            j = j.saturating_add(ch.len_utf8());
        } else {
            break;
        }
    }
    let mut end = j;
    // Trailing punctuation and unbalanced parentheses.
    while end > start {
        let Some((prev_pos, c)) = prev_char_pos(s, end) else { break };
        if matches!(c, '?' | '!' | '.' | ',' | ':' | '*' | '_' | '~' | '\'' | '"') {
            end = prev_pos;
            continue;
        }
        if c == ')' {
            let span = bytes.get(i..end).unwrap_or_default();
            let mut open = 0usize;
            let mut close = 0usize;
            for &x in span {
                if x == b'(' {
                    open = open.saturating_add(1);
                } else if x == b')' {
                    close = close.saturating_add(1);
                }
            }
            if close > open {
                end = prev_pos;
                continue;
            }
        }
        if c == ';' && prev_pos > start {
            let mut k = prev_pos;
            while k > start {
                let Some((kp, kc)) = prev_char_pos(s, k) else { break };
                if is_alnum(Some(kc)) {
                    k = kp;
                } else {
                    break;
                }
            }
            if let Some((amp_pos, '&')) = prev_char_pos(s, k)
                && amp_pos >= start
            {
                end = amp_pos;
                continue;
            }
        }
        break;
    }
    if end <= start {
        return None;
    }
    Some((prefix, end.saturating_sub(i)))
}

/// An email at "@" position `i`: the local part is the tail of the pending text. Returns
/// `(local_byte_len, domain_byte_len_from_at)`.
pub(crate) fn email_autolink(s: &str, i: usize, tail: &str) -> Option<(usize, usize)> {
    let mut k = tail.len();
    while let Some((p, c)) = prev_char_pos(tail, k) {
        if is_alnum(Some(c)) || matches!(c, '.' | '-' | '_' | '+') {
            k = p;
        } else {
            break;
        }
    }
    let local_bytes = tail.len().saturating_sub(k);
    if local_bytes == 0 {
        return None;
    }
    if let Some((_, c)) = prev_char_pos(tail, k)
        && !(is_ws(c) || c == '(')
    {
        return None;
    }
    let bytes = s.as_bytes();
    let from = i.saturating_add(1);
    let mut j = from;
    while let Some(&b) = bytes.get(j) {
        if b < 0x80 {
            if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.') {
                j = j.saturating_add(1);
            } else {
                break;
            }
        } else if let Some(ch) = s.get(j..).and_then(|r| r.chars().next())
            && is_alnum(Some(ch))
        {
            j = j.saturating_add(ch.len_utf8());
        } else {
            break;
        }
    }
    while j > from && matches!(bytes.get(j.saturating_sub(1)), Some(&b'.' | &b'-' | &b'_')) {
        j = j.saturating_sub(1);
    }
    let domain = s.get(from..j).unwrap_or_default();
    if domain.is_ascii() {
        let db = domain.as_bytes();
        if find_byte(db, b'.').is_none() || db.first() == Some(&b'.') {
            return None;
        }
        let last = domain.split('.').rfind(|l| !l.is_empty())?;
        if find_byte(last.as_bytes(), b'_').is_some() || last.len() < 2 {
            return None;
        }
    } else {
        let g = graphemes(domain);
        if !g.contains(&".") || g.first() == Some(&".") {
            return None;
        }
        let last = g.split(|x| *x == ".").rfind(|l| !l.is_empty())?;
        if last.contains(&"_") || last.len() < 2 {
            return None;
        }
    }
    Some((local_bytes, j.saturating_sub(i)))
}

/// `(dest "title")` after "]": `(dest, byte index after ")")`. Borrows `dest` when unescaped.
pub(crate) fn inline_link_tail(s: &str, i: usize) -> Option<(Cow<'_, str>, usize)> {
    let bytes = s.as_bytes();
    if bytes.get(i) != Some(&b'(') {
        return None;
    }
    let mut j = i.saturating_add(1);
    let skip_ws = |j: &mut usize| {
        while matches!(bytes.get(*j), Some(&b' ' | &b'\t' | &b'\n')) {
            *j = j.saturating_add(1);
        }
    };
    let escaped = |j: usize| -> Option<u8> {
        if bytes.get(j) == Some(&b'\\') {
            bytes
                .get(j.saturating_add(1))
                .copied()
                .filter(|&nb| nb < 0x80 && is_ascii_punct_byte(nb))
        } else {
            None
        }
    };
    skip_ws(&mut j);
    let dest: Cow<'_, str>;
    if bytes.get(j) == Some(&b'<') {
        j = j.saturating_add(1);
        let dest_start = j;
        let mut owned: Option<String> = None;
        while let Some(&b) = bytes.get(j) {
            if b == b'>' || b == b'\n' {
                break;
            }
            if let Some(nb) = escaped(j) {
                let buf = owned
                    .get_or_insert_with(|| s.get(dest_start..j).unwrap_or_default().to_owned());
                buf.push(char::from(nb));
                j = j.saturating_add(2);
                continue;
            }
            if let Some(buf) = owned.as_mut() {
                if b < 0x80 {
                    buf.push(char::from(b));
                    j = j.saturating_add(1);
                } else if let Some(ch) = s.get(j..).and_then(|r| r.chars().next()) {
                    buf.push(ch);
                    j = j.saturating_add(ch.len_utf8());
                } else {
                    break;
                }
            } else {
                j = j.saturating_add(1);
            }
        }
        if bytes.get(j) != Some(&b'>') {
            return None;
        }
        dest = match owned {
            Some(o) => Cow::Owned(o),
            None => Cow::Borrowed(s.get(dest_start..j).unwrap_or_default()),
        };
        j = j.saturating_add(1);
    } else {
        let dest_start = j;
        let mut owned: Option<String> = None;
        let mut depth = 0usize;
        while let Some(&b) = bytes.get(j) {
            if b < 0x80 {
                if b < 32 || is_ascii_ws_byte(b) {
                    break;
                }
                if let Some(nb) = escaped(j) {
                    let buf = owned
                        .get_or_insert_with(|| s.get(dest_start..j).unwrap_or_default().to_owned());
                    buf.push(char::from(nb));
                    j = j.saturating_add(2);
                    continue;
                }
                if b == b'(' {
                    depth = depth.saturating_add(1);
                } else if b == b')' {
                    if depth == 0 {
                        break;
                    }
                    depth = depth.saturating_sub(1);
                }
                if let Some(buf) = owned.as_mut() {
                    buf.push(char::from(b));
                }
                j = j.saturating_add(1);
            } else if let Some(ch) = s.get(j..).and_then(|r| r.chars().next()) {
                if is_ws(ch) {
                    break;
                }
                if let Some(buf) = owned.as_mut() {
                    buf.push(ch);
                }
                j = j.saturating_add(ch.len_utf8());
            } else {
                break;
            }
        }
        if depth != 0 {
            return None;
        }
        dest = match owned {
            Some(o) => Cow::Owned(o),
            None => Cow::Borrowed(s.get(dest_start..j).unwrap_or_default()),
        };
    }
    skip_ws(&mut j);
    let q = match bytes.get(j) {
        Some(&b'"') => Some(b'"'),
        Some(&b'\'') => Some(b'\''),
        Some(&b'(') => Some(b')'),
        _ => None,
    };
    if let Some(q) = q {
        j = j.saturating_add(1);
        while let Some(&b) = bytes.get(j) {
            if b == q {
                break;
            }
            if escaped(j).is_some() {
                j = j.saturating_add(2);
            } else {
                j = j.saturating_add(1);
            }
        }
        bytes.get(j)?;
        j = j.saturating_add(1);
        skip_ws(&mut j);
    }
    if bytes.get(j) != Some(&b')') {
        return None;
    }
    Some((dest, j.saturating_add(1)))
}

/// Backslash escapes of ASCII punctuation removed.
pub(crate) fn unescape(s: &str) -> String {
    if find_byte(s.as_bytes(), b'\\').is_none() {
        return s.to_owned();
    }
    let bytes = s.as_bytes();
    let mut out = String::with_capacity(s.len());
    let mut i = 0usize;
    let mut seg_start = 0usize;
    while let Some(&b) = bytes.get(i) {
        if b == b'\\'
            && let Some(&nb) = bytes.get(i.saturating_add(1))
            && nb < 0x80
            && is_ascii_punct_byte(nb)
        {
            out.push_str(s.get(seg_start..i).unwrap_or_default());
            out.push(char::from(nb));
            i = i.saturating_add(2);
            seg_start = i;
        } else {
            i = i.saturating_add(1);
        }
    }
    out.push_str(s.get(seg_start..).unwrap_or_default());
    out
}
