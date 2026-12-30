//! Pure safe-Rust byte matchers replacing hot-path regexes in [`super::secret_scan`]:
//! `sensitive_field_name`, `is_hex_or_uuid`, `is_placeholder_bytes`, `find_data_uris`,
//! and the six `cmux-*` secret rules (`cmux-private-key`, `cmux-auth-header`, `cmux-bearer`,
//! `cmux-api-key-header`, `cmux-url-credentials`, `cmux-assignment`).

use std::ops::Range;
use std::sync::LazyLock;

use memchr::{memchr, memchr2, memmem};

/// ASCII `\s` in `regex::bytes` with `.unicode(false)`: `[\t\n\x0B\x0C\r ]`.
#[inline]
pub(super) const fn is_regex_space(b: u8) -> bool {
    matches!(b, b'\t'..=b'\r' | b' ')
}

/// ASCII `\w` in `regex::bytes` with `.unicode(false)`: `[A-Za-z0-9_]`.
#[inline]
pub(super) const fn is_ascii_word(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

/// ASCII `\b` boundary at `pos` inside `bytes`.
#[inline]
pub(super) fn is_word_boundary(bytes: &[u8], pos: usize) -> bool {
    let before = pos.checked_sub(1).and_then(|i| bytes.get(i)).is_some_and(|&b| is_ascii_word(b));
    let after = bytes.get(pos).is_some_and(|&b| is_ascii_word(b));
    before != after
}

/// Compares 4 bytes ASCII-case-insensitively against a 4-byte all-lowercase ASCII literal.
/// For any lowercase ASCII letter `c` (`0x61..=0x7A`), `(b | 0x20) == c` holds iff `b` is `c`
/// or its uppercase counterpart (`c - 0x20`); no other `u8` value can match.
#[inline]
pub(super) fn eq_ci_4(slice: &[u8], lit: &[u8; 4]) -> bool {
    let Some(chunk) = slice.get(..4) else { return false };
    let Ok(arr): Result<[u8; 4], _> = chunk.try_into() else { return false };
    (u32::from_ne_bytes(arr) | 0x2020_2020) == u32::from_ne_bytes(*lit)
}

/// Compares 8 bytes ASCII-case-insensitively against an 8-byte all-lowercase ASCII literal.
#[inline]
pub(super) fn eq_ci_8(slice: &[u8], lit: &[u8; 8]) -> bool {
    let Some(chunk) = slice.get(..8) else { return false };
    let Ok(arr): Result<[u8; 8], _> = chunk.try_into() else { return false };
    (u64::from_ne_bytes(arr) | 0x2020_2020_2020_2020) == u64::from_ne_bytes(*lit)
}

/// Zero-regex scanner for `data:[A-Za-z]+/[A-Za-z0-9.+-]+;base64,[A-Za-z0-9+/=]+`.
pub(super) fn find_data_uris(bytes: &[u8]) -> Vec<Range<usize>> {
    static FINDER: LazyLock<memmem::Finder<'static>> =
        LazyLock::new(|| memmem::Finder::new(b"data:"));
    let mut out = Vec::new();
    let mut pos = 0usize;
    while let Some(rest) = bytes.get(pos..)
        && let Some(off) = FINDER.find(rest)
    {
        let start = pos.wrapping_add(off);
        let mut i = start.wrapping_add(5);
        let type_start = i;
        while bytes.get(i).is_some_and(u8::is_ascii_alphabetic) {
            i = i.wrapping_add(1);
        }
        if i == type_start || bytes.get(i) != Some(&b'/') {
            pos = start.wrapping_add(5);
            continue;
        }
        i = i.wrapping_add(1);
        let sub_start = i;
        while bytes
            .get(i)
            .is_some_and(|&b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'+' | b'-'))
        {
            i = i.wrapping_add(1);
        }
        if i == sub_start || !bytes.get(i..).is_some_and(|s| s.starts_with(b";base64,")) {
            pos = start.wrapping_add(5);
            continue;
        }
        i = i.wrapping_add(8);
        let b64_start = i;
        while bytes
            .get(i)
            .is_some_and(|&b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'/' | b'='))
        {
            i = i.wrapping_add(1);
        }
        if i > b64_start {
            out.push(start..i);
            pos = i;
        } else {
            pos = start.wrapping_add(5);
        }
    }
    out
}

/// Checks `[A-Z0-9 ]*PRIVATE KEY-----` starting at `at`, returning the end offset if matched.
fn match_private_key_tail(bytes: &[u8], mut i: usize) -> Option<usize> {
    let suffix = b"PRIVATE KEY-----";
    while let Some(tail) = bytes.get(i..) {
        if tail.starts_with(suffix) {
            return Some(i.wrapping_add(suffix.len()));
        }
        match tail.first().copied() {
            Some(b) if b.is_ascii_uppercase() || b.is_ascii_digit() || b == b' ' => {
                i = i.wrapping_add(1);
            }
            _ => return None,
        }
    }
    None
}

/// Zero-regex scanner for `cmux-private-key`:
/// `-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----(?s:.*?)(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|\z)`
pub(super) fn find_cmux_private_keys(
    bytes: &[u8],
    mut on_match: impl FnMut(Range<usize>, Range<usize>),
) {
    static BEGIN: LazyLock<memmem::Finder<'static>> =
        LazyLock::new(|| memmem::Finder::new(b"-----BEGIN "));
    static END: LazyLock<memmem::Finder<'static>> =
        LazyLock::new(|| memmem::Finder::new(b"-----END "));
    let mut pos = 0usize;
    while let Some(rest) = bytes.get(pos..)
        && let Some(off) = BEGIN.find(rest)
    {
        let start = pos.wrapping_add(off);
        let Some(after_begin) = match_private_key_tail(bytes, start.wrapping_add(11)) else {
            pos = start.wrapping_add(11);
            continue;
        };
        let mut search = after_begin;
        let mut end = bytes.len();
        while let Some(tail) = bytes.get(search..)
            && let Some(eoff) = END.find(tail)
        {
            let estart = search.wrapping_add(eoff);
            if let Some(after_end) = match_private_key_tail(bytes, estart.wrapping_add(9)) {
                end = after_end;
                break;
            }
            search = estart.wrapping_add(9);
        }
        on_match(start..end, start..end);
        pos = end;
    }
}

/// Zero-regex scanner for `cmux-url-credentials`:
/// `\b[a-zA-Z][a-zA-Z0-9+.-]*://([^\s/?#@:]+:[^\s/?#@]+)@`
pub(super) fn find_cmux_url_credentials(
    bytes: &[u8],
    mut on_match: impl FnMut(Range<usize>, Range<usize>),
) {
    if memchr(b'@', bytes).is_none() {
        return;
    }
    static SCHEME_SEP: LazyLock<memmem::Finder<'static>> =
        LazyLock::new(|| memmem::Finder::new(b"://"));
    let mut min_pos = 0usize;
    let mut search = 0usize;
    while let Some(rest) = bytes.get(search..)
        && let Some(off) = SCHEME_SEP.find(rest)
    {
        let sep = search.wrapping_add(off);
        let mut back = sep;
        while back > min_pos
            && bytes
                .get(back.wrapping_sub(1))
                .is_some_and(|&b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'.' | b'-'))
        {
            back = back.wrapping_sub(1);
        }
        let mut scheme_start = None;
        let mut s = back;
        while s < sep {
            if bytes.get(s).is_some_and(u8::is_ascii_alphabetic) && is_word_boundary(bytes, s) {
                scheme_start = Some(s);
                break;
            }
            s = s.wrapping_add(1);
        }
        let Some(whole_start) = scheme_start else {
            search = sep.wrapping_add(3);
            continue;
        };
        let cred_start = sep.wrapping_add(3);
        let mut i = cred_start;
        while bytes
            .get(i)
            .is_some_and(|&b| !is_regex_space(b) && !matches!(b, b'/' | b'?' | b'#' | b'@' | b':'))
        {
            i = i.wrapping_add(1);
        }
        if i == cred_start || bytes.get(i) != Some(&b':') {
            search = sep.wrapping_add(3);
            continue;
        }
        i = i.wrapping_add(1);
        let pass_start = i;
        while bytes
            .get(i)
            .is_some_and(|&b| !is_regex_space(b) && !matches!(b, b'/' | b'?' | b'#' | b'@'))
        {
            i = i.wrapping_add(1);
        }
        if i > pass_start && bytes.get(i) == Some(&b'@') {
            let whole_end = i.wrapping_add(1);
            on_match(whole_start..whole_end, cred_start..i);
            min_pos = whole_end;
            search = whole_end;
        } else {
            search = sep.wrapping_add(3);
        }
    }
}

#[inline]
const fn is_header_token_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'~' | b'+' | b'/' | b'-')
}

/// Zero-regex scanner for `cmux-auth-header`:
/// `(?i)\b(?:proxy-)?authorization\s*[:=]\s*(?:bearer|basic|token|digest)\s+([A-Za-z0-9._~+/-]+=*)`
pub(super) fn find_cmux_auth_headers(
    bytes: &[u8],
    mut on_match: impl FnMut(Range<usize>, Range<usize>),
) {
    if memchr2(b':', b'=', bytes).is_none() {
        return;
    }
    let mut min_pos = 0usize;
    let mut pos = 0usize;
    while let Some(rest) = bytes.get(pos..)
        && let Some(off) = memchr2(b'a', b'A', rest)
    {
        let auth_start = pos.wrapping_add(off);
        let Some(tail) = bytes.get(auth_start..) else { break };
        if !tail.get(..13).is_some_and(|s| s.eq_ignore_ascii_case(b"authorization")) {
            pos = auth_start.wrapping_add(1);
            continue;
        }
        let whole_start = if auth_start >= min_pos.wrapping_add(6)
            && bytes
                .get(auth_start.wrapping_sub(6)..auth_start)
                .is_some_and(|p| p.eq_ignore_ascii_case(b"proxy-"))
            && is_word_boundary(bytes, auth_start.wrapping_sub(6))
        {
            auth_start.wrapping_sub(6)
        } else if is_word_boundary(bytes, auth_start) {
            auth_start
        } else {
            pos = auth_start.wrapping_add(1);
            continue;
        };
        let mut i = auth_start.wrapping_add(13);
        while bytes.get(i).is_some_and(|&b| is_regex_space(b)) {
            i = i.wrapping_add(1);
        }
        if !bytes.get(i).is_some_and(|&b| matches!(b, b':' | b'=')) {
            pos = auth_start.wrapping_add(1);
            continue;
        }
        i = i.wrapping_add(1);
        while bytes.get(i).is_some_and(|&b| is_regex_space(b)) {
            i = i.wrapping_add(1);
        }
        let scheme_len = if let Some(s) = bytes.get(i..) {
            if s.get(..6).is_some_and(|x| {
                x.eq_ignore_ascii_case(b"bearer") || x.eq_ignore_ascii_case(b"digest")
            }) {
                6
            } else if s.get(..5).is_some_and(|x| {
                x.eq_ignore_ascii_case(b"basic") || x.eq_ignore_ascii_case(b"token")
            }) {
                5
            } else {
                0
            }
        } else {
            0
        };
        if scheme_len == 0 {
            pos = auth_start.wrapping_add(1);
            continue;
        }
        i = i.wrapping_add(scheme_len);
        let sp_start = i;
        while bytes.get(i).is_some_and(|&b| is_regex_space(b)) {
            i = i.wrapping_add(1);
        }
        if i == sp_start {
            pos = auth_start.wrapping_add(1);
            continue;
        }
        let sec_start = i;
        while bytes.get(i).is_some_and(|&b| is_header_token_byte(b)) {
            i = i.wrapping_add(1);
        }
        if i == sec_start {
            pos = auth_start.wrapping_add(1);
            continue;
        }
        while bytes.get(i) == Some(&b'=') {
            i = i.wrapping_add(1);
        }
        on_match(whole_start..i, sec_start..i);
        min_pos = i;
        pos = i;
    }
}

/// Zero-regex scanner for `cmux-bearer`:
/// `(?i)\bbearer\s+([A-Za-z0-9._~+/-]{16,}=*)`
pub(super) fn find_cmux_bearers(
    bytes: &[u8],
    mut on_match: impl FnMut(Range<usize>, Range<usize>),
) {
    let mut pos = 0usize;
    while let Some(rest) = bytes.get(pos..)
        && let Some(off) = memchr2(b'b', b'B', rest)
    {
        let start = pos.wrapping_add(off);
        if !is_word_boundary(bytes, start)
            || !bytes
                .get(start..start.wrapping_add(6))
                .is_some_and(|s| s.eq_ignore_ascii_case(b"bearer"))
        {
            pos = start.wrapping_add(1);
            continue;
        }
        let mut i = start.wrapping_add(6);
        let sp_start = i;
        while bytes.get(i).is_some_and(|&b| is_regex_space(b)) {
            i = i.wrapping_add(1);
        }
        if i == sp_start {
            pos = start.wrapping_add(6);
            continue;
        }
        let sec_start = i;
        while bytes.get(i).is_some_and(|&b| is_header_token_byte(b)) {
            i = i.wrapping_add(1);
        }
        if i.wrapping_sub(sec_start) < 16 {
            pos = start.wrapping_add(6);
            continue;
        }
        while bytes.get(i) == Some(&b'=') {
            i = i.wrapping_add(1);
        }
        on_match(start..i, sec_start..i);
        pos = i;
    }
}

/// Zero-regex scanner for `cmux-api-key-header`:
/// `(?i)\b(?:x-api-key|api-key|x-auth-token)["']?\s*[:=]\s*["']?([A-Za-z0-9._~+/-]{8,})`
pub(super) fn find_cmux_api_key_headers(
    bytes: &[u8],
    mut on_match: impl FnMut(Range<usize>, Range<usize>),
) {
    if memchr2(b':', b'=', bytes).is_none() {
        return;
    }
    let mut pos = 0usize;
    while let Some(rest) = bytes.get(pos..) {
        let mut found = None;
        for (off, &b) in rest.iter().enumerate() {
            let low = b | 0x20;
            if low != b'x' && low != b'a' {
                continue;
            }
            let at = pos.wrapping_add(off);
            if !is_word_boundary(bytes, at) {
                continue;
            }
            let tail = bytes.get(at..).unwrap_or_default();
            let hlen = if low == b'x' {
                if tail.get(..9).is_some_and(|s| s.eq_ignore_ascii_case(b"x-api-key")) {
                    9
                } else if tail.get(..12).is_some_and(|s| s.eq_ignore_ascii_case(b"x-auth-token")) {
                    12
                } else {
                    0
                }
            } else if tail.get(..7).is_some_and(|s| s.eq_ignore_ascii_case(b"api-key")) {
                7
            } else {
                0
            };
            if hlen > 0 {
                found = Some((at, at.wrapping_add(hlen)));
                break;
            }
        }
        let Some((start, mut i)) = found else { break };
        if bytes.get(i).is_some_and(|&b| matches!(b, b'"' | b'\'')) {
            i = i.wrapping_add(1);
        }
        while bytes.get(i).is_some_and(|&b| is_regex_space(b)) {
            i = i.wrapping_add(1);
        }
        if !bytes.get(i).is_some_and(|&b| matches!(b, b':' | b'=')) {
            pos = start.wrapping_add(1);
            continue;
        }
        i = i.wrapping_add(1);
        while bytes.get(i).is_some_and(|&b| is_regex_space(b)) {
            i = i.wrapping_add(1);
        }
        if bytes.get(i).is_some_and(|&b| matches!(b, b'"' | b'\'')) {
            i = i.wrapping_add(1);
        }
        let sec_start = i;
        while bytes.get(i).is_some_and(|&b| is_header_token_byte(b)) {
            i = i.wrapping_add(1);
        }
        if i.wrapping_sub(sec_start) >= 8 {
            on_match(start..i, sec_start..i);
            pos = i;
        } else {
            pos = start.wrapping_add(1);
        }
    }
}

/// Checks `(?i)(?:api[_-]?key|secret|token|passw(?:or)?d|credentials?|private[_-]?key|access[_-]?key)`
/// inside an `[A-Za-z0-9_-]+` identifier slice.
fn contains_assignment_key(ident: &[u8]) -> bool {
    let len = ident.len();
    if len < 5 {
        return false;
    }
    let Some(scan) = ident.get(..len.wrapping_sub(4)) else { return false };
    for (i, &b) in scan.iter().enumerate() {
        let tail = ident.get(i..).unwrap_or_default();
        match b | 0x20 {
            b's' => {
                if let Some(r) = tail.get(1..)
                    && eq_ci_4(r, b"ecre")
                    && tail.get(5).is_some_and(|&x| (x | 0x20) == b't')
                {
                    return true;
                }
            }
            b't' => {
                if let Some(r) = tail.get(1..)
                    && eq_ci_4(r, b"oken")
                {
                    return true;
                }
            }
            b'p' => {
                if eq_ci_4(tail, b"pass") && tail.get(4).is_some_and(|&x| (x | 0x20) == b'w') {
                    if tail.get(5).is_some_and(|&x| (x | 0x20) == b'd')
                        || (tail.get(5).is_some_and(|&x| (x | 0x20) == b'o')
                            && tail.get(6).is_some_and(|&x| (x | 0x20) == b'r')
                            && tail.get(7).is_some_and(|&x| (x | 0x20) == b'd'))
                    {
                        return true;
                    }
                } else if eq_ci_4(tail, b"priv")
                    && tail.get(4..7).is_some_and(|s| s.eq_ignore_ascii_case(b"ate"))
                    && has_opt_sep_key(tail.get(7..).unwrap_or_default())
                {
                    return true;
                }
            }
            b'a' => {
                if tail.get(1..3).is_some_and(|s| s.eq_ignore_ascii_case(b"pi"))
                    && has_opt_sep_key(tail.get(3..).unwrap_or_default())
                {
                    return true;
                }
                if tail.get(1..6).is_some_and(|s| s.eq_ignore_ascii_case(b"ccess"))
                    && has_opt_sep_key(tail.get(6..).unwrap_or_default())
                {
                    return true;
                }
            }
            b'c' => {
                if let Some(r) = tail.get(1..)
                    && eq_ci_8(r, b"redentia")
                    && tail.get(9).is_some_and(|&x| (x | 0x20) == b'l')
                {
                    return true;
                }
            }
            _ => {}
        }
    }
    false
}

#[inline]
fn has_opt_sep_key(rest: &[u8]) -> bool {
    let rest = match rest.first() {
        Some(b'_' | b'-') => rest.get(1..).unwrap_or_default(),
        _ => rest,
    };
    rest.get(..3).is_some_and(|s| s.eq_ignore_ascii_case(b"key"))
}

/// Zero-regex scanner for `cmux-assignment`:
/// `(?i)\b[a-z0-9_-]*(?:ASSIGNMENT_KEY_PATTERN)[a-z0-9_-]*["']?\s*[=:]\s*(?:"([^"\s]{6,})"|'([^'\s]{6,})'|([^\s"',;]{6,}))`
pub(super) fn find_cmux_assignments(
    bytes: &[u8],
    mut on_match: impl FnMut(Range<usize>, Range<usize>),
) {
    let mut min_pos = 0usize;
    let mut scan = 0usize;
    while let Some(rest) = bytes.get(scan..)
        && let Some(off) = memchr2(b'=', b':', rest)
    {
        let sep = scan.wrapping_add(off);
        let mut id_end = sep;
        while id_end > min_pos
            && bytes.get(id_end.wrapping_sub(1)).is_some_and(|&b| is_regex_space(b))
        {
            id_end = id_end.wrapping_sub(1);
        }
        if id_end > min_pos
            && bytes.get(id_end.wrapping_sub(1)).is_some_and(|&b| matches!(b, b'"' | b'\''))
        {
            id_end = id_end.wrapping_sub(1);
        }
        let mut id_start = id_end;
        while id_start > min_pos
            && bytes.get(id_start.wrapping_sub(1)).is_some_and(|&b| is_ascii_word(b) || b == b'-')
        {
            id_start = id_start.wrapping_sub(1);
        }
        while id_start < id_end && !is_word_boundary(bytes, id_start) {
            id_start = id_start.wrapping_add(1);
        }
        let ident = bytes.get(id_start..id_end).unwrap_or_default();
        if !contains_assignment_key(ident) {
            scan = sep.wrapping_add(1);
            continue;
        }
        let mut i = sep.wrapping_add(1);
        while bytes.get(i).is_some_and(|&b| is_regex_space(b)) {
            i = i.wrapping_add(1);
        }
        let matched = match bytes.get(i).copied() {
            Some(q @ (b'"' | b'\'')) => {
                let sec_start = i.wrapping_add(1);
                let mut j = sec_start;
                while bytes.get(j).is_some_and(|&b| b != q && !is_regex_space(b)) {
                    j = j.wrapping_add(1);
                }
                if j.wrapping_sub(sec_start) >= 6 && bytes.get(j) == Some(&q) {
                    Some((j.wrapping_add(1), sec_start..j))
                } else {
                    None
                }
            }
            Some(_) => {
                let sec_start = i;
                let mut j = sec_start;
                while bytes.get(j).is_some_and(|&b| {
                    !is_regex_space(b) && !matches!(b, b'"' | b'\'' | b',' | b';')
                }) {
                    j = j.wrapping_add(1);
                }
                if j.wrapping_sub(sec_start) >= 6 { Some((j, sec_start..j)) } else { None }
            }
            None => None,
        };
        if let Some((whole_end, sec_range)) = matched {
            on_match(id_start..whole_end, sec_range);
            min_pos = whole_end;
            scan = whole_end;
        } else {
            scan = sep.wrapping_add(1);
        }
    }
}
