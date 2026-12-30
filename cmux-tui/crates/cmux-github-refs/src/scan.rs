//! Pure UTF-16 SWAR scanning, ASCII character-class lookup, and zero-alloc byte token helpers.

pub(crate) const HASH: u16 = b'#' as u16;
pub(crate) const DASH: u16 = b'-' as u16;
pub(crate) const SLASH: u16 = b'/' as u16;

/// SWAR constants for scanning four UTF-16 code units in one `u64`.
const SWAR_LO16: u64 = 0x0001_0001_0001_0001;
const SWAR_HI16: u64 = 0x8000_8000_8000_8000;
pub(crate) const SPLAT_HASH: u64 = SWAR_LO16 * (b'#' as u64);
pub(crate) const SPLAT_DASH: u64 = SWAR_LO16 * (b'-' as u64);
pub(crate) const SPLAT_SLASH: u64 = SWAR_LO16 * (b'/' as u64);

#[inline(always)]
pub(crate) fn pack4([c0, c1, c2, c3]: [u16; 4]) -> u64 {
    u64::from(c0) | (u64::from(c1) << 16) | (u64::from(c2) << 32) | (u64::from(c3) << 48)
}

/// Nonzero iff any 16-bit lane of `x` is zero; the lowest set bit lies in the first zero lane,
/// so `mask.trailing_zeros() as usize >> 4` is the exact lane index `0..4`.
#[inline(always)]
pub(crate) fn zero_u16_mask(x: u64) -> u64 {
    x.wrapping_sub(SWAR_LO16) & !x & SWAR_HI16
}

/// Finds the first `#` in `text[from..]` using 8-unit (16-byte) safe SWAR loads.
#[inline(always)]
pub(crate) fn find_hash(text: &[u16], from: usize) -> Option<usize> {
    let slice = text.get(from..)?;
    let (chunks8, rest) = slice.as_chunks::<8>();
    let mut base = from;
    for &[a0, a1, a2, a3, b0, b1, b2, b3] in chunks8 {
        let ma = zero_u16_mask(pack4([a0, a1, a2, a3]) ^ SPLAT_HASH);
        let mb = zero_u16_mask(pack4([b0, b1, b2, b3]) ^ SPLAT_HASH);
        if (ma | mb) != 0 {
            return Some(if ma != 0 {
                base + (ma.trailing_zeros() as usize >> 4)
            } else {
                base + 4 + (mb.trailing_zeros() as usize >> 4)
            });
        }
        base += 8;
    }
    for &u in rest {
        if u == HASH {
            return Some(base);
        }
        base += 1;
    }
    None
}

/// ASCII character-class bitmasks packed into a 128-byte `.rodata` table.
const CLS_ALPHA: u8 = 1 << 0;
const CLS_ALNUM: u8 = 1 << 1;
const CLS_WORD: u8 = 1 << 2;
const CLS_NAME: u8 = 1 << 3;
const CLS_NAME_SLASH: u8 = 1 << 4;
const CLS_BLOCKS_START: u8 = 1 << 5;
const CLS_NAME_SYM: u8 = 1 << 6;

const fn byte_class(b: u8) -> u8 {
    let mut m = 0u8;
    if b.is_ascii_alphabetic() {
        m |= CLS_ALPHA | CLS_ALNUM | CLS_WORD | CLS_NAME | CLS_NAME_SLASH | CLS_BLOCKS_START;
    } else if b.is_ascii_digit() {
        m |= CLS_ALNUM | CLS_WORD | CLS_NAME | CLS_NAME_SLASH | CLS_BLOCKS_START | CLS_NAME_SYM;
    } else if b == b'_' {
        m |= CLS_WORD | CLS_NAME | CLS_NAME_SLASH | CLS_BLOCKS_START | CLS_NAME_SYM;
    } else if b == b'.' || b == b'-' {
        m |= CLS_NAME | CLS_NAME_SLASH | CLS_BLOCKS_START | CLS_NAME_SYM;
    } else if b == b'/' {
        m |= CLS_NAME_SLASH | CLS_BLOCKS_START;
    } else if b == b'&' {
        m |= CLS_BLOCKS_START;
    }
    m
}

macro_rules! ascii_class_table {
    ($($row:expr),* $(,)?) => {
        [
            $(
                byte_class($row),
                byte_class($row + 1),
                byte_class($row + 2),
                byte_class($row + 3),
                byte_class($row + 4),
                byte_class($row + 5),
                byte_class($row + 6),
                byte_class($row + 7),
                byte_class($row + 8),
                byte_class($row + 9),
                byte_class($row + 10),
                byte_class($row + 11),
                byte_class($row + 12),
                byte_class($row + 13),
                byte_class($row + 14),
                byte_class($row + 15),
            )*
        ]
    };
}

const ASCII_CLASS: [u8; 128] = ascii_class_table!(0, 16, 32, 48, 64, 80, 96, 112);

#[inline(always)]
fn class_u16(c: u16) -> u8 {
    ASCII_CLASS.get(usize::from(c)).copied().unwrap_or(0)
}

#[inline(always)]
fn class_u8(b: u8) -> u8 {
    ASCII_CLASS.get(usize::from(b)).copied().unwrap_or(0)
}

#[inline(always)]
pub(crate) fn ascii(c: u16) -> Option<u8> {
    (c < 0x80).then_some(c as u8)
}

#[inline(always)]
pub(crate) fn is_alnum(c: u16) -> bool {
    (class_u16(c) & CLS_ALNUM) != 0
}

#[inline(always)]
pub(crate) fn is_word(c: u16) -> bool {
    (class_u16(c) & CLS_WORD) != 0
}

/// A character of a repository's (or an owner's) name, or `/`.
#[inline(always)]
pub(crate) fn is_name_or_slash(c: u16) -> bool {
    (class_u16(c) & CLS_NAME_SLASH) != 0
}

/// What a reference never follows: a word, a path or URL (`x.com/#12`), an entity (`&#123;`).
#[inline(always)]
pub(crate) fn blocks_start(c: u16) -> bool {
    (class_u16(c) & CLS_BLOCKS_START) != 0
}

/// Exact equivalent of `char::is_whitespace` on UTF-16 code units (all Unicode `White_Space` code
/// points lie in the BMP, and unpaired surrogates decode to U+FFFD which is not whitespace).
#[inline(always)]
pub(crate) fn is_utf16_whitespace(u: u16) -> bool {
    if u <= 0x20 {
        u == 0x20 || (0x09..=0x0d).contains(&u)
    } else if u < 0x80 {
        false
    } else {
        char::from_u32(u32::from(u)).is_some_and(char::is_whitespace)
    }
}

/// The unit at `at`, or NUL past the end: NUL is no name, word or `#`, so a scanner reads it as a
/// break, and no index can panic.
#[inline(always)]
pub(crate) fn unit(text: &[u16], at: usize) -> u16 {
    text.get(at).copied().unwrap_or(0)
}

/// `text[start..end]`, or empty when that is out of range.
#[inline(always)]
pub(crate) fn span(text: &[u16], start: usize, end: usize) -> &[u16] {
    text.get(start..end).unwrap_or(&[])
}

pub(crate) fn to_string(units: &[u16]) -> String {
    String::from_utf16_lossy(units)
}

/// Trims trailing `.` and then trailing `.git` (matching `str::trim_end_matches`).
#[inline(always)]
pub(crate) fn trim_repo_bytes(mut bytes: &[u8]) -> &[u8] {
    while let Some(rest) = bytes.strip_suffix(b".") {
        bytes = rest;
    }
    while let Some(rest) = bytes.strip_suffix(b".git") {
        bytes = rest;
    }
    bytes
}

/// Copies an ASCII UTF-16 token into `raw` and its ASCII-lowercased form into `lower` in one pass,
/// returning `(raw_slice, lower_slice, slash_count)`. Zero `from_utf8` or stack zeroing.
#[inline(always)]
pub(crate) fn ascii_bytes_pair<'a>(
    units: &[u16],
    raw: &'a mut [u8],
    lower: &'a mut [u8],
) -> Option<(&'a [u8], &'a [u8], usize)> {
    let raw_out = raw.get_mut(..units.len())?;
    let lower_out = lower.get_mut(..units.len())?;
    let mut slashes = 0usize;
    for ((r, l), &u) in raw_out.iter_mut().zip(lower_out.iter_mut()).zip(units) {
        let b = ascii(u)?;
        if b == b'/' {
            slashes += 1;
        }
        *r = b;
        *l = b.to_ascii_lowercase();
    }
    Some((raw_out, lower_out, slashes))
}

/// Lowercases `key` into a caller-provided stack buffer when it contains ASCII uppercase bytes.
#[inline(always)]
pub(crate) fn lower_bytes_into<'a>(key: &'a [u8], buf: &'a mut [u8]) -> Option<&'a [u8]> {
    if !key.iter().any(u8::is_ascii_uppercase) {
        return Some(key);
    }
    let out = buf.get_mut(..key.len())?;
    for (dst, &src) in out.iter_mut().zip(key) {
        *dst = src.to_ascii_lowercase();
    }
    Some(out)
}

/// Whether `owner/repo` is shaped like one: one slash, both parts start with a letter or digit.
#[inline(always)]
pub(crate) fn repository_shape_bytes(token: &[u8]) -> bool {
    let Some(slash) = token.iter().position(|&b| b == b'/') else {
        return false;
    };
    let (Some(owner), Some(repo)) = (token.get(..slash), token.get(slash + 1..)) else {
        return false;
    };
    let ok = |s: &[u8]| {
        s.first().is_some_and(|&b| (class_u8(b) & CLS_ALNUM) != 0)
            && s.iter().all(|&b| (class_u8(b) & CLS_NAME) != 0)
    };
    ok(owner) && ok(repo)
}

/// A word with a letter and a dash, underscore, dot or digit (`dev-notes`, `v2_tools`): a
/// repository's name, where "PR", "issue" and "and" are prose.
#[inline(always)]
pub(crate) fn name_shaped_bytes(token: &[u8]) -> bool {
    let mut seen = 0u8;
    for &b in token {
        seen |= class_u8(b);
    }
    (seen & (CLS_ALPHA | CLS_NAME_SYM)) == (CLS_ALPHA | CLS_NAME_SYM)
}

/// Base-10 digit magnitude (`0` for 1..=9, `1` for 10..=99, `4` for 10_000..=99_999).
#[inline(always)]
pub(crate) fn digits(n: u64) -> u32 {
    n.checked_ilog10().unwrap_or(0)
}

/// Parses a non-empty positive base-10 ASCII `u64` (`> 0`), matching `str::parse::<u64>()` on
/// path segments containing only `is_name_or_slash` characters.
#[inline(always)]
pub(crate) fn parse_pos_u64(bytes: &[u8]) -> Option<u64> {
    if bytes.is_empty() {
        return None;
    }
    let mut acc = 0u64;
    for &b in bytes {
        if !b.is_ascii_digit() {
            return None;
        }
        acc = acc.checked_mul(10)?.checked_add(u64::from(b - b'0'))?;
    }
    (acc > 0).then_some(acc)
}

/// Whether `between` directly joins two sibling references in one list (`cmux-infra #3580 and
/// #3095`, `cmux#100, #101`, `cmux#100 / #101`, `cmux#100 & #101`, `cmux#100 + #101`,
/// `cmux#100 and/or #101`). Any line break, prose word, or punctuation like `:`, `(`, `—` ends the
/// list so `"PR cmux#87149: Fix #1 and #2"` or `"cmux#87149 (helpers: #2 foo, #3 bar)"` never
/// attaches the earlier repository onto unrelated list items `#1`, `#2`, `#3`.
pub(crate) fn continues_ref_list(between: &[u16]) -> bool {
    let mut has_connector = false;
    let mut rest = between;
    while let Some((&unit, after)) = rest.split_first() {
        let Some(byte) = ascii(unit) else { return false };
        match byte {
            b' ' | b'\t' => rest = after,
            b',' | b'/' | b'&' | b'+' => {
                has_connector = true;
                rest = after;
            }
            b'A'..=b'Z' | b'a'..=b'z' => {
                let end = rest
                    .iter()
                    .position(|&u| (class_u16(u) & CLS_ALPHA) == 0)
                    .unwrap_or(rest.len());
                let (word, after) = rest.split_at(end);
                rest = after;
                let is_connector = match *word {
                    [a, b, c] => {
                        (a | 0x20) == u16::from(b'a')
                            && (b | 0x20) == u16::from(b'n')
                            && (c | 0x20) == u16::from(b'd')
                    }
                    [a, b] => (a | 0x20) == u16::from(b'o') && (b | 0x20) == u16::from(b'r'),
                    _ => false,
                };
                if is_connector {
                    has_connector = true;
                } else {
                    return false;
                }
            }
            _ => return false,
        }
    }
    has_connector
}

/// The number after the `#` at `hash`, and where it ends: 1 to 10 digits, no leading zero, not
/// glued to a word after it.
#[inline(always)]
pub(crate) fn number_at(text: &[u16], hash: usize) -> Option<(u64, usize)> {
    let mut end = hash + 1;
    let first = *text.get(end)?;
    if !(u16::from(b'1')..=u16::from(b'9')).contains(&first) {
        return None;
    }
    let mut number = u64::from(first - u16::from(b'0'));
    end += 1;
    let limit = hash + 11;
    while let Some(&c) = text.get(end) {
        if !(u16::from(b'0')..=u16::from(b'9')).contains(&c) {
            break;
        }
        if end >= limit {
            return None;
        }
        number = number * 10 + u64::from(c - u16::from(b'0'));
        end += 1;
    }
    if text.get(end).is_some_and(|&c| is_word(c)) {
        return None;
    }
    Some((number, end))
}

/// github.com's own pages, whose first segment is not an owner (`github.com/login/device`).
#[inline(always)]
pub(crate) fn is_not_owner(owner: &[u8]) -> bool {
    let len = owner.len();
    if !(3..=16).contains(&len) {
        return false;
    }
    let mut buf = [0u8; 16];
    let Some(lower) = buf.get_mut(..len) else { return false };
    for (dst, &src) in lower.iter_mut().zip(owner) {
        *dst = src.to_ascii_lowercase();
    }
    matches!(
        &*lower,
        b"about"
            | b"apps"
            | b"codespaces"
            | b"collections"
            | b"contact"
            | b"customer-stories"
            | b"enterprise"
            | b"enterprises"
            | b"explore"
            | b"features"
            | b"issues"
            | b"join"
            | b"login"
            | b"logout"
            | b"marketplace"
            | b"new"
            | b"notifications"
            | b"orgs"
            | b"organizations"
            | b"pricing"
            | b"pulls"
            | b"search"
            | b"security"
            | b"settings"
            | b"site"
            | b"sponsors"
            | b"topics"
            | b"trending"
            | b"users"
    )
}
