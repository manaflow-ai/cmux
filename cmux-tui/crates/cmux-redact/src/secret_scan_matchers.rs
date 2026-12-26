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
fn eq_ci_4(slice: &[u8], lit: &[u8; 4]) -> bool {
    let Some(chunk) = slice.get(..4) else { return false };
    let Ok(arr): Result<[u8; 4], _> = chunk.try_into() else { return false };
    (u32::from_ne_bytes(arr) | 0x2020_2020) == u32::from_ne_bytes(*lit)
}

/// Compares 8 bytes ASCII-case-insensitively against an 8-byte all-lowercase ASCII literal.
#[inline]
fn eq_ci_8(slice: &[u8], lit: &[u8; 8]) -> bool {
    let Some(chunk) = slice.get(..8) else { return false };
    let Ok(arr): Result<[u8; 8], _> = chunk.try_into() else { return false };
    (u64::from_ne_bytes(arr) | 0x2020_2020_2020_2020) == u64::from_ne_bytes(*lit)
}

/// Zero-regex implementation of `sensitive_field_name`.
///
/// Mathematically identical to
/// `(?i)(?:api[_-]?key|secret|token|passw(?:or)?d|credentials?|private[_-]?key|access[_-]?key|auth|cookie|key|pass)`:
/// every longer alternative is subsumed by one of `{key, auth, pass, token, secret, cookie, credential}`.
#[inline]
pub(super) fn sensitive_field_name_fast(bytes: &[u8]) -> bool {
    let len = bytes.len();
    if len < 3 {
        return false;
    }
    let Some(scan) = bytes.get(..len - 2) else { return false };
    for (i, &b) in scan.iter().enumerate() {
        let tail = bytes.get(i..).unwrap_or_default();
        match b | 0x20 {
            b'k' => {
                if tail.get(1).is_some_and(|&x| (x | 0x20) == b'e')
                    && tail.get(2).is_some_and(|&x| (x | 0x20) == b'y')
                {
                    return true;
                }
            }
            b'a' => {
                if eq_ci_4(tail, b"auth") {
                    return true;
                }
            }
            b'p' => {
                if eq_ci_4(tail, b"pass") {
                    return true;
                }
            }
            b't' => {
                if let Some(rest) = tail.get(1..)
                    && eq_ci_4(rest, b"oken")
                {
                    return true;
                }
            }
            b's' => {
                if let Some(rest) = tail.get(1..)
                    && eq_ci_4(rest, b"ecre")
                    && tail.get(5).is_some_and(|&x| (x | 0x20) == b't')
                {
                    return true;
                }
            }
            b'c' => {
                if let Some(rest) = tail.get(1..) {
                    if eq_ci_4(rest, b"ooki") && tail.get(5).is_some_and(|&x| (x | 0x20) == b'e') {
                        return true;
                    }
                    if eq_ci_8(rest, b"redentia")
                        && tail.get(9).is_some_and(|&x| (x | 0x20) == b'l')
                    {
                        return true;
                    }
                }
            }
            _ => {}
        }
    }
    false
}

/// Pure byte check replacing `rules.ids` (`^[0-9a-fA-F]{7,128}$` or canonical 8-4-4-4-12 UUID).
#[inline]
pub(super) fn is_hex_or_uuid(s: &[u8]) -> bool {
    let n = s.len();
    if (7..=128).contains(&n) && s.iter().all(u8::is_ascii_hexdigit) {
        return true;
    }
    if n != 36 {
        return false;
    }
    for (i, &b) in s.iter().enumerate() {
        let is_dash = matches!(i, 8 | 13 | 18 | 23);
        if is_dash {
            if b != b'-' {
                return false;
            }
        } else if !b.is_ascii_hexdigit() {
            return false;
        }
    }
    true
}

/// Pure byte check replacing `is_placeholder` (`PLACEHOLDER` + `CODE_PATH` regexes).
pub(super) fn is_placeholder_bytes(raw: &[u8]) -> bool {
    let mut start = 0usize;
    let mut end = raw.len();
    while start < end && raw.get(start).is_some_and(|&b| matches!(b, b'"' | b'\'')) {
        start += 1;
    }
    while end > start && raw.get(end - 1).is_some_and(|&b| matches!(b, b'"' | b'\'')) {
        end -= 1;
    }
    let v = raw.get(start..end).unwrap_or_default();
    if v.starts_with(b"<")
        || v.starts_with(b"&lt;")
        || v.ends_with(b":")
        || v.iter().all(|&b| matches!(b, b'*' | b'x' | b'X'))
    {
        return true;
    }
    is_placeholder_shape(v) || is_code_path(v)
}

fn is_placeholder_shape(v: &[u8]) -> bool {
    if let Some(rest) = v.strip_prefix(b"${{") {
        return !rest.contains(&b'\n');
    }
    if let Some(rest) = v.strip_prefix(b"$") {
        let inner = rest.strip_prefix(b"{").unwrap_or(rest);
        let inner = inner.strip_suffix(b"}").unwrap_or(inner);
        let Some((&first, tail)) = inner.split_first() else { return false };
        let upper = (first.is_ascii_uppercase() || first == b'_')
            && tail.iter().all(|&b| b.is_ascii_uppercase() || b.is_ascii_digit() || b == b'_');
        let lower = (first.is_ascii_lowercase() || first == b'_')
            && tail.iter().all(|&b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_');
        return upper || lower;
    }
    if let Some(rest) = v.strip_prefix(b"#{").and_then(|r| r.strip_suffix(b"}")) {
        return !rest.contains(&b'}');
    }
    if let Some(rest) = v.strip_prefix(b"[") {
        let inner = rest.strip_suffix(b"]").unwrap_or(rest);
        let Some((&first, tail)) = inner.split_first() else { return false };
        return first.is_ascii_alphabetic()
            && tail.iter().all(|&b| b.is_ascii_alphabetic() || matches!(b, b' ' | b'.' | b'-'));
    }
    false
}

/// `^[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)+(?:\(\))?$`
fn is_code_path(v: &[u8]) -> bool {
    let body = v.strip_suffix(b"()").unwrap_or(v);
    if memchr(b'.', body).is_none() {
        return false;
    }
    let mut parts = 0usize;
    for part in body.split(|&b| b == b'.') {
        let Some((&first, tail)) = part.split_first() else { return false };
        if !(first.is_ascii_alphabetic() || first == b'_')
            || !tail.iter().all(|&b| is_ascii_word(b))
        {
            return false;
        }
        parts += 1;
    }
    parts >= 2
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
        let start = pos + off;
        let mut i = start + 5;
        let type_start = i;
        while bytes.get(i).is_some_and(u8::is_ascii_alphabetic) {
            i += 1;
        }
        if i == type_start || bytes.get(i) != Some(&b'/') {
            pos = start + 5;
            continue;
        }
        i += 1;
        let sub_start = i;
        while bytes
            .get(i)
            .is_some_and(|&b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'+' | b'-'))
        {
            i += 1;
        }
        if i == sub_start || !bytes.get(i..).is_some_and(|s| s.starts_with(b";base64,")) {
            pos = start + 5;
            continue;
        }
        i += 8;
        let b64_start = i;
        while bytes
            .get(i)
            .is_some_and(|&b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'/' | b'='))
        {
            i += 1;
        }
        if i > b64_start {
            out.push(start..i);
            pos = i;
        } else {
            pos = start + 5;
        }
    }
    out
}

/// Checks `[A-Z0-9 ]*PRIVATE KEY-----` starting at `at`, returning the end offset if matched.
fn match_private_key_tail(bytes: &[u8], mut i: usize) -> Option<usize> {
    let suffix = b"PRIVATE KEY-----";
    while let Some(tail) = bytes.get(i..) {
        if tail.starts_with(suffix) {
            return Some(i + suffix.len());
        }
        match tail.first().copied() {
            Some(b) if b.is_ascii_uppercase() || b.is_ascii_digit() || b == b' ' => i += 1,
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
        let start = pos + off;
        let Some(after_begin) = match_private_key_tail(bytes, start + 11) else {
            pos = start + 11;
            continue;
        };
        let mut search = after_begin;
        let mut end = bytes.len();
        while let Some(tail) = bytes.get(search..)
            && let Some(eoff) = END.find(tail)
        {
            let estart = search + eoff;
            if let Some(after_end) = match_private_key_tail(bytes, estart + 9) {
                end = after_end;
                break;
            }
            search = estart + 9;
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
        let sep = search + off;
        let mut back = sep;
        while back > min_pos
            && bytes
                .get(back - 1)
                .is_some_and(|&b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'.' | b'-'))
        {
            back -= 1;
        }
        let mut scheme_start = None;
        let mut s = back;
        while s < sep {
            if bytes.get(s).is_some_and(u8::is_ascii_alphabetic) && is_word_boundary(bytes, s) {
                scheme_start = Some(s);
                break;
            }
            s += 1;
        }
        let Some(whole_start) = scheme_start else {
            search = sep + 3;
            continue;
        };
        let cred_start = sep + 3;
        let mut i = cred_start;
        while bytes
            .get(i)
            .is_some_and(|&b| !is_regex_space(b) && !matches!(b, b'/' | b'?' | b'#' | b'@' | b':'))
        {
            i += 1;
        }
        if i == cred_start || bytes.get(i) != Some(&b':') {
            search = sep + 3;
            continue;
        }
        i += 1;
        let pass_start = i;
        while bytes
            .get(i)
            .is_some_and(|&b| !is_regex_space(b) && !matches!(b, b'/' | b'?' | b'#' | b'@'))
        {
            i += 1;
        }
        if i > pass_start && bytes.get(i) == Some(&b'@') {
            let whole_end = i + 1;
            on_match(whole_start..whole_end, cred_start..i);
            min_pos = whole_end;
            search = whole_end;
        } else {
            search = sep + 3;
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
        let auth_start = pos + off;
        let Some(tail) = bytes.get(auth_start..) else { break };
        if !tail.get(..13).is_some_and(|s| s.eq_ignore_ascii_case(b"authorization")) {
            pos = auth_start + 1;
            continue;
        }
        let whole_start = if auth_start >= min_pos + 6
            && bytes
                .get(auth_start - 6..auth_start)
                .is_some_and(|p| p.eq_ignore_ascii_case(b"proxy-"))
            && is_word_boundary(bytes, auth_start - 6)
        {
            auth_start - 6
        } else if is_word_boundary(bytes, auth_start) {
            auth_start
        } else {
            pos = auth_start + 1;
            continue;
        };
        let mut i = auth_start + 13;
        while bytes.get(i).is_some_and(|&b| is_regex_space(b)) {
            i += 1;
        }
        if !bytes.get(i).is_some_and(|&b| matches!(b, b':' | b'=')) {
            pos = auth_start + 1;
            continue;
        }
        i += 1;
        while bytes.get(i).is_some_and(|&b| is_regex_space(b)) {
            i += 1;
        }
        let scheme_len = if let Some(s) = bytes.get(i..) {
            if s.get(..6).is_some_and(|x| x.eq_ignore_ascii_case(b"bearer")) {
                6
            } else if s.get(..5).is_some_and(|x| x.eq_ignore_ascii_case(b"basic")) {
                5
            } else if s.get(..5).is_some_and(|x| x.eq_ignore_ascii_case(b"token")) {
                5
            } else if s.get(..6).is_some_and(|x| x.eq_ignore_ascii_case(b"digest")) {
                6
            } else {
                0
            }
        } else {
            0
        };
        if scheme_len == 0 {
            pos = auth_start + 1;
            continue;
        }
        i += scheme_len;
        let sp_start = i;
        while bytes.get(i).is_some_and(|&b| is_regex_space(b)) {
            i += 1;
        }
        if i == sp_start {
            pos = auth_start + 1;
            continue;
        }
        let sec_start = i;
        while bytes.get(i).is_some_and(|&b| is_header_token_byte(b)) {
            i += 1;
        }
        if i == sec_start {
            pos = auth_start + 1;
            continue;
        }
        while bytes.get(i) == Some(&b'=') {
            i += 1;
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
        let start = pos + off;
        if !is_word_boundary(bytes, start)
            || !bytes.get(start..start + 6).is_some_and(|s| s.eq_ignore_ascii_case(b"bearer"))
        {
            pos = start + 1;
            continue;
        }
        let mut i = start + 6;
        let sp_start = i;
        while bytes.get(i).is_some_and(|&b| is_regex_space(b)) {
            i += 1;
        }
        if i == sp_start {
            pos = start + 6;
            continue;
        }
        let sec_start = i;
        while bytes.get(i).is_some_and(|&b| is_header_token_byte(b)) {
            i += 1;
        }
        if i - sec_start < 16 {
            pos = start + 6;
            continue;
        }
        while bytes.get(i) == Some(&b'=') {
            i += 1;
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
            let at = pos + off;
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
                found = Some((at, at + hlen));
                break;
            }
        }
        let Some((start, mut i)) = found else { break };
        if bytes.get(i).is_some_and(|&b| matches!(b, b'"' | b'\'')) {
            i += 1;
        }
        while bytes.get(i).is_some_and(|&b| is_regex_space(b)) {
            i += 1;
        }
        if !bytes.get(i).is_some_and(|&b| matches!(b, b':' | b'=')) {
            pos = start + 1;
            continue;
        }
        i += 1;
        while bytes.get(i).is_some_and(|&b| is_regex_space(b)) {
            i += 1;
        }
        if bytes.get(i).is_some_and(|&b| matches!(b, b'"' | b'\'')) {
            i += 1;
        }
        let sec_start = i;
        while bytes.get(i).is_some_and(|&b| is_header_token_byte(b)) {
            i += 1;
        }
        if i - sec_start >= 8 {
            on_match(start..i, sec_start..i);
            pos = i;
        } else {
            pos = start + 1;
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
    let Some(scan) = ident.get(..len - 4) else { return false };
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
        let sep = scan + off;
        let mut id_end = sep;
        while id_end > min_pos && bytes.get(id_end - 1).is_some_and(|&b| is_regex_space(b)) {
            id_end -= 1;
        }
        if id_end > min_pos && bytes.get(id_end - 1).is_some_and(|&b| matches!(b, b'"' | b'\'')) {
            id_end -= 1;
        }
        let mut id_start = id_end;
        while id_start > min_pos
            && bytes.get(id_start - 1).is_some_and(|&b| is_ascii_word(b) || b == b'-')
        {
            id_start -= 1;
        }
        while id_start < id_end && !is_word_boundary(bytes, id_start) {
            id_start += 1;
        }
        let ident = bytes.get(id_start..id_end).unwrap_or_default();
        if !contains_assignment_key(ident) {
            scan = sep + 1;
            continue;
        }
        let mut i = sep + 1;
        while bytes.get(i).is_some_and(|&b| is_regex_space(b)) {
            i += 1;
        }
        let matched = match bytes.get(i).copied() {
            Some(q @ (b'"' | b'\'')) => {
                let sec_start = i + 1;
                let mut j = sec_start;
                while bytes.get(j).is_some_and(|&b| b != q && !is_regex_space(b)) {
                    j += 1;
                }
                if j - sec_start >= 6 && bytes.get(j) == Some(&q) {
                    Some((j + 1, sec_start..j))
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
                    j += 1;
                }
                if j - sec_start >= 6 { Some((j, sec_start..j)) } else { None }
            }
            None => None,
        };
        if let Some((whole_end, sec_range)) = matched {
            on_match(id_start..whole_end, sec_range);
            min_pos = whole_end;
            scan = whole_end;
        } else {
            scan = sep + 1;
        }
    }
}
