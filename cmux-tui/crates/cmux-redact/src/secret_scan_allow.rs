//! Pure safe-Rust byte matchers for `sensitive_field_name`, `gitleaks.toml` global
//! allowlist (`global_allow_fast`), hex/UUID ID checks (`is_hex_or_uuid`), and placeholder
//! filtering (`is_placeholder_bytes`).

use std::sync::LazyLock;

use memchr::{memchr, memchr2, memmem};

use super::matchers::{eq_ci_4, eq_ci_8, is_ascii_word};

/// Branchless 2-byte pair prefilter tables for `{ke, au, pa, to, se, co, cr}`:
/// `(SENSITIVE_PAIR_TABLES.0[b0] & SENSITIVE_PAIR_TABLES.1[b1]) != 0` iff `(b0, b1)` is a valid
/// case-insensitive 2-byte prefix of `{key, auth, pass, token, secret, cookie, credential}`.
#[allow(clippy::indexing_slicing, reason = "const loop b < 256 indexes [u8; 256]")]
const SENSITIVE_PAIR_TABLES: ([u8; 256], [u8; 256]) = {
    const BIT_E: u8 = 1 << 0;
    const BIT_U: u8 = 1 << 1;
    const BIT_A: u8 = 1 << 2;
    const BIT_O: u8 = 1 << 3;
    const BIT_R: u8 = 1 << 4;
    let mut need_second = [0u8; 256];
    need_second[b'k' as usize] = BIT_E;
    need_second[b'K' as usize] = BIT_E;
    need_second[b's' as usize] = BIT_E;
    need_second[b'S' as usize] = BIT_E;
    need_second[b'a' as usize] = BIT_U;
    need_second[b'A' as usize] = BIT_U;
    need_second[b'p' as usize] = BIT_A;
    need_second[b'P' as usize] = BIT_A;
    need_second[b't' as usize] = BIT_O;
    need_second[b'T' as usize] = BIT_O;
    need_second[b'c' as usize] = BIT_O | BIT_R;
    need_second[b'C' as usize] = BIT_O | BIT_R;

    let mut second_bit = [0u8; 256];
    second_bit[b'e' as usize] = BIT_E;
    second_bit[b'E' as usize] = BIT_E;
    second_bit[b'u' as usize] = BIT_U;
    second_bit[b'U' as usize] = BIT_U;
    second_bit[b'a' as usize] = BIT_A;
    second_bit[b'A' as usize] = BIT_A;
    second_bit[b'o' as usize] = BIT_O;
    second_bit[b'O' as usize] = BIT_O;
    second_bit[b'r' as usize] = BIT_R;
    second_bit[b'R' as usize] = BIT_R;
    (need_second, second_bit)
};

/// Zero-regex implementation of `sensitive_field_name`.
///
/// Mathematically identical to
/// `(?i)(?:api[_-]?key|secret|token|passw(?:or)?d|credentials?|private[_-]?key|access[_-]?key|auth|cookie|key|pass)`:
/// every longer alternative is subsumed by one of `{key, auth, pass, token, secret, cookie, credential}`.
#[inline]
#[allow(clippy::indexing_slicing, reason = "SENSITIVE_START has 256 entries indexed by u8")]
pub(super) fn sensitive_field_name_fast(bytes: &[u8]) -> bool {
    let len = bytes.len();
    if len < 3 {
        return false;
    }
    let (need_second, second_bit) = &SENSITIVE_PAIR_TABLES;
    let limit = len.wrapping_sub(2);
    let mut i = 0usize;
    while i < limit {
        let b0 = bytes[i];
        let b1 = bytes[i.wrapping_add(1)];
        if (need_second[b0 as usize] & second_bit[b1 as usize]) != 0 {
            let tail = &bytes[i..];
            match b0 | 0x20 {
                b'k' if (tail[2] | 0x20) == b'y' => return true,
                b'a' if eq_ci_4(tail, b"auth") => return true,
                b'p' if eq_ci_4(tail, b"pass") => return true,
                b't' if tail.get(1..).is_some_and(|rest| eq_ci_4(rest, b"oken")) => return true,
                b's' if tail.get(1..).is_some_and(|rest| eq_ci_4(rest, b"ecre"))
                    && tail.get(5).is_some_and(|&x| (x | 0x20) == b't') =>
                {
                    return true;
                }
                b'c' => {
                    if let Some(rest) = tail.get(1..) {
                        if eq_ci_4(rest, b"ooki")
                            && tail.get(5).is_some_and(|&x| (x | 0x20) == b'e')
                        {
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
        i = i.wrapping_add(1);
    }
    false
}

/// Exact vendored global allowlist regex list from `gitleaks.toml` that [`global_allow_fast`]
/// implements in pure safe Rust. Checked at init so any future `gitleaks.toml` edit safely falls
/// back to the compiled `RegexSet`.
pub(super) const EXPECTED_GLOBAL_ALLOW_REGEXES: &[&str] = &[
    r"(?i)^true|false|null$",
    r"^(?i:a+|b+|c+|d+|e+|f+|g+|h+|i+|j+|k+|l+|m+|n+|o+|p+|q+|r+|s+|t+|u+|v+|w+|x+|y+|z+|\*+|\.+)$",
    r"^\$(?:\d+|{\d+})$",
    r"^\$(?:[A-Z_]+|[a-z_]+)$",
    r"^\${(?:[A-Z_]+|[a-z_]+)}$",
    r"^\{\{[ \t]*[\w ().|]+[ \t]*}}$",
    r#"^\$\{\{[ \t]*(?:(?:env|github|secrets|vars)(?:\.[A-Za-z]\w+)+[\w "'&./=|]*)[ \t]*}}$"#,
    r"^%(?:[A-Z_]+|[a-z_]+)%$",
    r"^%[+\-# 0]?[bcdeEfFgGoOpqstTUvxX]$",
    r"^\{\d{0,2}}$",
    r"^@(?:[A-Z_]+|[a-z_]+)@$",
    r"^/Users/(?i)[a-z0-9]+/[\w .-/]+$",
    r"^/(?:bin|etc|home|opt|tmp|usr|var)/[\w ./-]+$",
];

pub(super) const EXPECTED_GLOBAL_ALLOW_STOPWORDS: &[&str] =
    &["014df517-39d1-4453-b7b3-9930c563627c", "abcdefghijklmnopqrstuvwxyz"];

#[inline]
fn all_upper_or_lower_ident(s: &[u8]) -> bool {
    !s.is_empty()
        && (s.iter().all(|&b| b.is_ascii_uppercase() || b == b'_')
            || s.iter().all(|&b| b.is_ascii_lowercase() || b == b'_'))
}

/// Fast SIMD-backed ASCII case-insensitive search for `"false"` (5 bytes).
#[inline]
fn contains_false_ci(s: &[u8]) -> bool {
    let mut pos = 0usize;
    while let Some(rest) = s.get(pos..)
        && let Some(off) = memchr2(b'f', b'F', rest)
    {
        let at = pos.wrapping_add(off);
        if let Some(tail) = s.get(at.wrapping_add(1)..)
            && eq_ci_4(tail, b"alse")
        {
            return true;
        }
        pos = at.wrapping_add(1);
    }
    false
}

/// Fast SIMD-backed ASCII case-insensitive search for `"abcdefghijklmnopqrstuvwxyz"` (26 bytes).
#[inline]
fn contains_alphabet_ci(s: &[u8]) -> bool {
    let mut pos = 0usize;
    while let Some(rest) = s.get(pos..)
        && let Some(off) = memchr2(b'a', b'A', rest)
    {
        let at = pos.wrapping_add(off);
        if let Some(cand) = s.get(at..at.wrapping_add(26))
            && cand.eq_ignore_ascii_case(b"abcdefghijklmnopqrstuvwxyz")
        {
            return true;
        }
        pos = at.wrapping_add(1);
    }
    false
}

/// Fast SIMD-backed ASCII case-insensitive search for `"014df517-39d1-4453-b7b3-9930c563627c"`.
#[inline]
fn contains_gitleaks_uuid_ci(s: &[u8]) -> bool {
    static FINDER: LazyLock<memmem::Finder<'static>> =
        LazyLock::new(|| memmem::Finder::new(b"014"));
    let mut pos = 0usize;
    while let Some(rest) = s.get(pos..)
        && let Some(off) = FINDER.find(rest)
    {
        let at = pos.wrapping_add(off);
        if let Some(cand) = s.get(at..at.wrapping_add(36))
            && cand.eq_ignore_ascii_case(b"014df517-39d1-4453-b7b3-9930c563627c")
        {
            return true;
        }
        pos = at.wrapping_add(3);
    }
    false
}

/// Pure safe-Rust equivalent of `gitleaks.toml`'s global allowlist (13 regexes + 2 stopwords),
/// avoiding a `RegexSet` + Aho-Corasick scan on every matched secret.
pub(super) fn global_allow_fast(s: &[u8]) -> bool {
    let Some(&first) = s.first() else { return false };
    let len = s.len();

    // 1. `(?i)^true|false|null$` -> starts with `true`, contains `false`, or ends with `null`.
    if (first | 0x20) == b't' && eq_ci_4(s, b"true") {
        return true;
    }
    if len >= 4
        && let Some(tail) = s.get(len.wrapping_sub(4)..)
        && eq_ci_4(tail, b"null")
    {
        return true;
    }
    if len >= 5 && contains_false_ci(s) {
        return true;
    }

    // 2. `^(?i:a+|b+|...|z+|\*+|\.+)$`
    let f_low = first.to_ascii_lowercase();
    if (f_low.is_ascii_lowercase() || matches!(first, b'*' | b'.'))
        && s.iter().all(|&b| b.to_ascii_lowercase() == f_low)
    {
        return true;
    }

    // 3..13: First-byte anchored patterns.
    match first {
        b'$' => {
            if let Some(rest) = s.strip_prefix(b"${{")
                && let Some(inner) = rest.strip_suffix(b"}}")
                && matches_gh_expr_inner(inner)
            {
                return true;
            }
            let rest = s.get(1..).unwrap_or_default();
            if !rest.is_empty() && rest.iter().all(u8::is_ascii_digit) {
                return true;
            }
            if all_upper_or_lower_ident(rest) {
                return true;
            }
            if let Some(inner) = rest.strip_prefix(b"{").and_then(|r| r.strip_suffix(b"}"))
                && ((!inner.is_empty() && inner.iter().all(u8::is_ascii_digit))
                    || all_upper_or_lower_ident(inner))
            {
                return true;
            }
        }
        b'{' => {
            if let Some(inner) = s.strip_prefix(b"{{").and_then(|r| r.strip_suffix(b"}}")) {
                let mut has_core = false;
                let mut all_ok = true;
                for &b in inner {
                    if is_ascii_word(b) || matches!(b, b' ' | b'(' | b')' | b'.' | b'|') {
                        has_core = true;
                    } else if b != b'\t' {
                        all_ok = false;
                        break;
                    }
                }
                if all_ok && has_core {
                    return true;
                }
            }
            if let Some(inner) = s.strip_prefix(b"{").and_then(|r| r.strip_suffix(b"}"))
                && inner.len() <= 2
                && inner.iter().all(u8::is_ascii_digit)
            {
                return true;
            }
        }
        b'%' => {
            if let Some(inner) = s.strip_prefix(b"%").and_then(|r| r.strip_suffix(b"%"))
                && all_upper_or_lower_ident(inner)
            {
                return true;
            }
            let spec = match s {
                [b'%', c] => Some(*c),
                [b'%', b'+' | b'-' | b'#' | b' ' | b'0', c] => Some(*c),
                _ => None,
            };
            if spec.is_some_and(|c| b"bcdeEfFgGoOpqstTUvxX".contains(&c)) {
                return true;
            }
        }
        b'@' => {
            if let Some(inner) = s.strip_prefix(b"@").and_then(|r| r.strip_suffix(b"@"))
                && all_upper_or_lower_ident(inner)
            {
                return true;
            }
        }
        b'/' => {
            if let Some(rest) = s.strip_prefix(b"/Users/")
                && let Some(slash) = memchr(b'/', rest)
                && slash > 0
                && rest.get(..slash).is_some_and(|u| u.iter().all(u8::is_ascii_alphanumeric))
                && let Some(tail) = rest.get(slash.wrapping_add(1)..)
                && !tail.is_empty()
                && tail.iter().all(|&b| is_ascii_word(b) || matches!(b, b' ' | b'.' | b'/'))
            {
                return true;
            }
            for pfx in
                [b"/bin/".as_slice(), b"/etc/", b"/home/", b"/opt/", b"/tmp/", b"/usr/", b"/var/"]
            {
                if let Some(tail) = s.strip_prefix(pfx)
                    && !tail.is_empty()
                    && tail
                        .iter()
                        .all(|&b| is_ascii_word(b) || matches!(b, b' ' | b'.' | b'/' | b'-'))
                {
                    return true;
                }
            }
        }
        _ => {}
    }

    // 14. Two global stopwords (min length 26), checked via SIMD `memchr2`/`memmem`.
    if len >= 26 && (contains_alphabet_ci(s) || (len >= 36 && contains_gitleaks_uuid_ci(s))) {
        return true;
    }

    false
}

/// Inner body of `^\$\{\{[ \t]*(?:(?:env|github|secrets|vars)(?:\.[A-Za-z]\w+)+[\w "'&./=|]*)[ \t]*}}$`.
fn matches_gh_expr_inner(inner: &[u8]) -> bool {
    let mut i = 0usize;
    while inner.get(i).is_some_and(|&b| matches!(b, b' ' | b'\t')) {
        i = i.wrapping_add(1);
    }
    let rest = inner.get(i..).unwrap_or_default();
    let after_root = if let Some(r) = rest.strip_prefix(b"env") {
        r
    } else if let Some(r) = rest.strip_prefix(b"github") {
        r
    } else if let Some(r) = rest.strip_prefix(b"secrets") {
        r
    } else if let Some(r) = rest.strip_prefix(b"vars") {
        r
    } else {
        return false;
    };
    // Require at least one `\.[A-Za-z]\w+`.
    let mut j = 0usize;
    let mut segs = 0usize;
    while after_root.get(j) == Some(&b'.')
        && after_root.get(j.wrapping_add(1)).is_some_and(u8::is_ascii_alphabetic)
        && after_root.get(j.wrapping_add(2)).is_some_and(|&b| is_ascii_word(b))
    {
        j = j.wrapping_add(3);
        while after_root.get(j).is_some_and(|&b| is_ascii_word(b)) {
            j = j.wrapping_add(1);
        }
        segs = segs.wrapping_add(1);
    }
    if segs == 0 {
        return false;
    }
    let tail = after_root.get(j..).unwrap_or_default();
    tail.iter().all(|&b| {
        is_ascii_word(b)
            || matches!(b, b' ' | b'\t' | b'"' | b'\'' | b'&' | b'.' | b'/' | b'=' | b'|')
    })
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
        start = start.wrapping_add(1);
    }
    while end > start && raw.get(end.wrapping_sub(1)).is_some_and(|&b| matches!(b, b'"' | b'\'')) {
        end = end.wrapping_sub(1);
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
        parts = parts.wrapping_add(1);
    }
    parts >= 2
}
