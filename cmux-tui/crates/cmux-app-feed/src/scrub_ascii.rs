//! Pure-ASCII zero-regex secret scanner and replacer for [`crate::text::scrub`].
//!
//! All 13 secret patterns are deterministic on pure ASCII (`< 0x80`): scanning anchor bytes via a
//! pair of 64-bit bitmasks avoids `Regex` engine setup, thread-local pool contention, and DFA
//! stepping on both clean and secret-bearing ASCII inputs, while non-ASCII inputs fall back to the
//! Unicode-aware `regex` patterns in [`crate::text`].

use std::borrow::Cow;

use crate::text::MARKER;

const LO_ANCHOR: u64 = (1u64 << b'-') | (1u64 << b':') | (1u64 << b'=');
const HI_ANCHOR: u64 = 1u64
    | (1u64 << (b'B' - 64))
    | (1u64 << (b'I' - 64))
    | (1u64 << (b'J' - 64))
    | (1u64 << (b'_' - 64))
    | (1u64 << (b'b' - 64));

#[inline(always)]
const fn is_anchor_byte(b: u8) -> bool {
    let mask = if b < 64 { LO_ANCHOR } else { HI_ANCHOR };
    ((mask >> (b & 63)) & 1) != 0
}

#[inline(always)]
const fn is_ascii_word(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

#[inline(always)]
const fn is_ascii_space(b: u8) -> bool {
    matches!(b, b' ' | b'\t' | b'\n' | b'\r' | 0x0B | 0x0C)
}

#[inline(always)]
const fn is_b64url(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_' || b == b'-'
}

#[inline(always)]
const fn is_key_char(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_' || b == b'.' || b == b'-'
}

#[inline(always)]
const fn is_val_char(b: u8) -> bool {
    !is_ascii_space(b) && !matches!(b, b'"' | b'\'' | b',' | b';')
}

#[inline(always)]
const fn is_scheme_rest(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'+' | b'.' | b'-')
}

#[inline(always)]
fn word_boundary_before(bytes: &[u8], pos: usize) -> bool {
    pos == 0 || bytes.get(pos - 1).is_none_or(|&b| !is_ascii_word(b))
}

#[inline(always)]
fn word_boundary_after(bytes: &[u8], pos: usize) -> bool {
    bytes.get(pos).is_none_or(|&b| !is_ascii_word(b))
}

#[inline(always)]
fn take_while_from(bytes: &[u8], mut i: usize, pred: fn(u8) -> bool) -> usize {
    while let Some(&b) = bytes.get(i) {
        if !pred(b) {
            break;
        }
        i += 1;
    }
    i
}

#[inline(always)]
fn eq_ci(slice: &[u8], lower: &[u8]) -> bool {
    slice.len() == lower.len()
        && slice.iter().zip(lower.iter()).all(|(&a, &b)| a.to_ascii_lowercase() == b)
}

/// Checks if an ASCII `[A-Za-z0-9_.-]+` key word contains any of `VALUED`'s secret stems
/// (case-insensitive): `api[_-]?key`, `token`, `secret`, `passw(?:or)?d`, `pwd`, `credential`,
/// `auth`.
#[inline]
fn key_has_secret_stem(word: &[u8]) -> bool {
    if word.len() < 3 {
        return false;
    }
    let len = word.len();
    for (i, &b) in word.iter().enumerate() {
        let rem = len - i;
        if rem < 3 {
            break;
        }
        let next = word.get(i + 1).copied().unwrap_or(0) | 0x20;
        match b | 0x20 {
            b'a' => {
                if next == b'u' && rem >= 4 && eq_ci(word.get(i..i + 4).unwrap_or(&[]), b"auth") {
                    return true;
                }
                if next == b'p'
                    && rem >= 6
                    && (word.get(i + 2).copied().unwrap_or(0) | 0x20) == b'i'
                {
                    let after = word.get(i + 3..).unwrap_or(&[]);
                    if after.len() >= 3 && eq_ci(after.get(..3).unwrap_or(&[]), b"key") {
                        return true;
                    }
                    if matches!(after.first(), Some(b'_' | b'-'))
                        && after.len() >= 4
                        && eq_ci(after.get(1..4).unwrap_or(&[]), b"key")
                    {
                        return true;
                    }
                }
            }
            b't' if next == b'o'
                && rem >= 5
                && eq_ci(word.get(i..i + 5).unwrap_or(&[]), b"token") =>
            {
                return true;
            }
            b's' if next == b'e'
                && rem >= 6
                && eq_ci(word.get(i..i + 6).unwrap_or(&[]), b"secret") =>
            {
                return true;
            }
            b'p' => {
                if next == b'w' && (word.get(i + 2).copied().unwrap_or(0) | 0x20) == b'd' {
                    return true;
                }
                if next == b'a' && rem >= 6 && eq_ci(word.get(i..i + 5).unwrap_or(&[]), b"passw") {
                    let after = word.get(i + 5..).unwrap_or(&[]);
                    if after.first().is_some_and(|&c| (c | 0x20) == b'd') {
                        return true;
                    }
                    if after.len() >= 3 && eq_ci(after.get(..3).unwrap_or(&[]), b"ord") {
                        return true;
                    }
                }
            }
            b'c' if next == b'r'
                && rem >= 10
                && eq_ci(word.get(i..i + 10).unwrap_or(&[]), b"credential") =>
            {
                return true;
            }
            _ => {}
        }
    }
    false
}

/// Checks if a `VALUED` match exists anchored at separator `:` or `=` at `sep`, starting at or
/// after `min_start`. Returns `Some((val_start, val_end))` for the secret value span to replace.
#[inline]
fn match_valued_at(bytes: &[u8], sep: usize, min_start: usize) -> Option<(usize, usize)> {
    let mut k_end = sep;
    while k_end > min_start && bytes.get(k_end - 1).is_some_and(|&b| is_ascii_space(b)) {
        k_end -= 1;
    }
    if k_end > min_start && bytes.get(k_end - 1).is_some_and(|&b| b == b'"' || b == b'\'') {
        k_end -= 1;
    }
    let mut k_start = k_end;
    while k_start > min_start && bytes.get(k_start - 1).is_some_and(|&b| is_key_char(b)) {
        k_start -= 1;
    }
    if k_end.saturating_sub(k_start) < 3 {
        return None;
    }
    let key = bytes.get(k_start..k_end)?;
    if !key_has_secret_stem(key) {
        return None;
    }
    if k_start == min_start
        && min_start > 0
        && bytes.get(min_start - 1).is_some_and(|&b| is_ascii_word(b))
    {
        let mut s = min_start;
        while s < k_end && bytes.get(s).is_some_and(|&b| is_ascii_word(b)) {
            s += 1;
        }
        let sub = bytes.get(s..k_end)?;
        if !key_has_secret_stem(sub) {
            return None;
        }
    }
    let mut v_start = sep + 1;
    while bytes.get(v_start).is_some_and(|&b| is_ascii_space(b)) {
        v_start += 1;
    }
    if bytes.get(v_start).is_some_and(|&b| b == b'"' || b == b'\'') {
        v_start += 1;
    }
    let v_end = take_while_from(bytes, v_start, is_val_char);
    if v_end.saturating_sub(v_start) >= 4 { Some((v_start, v_end)) } else { None }
}

/// Checks if a `BEARER` match starts at `pos` (`b` or `B`).
/// Returns `Some((val_start, val_end))` for the secret value span to replace with `MARKER`.
#[inline]
fn match_bearer_at(bytes: &[u8], pos: usize) -> Option<(usize, usize)> {
    let second = bytes.get(pos + 1).copied()? | 0x20;
    let kw_len = if second == b'e' {
        if !eq_ci(bytes.get(pos..pos + 6)?, b"bearer") {
            return None;
        }
        6
    } else if second == b'a' {
        if !eq_ci(bytes.get(pos..pos + 5)?, b"basic") {
            return None;
        }
        5
    } else {
        return None;
    };
    if !word_boundary_before(bytes, pos) {
        return None;
    }
    let after_kw = pos + kw_len;
    if !bytes.get(after_kw).is_some_and(|&b| is_ascii_space(b)) {
        return None;
    }
    let v_start = take_while_from(bytes, after_kw + 1, is_ascii_space);
    let v_end = take_while_from(bytes, v_start, is_val_char);
    if v_end.saturating_sub(v_start) >= 4 { Some((v_start, v_end)) } else { None }
}

/// Checks if a URL credential (`(?i)\b[a-z][a-z0-9+.-]*://[^\s/:@]+:[^\s/@]+@`) ends at `@` (`at`).
fn match_url_cred_at(bytes: &[u8], at: usize) -> Option<(usize, usize)> {
    let mut i = at;
    let mut scheme_colon = None;
    while i > 0 {
        let b = bytes.get(i - 1).copied()?;
        if is_ascii_space(b) || b == b'@' {
            break;
        }
        if b == b'/' {
            if i >= 3 && bytes.get(i - 3..i) == Some(b"://") {
                scheme_colon = Some(i - 3);
            }
            break;
        }
        i -= 1;
    }
    let scheme_colon = scheme_colon?;
    let user_start = scheme_colon + 3;
    let first_colon =
        bytes.get(user_start..at)?.iter().position(|&b| b == b':').map(|o| user_start + o)?;
    if first_colon == user_start || first_colon + 1 >= at {
        return None;
    }
    let mut s = scheme_colon;
    while s > 0 && bytes.get(s - 1).is_some_and(|&b| is_scheme_rest(b)) {
        s -= 1;
    }
    while s < scheme_colon {
        let b = bytes.get(s).copied()?;
        if b.is_ascii_alphabetic() && word_boundary_before(bytes, s) {
            return Some((s, at + 1));
        }
        s += 1;
    }
    None
}

#[inline]
fn match_jwt_end(bytes: &[u8], after_eyj: usize) -> Option<usize> {
    let seg1_end = take_while_from(bytes, after_eyj, is_b64url);
    if seg1_end.saturating_sub(after_eyj) < 8 || bytes.get(seg1_end) != Some(&b'.') {
        return None;
    }
    let seg2_start = seg1_end + 1;
    let seg2_end = take_while_from(bytes, seg2_start, is_b64url);
    if seg2_end.saturating_sub(seg2_start) < 8 || bytes.get(seg2_end) != Some(&b'.') {
        return None;
    }
    let seg3_start = seg2_end + 1;
    let seg3_end = take_while_from(bytes, seg3_start, is_b64url);
    if seg3_end.saturating_sub(seg3_start) >= 8 { Some(seg3_end) } else { None }
}

#[inline]
fn match_aws_end(bytes: &[u8], after_prefix: usize) -> Option<usize> {
    let end = after_prefix + 16;
    let body = bytes.get(after_prefix..end)?;
    if body.iter().all(|&b| b.is_ascii_digit() || b.is_ascii_uppercase())
        && word_boundary_after(bytes, end)
    {
        Some(end)
    } else {
        None
    }
}

/// Fast single-pass scan over pure-ASCII `bytes` returning the exact 13-bit mask of patterns
/// (`0..11` = `WHOLE`, `11` = `BEARER`, `12` = `VALUED`) that actually match.
pub(crate) fn scan_mask(bytes: &[u8]) -> u16 {
    let mut mask = 0u16;
    for (i, &b) in bytes.iter().enumerate() {
        if !is_anchor_byte(b) {
            continue;
        }
        match b {
            b'-' => {
                if (mask & (1 << 0)) == 0
                    && bytes.get(i + 1) == Some(&b'-')
                    && bytes.get(i..i + 11) == Some(b"-----BEGIN ")
                {
                    mask |= 1 << 0;
                }
                match bytes.get(i.wrapping_sub(1)) {
                    Some(b'k')
                        if (mask & (1 << 2)) == 0
                            && i >= 2
                            && matches!(bytes.get(i - 2), Some(b's' | b'p' | b'r'))
                            && word_boundary_before(bytes, i - 2)
                            && take_while_from(bytes, i + 1, is_b64url) >= i + 17 =>
                    {
                        mask |= 1 << 2;
                    }
                    Some(b't')
                        if (mask & (1 << 5)) == 0
                            && i >= 5
                            && bytes.get(i - 5..i) == Some(b"glpat")
                            && word_boundary_before(bytes, i - 5)
                            && take_while_from(bytes, i + 1, is_b64url) >= i + 17 =>
                    {
                        mask |= 1 << 5;
                    }
                    Some(b'a' | b'b' | b'p' | b'o' | b's' | b'r')
                        if (mask & (1 << 6)) == 0
                            && i >= 4
                            && bytes.get(i - 4..i - 1) == Some(b"xox")
                            && word_boundary_before(bytes, i - 4)
                            && take_while_from(bytes, i + 1, |c| {
                                c.is_ascii_alphanumeric() || c == b'-'
                            }) >= i + 11 =>
                    {
                        mask |= 1 << 6;
                    }
                    _ => {}
                }
            }
            b'_' => match bytes.get(i.wrapping_sub(1)) {
                Some(b'p' | b'o' | b's' | b'u' | b'r')
                    if (mask & (1 << 3)) == 0
                        && i >= 3
                        && bytes.get(i - 3..i - 1) == Some(b"gh")
                        && word_boundary_before(bytes, i - 3)
                        && take_while_from(bytes, i + 1, |c| c.is_ascii_alphanumeric())
                            >= i + 21 =>
                {
                    mask |= 1 << 3;
                }
                Some(b't')
                    if (mask & (1 << 4)) == 0
                        && i >= 10
                        && bytes.get(i - 10..i) == Some(b"github_pat")
                        && word_boundary_before(bytes, i - 10)
                        && take_while_from(bytes, i + 1, is_ascii_word) >= i + 21 =>
                {
                    mask |= 1 << 4;
                }
                Some(b'm')
                    if (mask & (1 << 9)) == 0
                        && i >= 3
                        && bytes.get(i - 3..i) == Some(b"npm")
                        && word_boundary_before(bytes, i - 3)
                        && take_while_from(bytes, i + 1, |c| c.is_ascii_alphanumeric())
                            >= i + 31 =>
                {
                    mask |= 1 << 9;
                }
                _ => {}
            },
            b'J' if (mask & (1 << 1)) == 0
                && i >= 2
                && bytes.get(i - 2..i) == Some(b"ey")
                && word_boundary_before(bytes, i - 2)
                && match_jwt_end(bytes, i + 1).is_some() =>
            {
                mask |= 1 << 1;
            }
            b'I' => {
                if (mask & (1 << 7)) == 0
                    && i >= 2
                    && bytes.get(i + 1) == Some(&b'A')
                    && bytes.get(i - 2) == Some(&b'A')
                    && matches!(bytes.get(i - 1), Some(b'K' | b'S'))
                    && word_boundary_before(bytes, i - 2)
                    && match_aws_end(bytes, i + 2).is_some()
                {
                    mask |= 1 << 7;
                }
                if (mask & (1 << 8)) == 0
                    && i >= 1
                    && bytes.get(i - 1) == Some(&b'A')
                    && bytes.get(i + 1..i + 3) == Some(b"za")
                    && word_boundary_before(bytes, i - 1)
                    && take_while_from(bytes, i + 3, is_b64url) >= i + 33
                {
                    mask |= 1 << 8;
                }
            }
            b'@' if (mask & (1 << 10)) == 0 && match_url_cred_at(bytes, i).is_some() => {
                mask |= 1 << 10;
            }
            b'b' | b'B' if (mask & (1 << 11)) == 0 && match_bearer_at(bytes, i).is_some() => {
                mask |= 1 << 11;
            }
            b':' | b'=' if (mask & (1 << 12)) == 0 && match_valued_at(bytes, i, 0).is_some() => {
                mask |= 1 << 12;
            }
            _ => {}
        }
    }
    mask
}

/// Replaces all non-overlapping spans returned by `find_next(bytes, from) -> Option<(start, end)>`
/// with `MARKER`.
fn replace_spans<'a, F>(input: Cow<'a, str>, mut find_next: F) -> Cow<'a, str>
where
    F: FnMut(&[u8], usize) -> Option<(usize, usize)>,
{
    let bytes = input.as_bytes();
    let Some((first_start, first_end)) = find_next(bytes, 0) else {
        return input;
    };
    let mut out = String::with_capacity(input.len());
    if let Some(head) = input.get(..first_start) {
        out.push_str(head);
    }
    out.push_str(MARKER);
    let mut pos = first_end;
    while let Some((start, end)) = find_next(bytes, pos) {
        if let Some(mid) = input.get(pos..start) {
            out.push_str(mid);
        }
        out.push_str(MARKER);
        pos = end;
    }
    if let Some(tail) = input.get(pos..) {
        out.push_str(tail);
    }
    Cow::Owned(out)
}

/// Applies pure-ASCII direct replacement for pattern index `1..=12`.
pub(crate) fn apply_pattern<'a>(out: Cow<'a, str>, idx: usize) -> Cow<'a, str> {
    match idx {
        1 => replace_spans(out, |bytes, from| {
            let mut i = from;
            while i + 2 < bytes.len() {
                if bytes.get(i..i + 3) == Some(b"eyJ")
                    && word_boundary_before(bytes, i)
                    && let Some(end) = match_jwt_end(bytes, i + 3)
                {
                    return Some((i, end));
                }
                i += 1;
            }
            None
        }),
        2 => replace_spans(out, |bytes, from| {
            let mut i = from.max(2);
            while i < bytes.len() {
                if bytes.get(i) == Some(&b'-')
                    && bytes.get(i - 1) == Some(&b'k')
                    && matches!(bytes.get(i - 2), Some(b's' | b'p' | b'r'))
                    && i - 2 >= from
                    && word_boundary_before(bytes, i - 2)
                {
                    let end = take_while_from(bytes, i + 1, is_b64url);
                    if end >= i + 17 {
                        return Some((i - 2, end));
                    }
                }
                i += 1;
            }
            None
        }),
        3 => replace_spans(out, |bytes, from| {
            let mut i = from.max(3);
            while i < bytes.len() {
                if bytes.get(i) == Some(&b'_')
                    && matches!(bytes.get(i - 1), Some(b'p' | b'o' | b's' | b'u' | b'r'))
                    && bytes.get(i - 3..i - 1) == Some(b"gh")
                    && i - 3 >= from
                    && word_boundary_before(bytes, i - 3)
                {
                    let end = take_while_from(bytes, i + 1, |c| c.is_ascii_alphanumeric());
                    if end >= i + 21 {
                        return Some((i - 3, end));
                    }
                }
                i += 1;
            }
            None
        }),
        4 => replace_spans(out, |bytes, from| {
            let mut i = from.max(10);
            while i < bytes.len() {
                if bytes.get(i) == Some(&b'_')
                    && i - 10 >= from
                    && bytes.get(i - 10..i) == Some(b"github_pat")
                    && word_boundary_before(bytes, i - 10)
                {
                    let end = take_while_from(bytes, i + 1, is_ascii_word);
                    if end >= i + 21 {
                        return Some((i - 10, end));
                    }
                }
                i += 1;
            }
            None
        }),
        5 => replace_spans(out, |bytes, from| {
            let mut i = from.max(5);
            while i < bytes.len() {
                if bytes.get(i) == Some(&b'-')
                    && i - 5 >= from
                    && bytes.get(i - 5..i) == Some(b"glpat")
                    && word_boundary_before(bytes, i - 5)
                {
                    let end = take_while_from(bytes, i + 1, is_b64url);
                    if end >= i + 17 {
                        return Some((i - 5, end));
                    }
                }
                i += 1;
            }
            None
        }),
        6 => replace_spans(out, |bytes, from| {
            let mut i = from.max(4);
            while i < bytes.len() {
                if bytes.get(i) == Some(&b'-')
                    && i - 4 >= from
                    && matches!(bytes.get(i - 1), Some(b'a' | b'b' | b'p' | b'o' | b's' | b'r'))
                    && bytes.get(i - 4..i - 1) == Some(b"xox")
                    && word_boundary_before(bytes, i - 4)
                {
                    let end =
                        take_while_from(bytes, i + 1, |c| c.is_ascii_alphanumeric() || c == b'-');
                    if end >= i + 11 {
                        return Some((i - 4, end));
                    }
                }
                i += 1;
            }
            None
        }),
        7 => replace_spans(out, |bytes, from| {
            let mut i = from.max(2);
            while i < bytes.len() {
                if bytes.get(i) == Some(&b'I')
                    && i - 2 >= from
                    && bytes.get(i - 2) == Some(&b'A')
                    && matches!(bytes.get(i - 1), Some(b'K' | b'S'))
                    && bytes.get(i + 1) == Some(&b'A')
                    && word_boundary_before(bytes, i - 2)
                    && let Some(end) = match_aws_end(bytes, i + 2)
                {
                    return Some((i - 2, end));
                }
                i += 1;
            }
            None
        }),
        8 => replace_spans(out, |bytes, from| {
            let mut i = from.max(1);
            while i < bytes.len() {
                if bytes.get(i) == Some(&b'I')
                    && i > from
                    && bytes.get(i - 1) == Some(&b'A')
                    && bytes.get(i + 1..i + 3) == Some(b"za")
                    && word_boundary_before(bytes, i - 1)
                {
                    let end = take_while_from(bytes, i + 3, is_b64url);
                    if end >= i + 33 {
                        return Some((i - 1, end));
                    }
                }
                i += 1;
            }
            None
        }),
        9 => replace_spans(out, |bytes, from| {
            let mut i = from.max(3);
            while i < bytes.len() {
                if bytes.get(i) == Some(&b'_')
                    && i - 3 >= from
                    && bytes.get(i - 3..i) == Some(b"npm")
                    && word_boundary_before(bytes, i - 3)
                {
                    let end = take_while_from(bytes, i + 1, |c| c.is_ascii_alphanumeric());
                    if end >= i + 31 {
                        return Some((i - 3, end));
                    }
                }
                i += 1;
            }
            None
        }),
        10 => replace_spans(out, |bytes, from| {
            let mut i = from;
            while i < bytes.len() {
                if bytes.get(i) == Some(&b'@')
                    && let Some((start, end)) = match_url_cred_at(bytes, i)
                    && start >= from
                {
                    return Some((start, end));
                }
                i += 1;
            }
            None
        }),
        11 => replace_spans(out, |bytes, from| {
            let mut i = from;
            while i < bytes.len() {
                if matches!(bytes.get(i), Some(b'b' | b'B'))
                    && let Some(span) = match_bearer_at(bytes, i)
                {
                    return Some(span);
                }
                i += 1;
            }
            None
        }),
        12 => replace_spans(out, |bytes, from| {
            let mut i = from;
            while i < bytes.len() {
                if matches!(bytes.get(i), Some(b':' | b'='))
                    && let Some(span) = match_valued_at(bytes, i, from)
                {
                    return Some(span);
                }
                i += 1;
            }
            None
        }),
        _ => out,
    }
}
