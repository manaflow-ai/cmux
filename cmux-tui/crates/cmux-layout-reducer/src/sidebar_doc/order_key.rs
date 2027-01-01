//! Fractional order keys: base-62 digit strings (`0-9A-Za-z`, so byte order
//! is digit order) compared as strings. A key is never empty and never ends
//! in `0`, so a key always exists between two keys. Appending and prepending
//! grow a key by one digit every 61 steps; repeated inserts at one place grow
//! it faster, so a caller renumbers the siblings ([`spread`]) once a key
//! exceeds [`super::MAX_ORDER_KEY_CHARS`].

const DIGITS: &[u8; 62] = b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
const BASE_U64: u64 = 62;
const BASE_U128: u128 = 62;
/// Largest base-62 width whose `62^width` fits in `u64` (`62^10 = 8.39e17`).
const U64_MAX_WIDTH: usize = 10;
/// The first key of an empty list: the middle digit, so both ends have room.
const FIRST: &str = "V";
const FIRST_BYTE: u8 = b'V';

#[inline]
fn digit(byte: u8) -> usize {
    match byte {
        b'0'..=b'9' => usize::from(byte.wrapping_sub(b'0')),
        b'A'..=b'Z' => usize::from(byte.wrapping_sub(b'A')).saturating_add(10),
        b'a'..=b'z' => usize::from(byte.wrapping_sub(b'a')).saturating_add(36),
        _ => 0,
    }
}

#[inline]
fn byte_of(value: usize) -> u8 {
    DIGITS.get(value).copied().unwrap_or(b'0')
}

/// Whether `key` is a well-formed order key.
#[inline]
pub fn is_valid(key: &str) -> bool {
    !key.is_empty() && !key.ends_with('0') && key.bytes().all(|byte| byte.is_ascii_alphanumeric())
}

/// Appends the key after `a` directly into `out`.
fn push_after(out: &mut Vec<u8>, a: &str) {
    let bytes = a.as_bytes();
    let leading_z = bytes.iter().take_while(|&&b| b == b'z').count();
    out.reserve(leading_z.saturating_add(1));
    if let Some(prefix) = bytes.get(..leading_z) {
        out.extend_from_slice(prefix);
    }
    if let Some(&next) = bytes.get(leading_z) {
        out.push(byte_of(digit(next).saturating_add(1)));
    } else {
        out.push(FIRST_BYTE);
    }
}

/// A key after `a`.
fn after(a: &str) -> String {
    if a.is_empty() {
        return FIRST.into();
    }
    let mut out = Vec::new();
    push_after(&mut out, a);
    String::from_utf8(out).unwrap_or_default()
}

/// A key before `b` (non-empty, no trailing zero).
fn before(b: &str) -> String {
    let bytes = b.as_bytes();
    let leading_zero = bytes.iter().take_while(|&&byte| byte == b'0').count();
    let mut out = Vec::with_capacity(leading_zero.saturating_add(2));
    if let Some(prefix) = bytes.get(..leading_zero) {
        out.extend_from_slice(prefix);
    }
    let first = bytes.get(leading_zero).copied().map_or(0, digit);
    if first >= 2 {
        out.push(byte_of(first.saturating_sub(1)));
    } else if first == 1 {
        if bytes.len() > leading_zero.saturating_add(1) {
            out.push(b'1');
        } else {
            out.extend_from_slice(b"0z");
        }
    }
    String::from_utf8(out).unwrap_or_default()
}

/// A key strictly between `a` and `b` (`a < b`; `a` may be empty).
fn midpoint(a: &str, b: &str) -> String {
    let (a_bytes, b_bytes) = (a.as_bytes(), b.as_bytes());
    let mut shared = 0usize;
    while let Some(&b_byte) = b_bytes.get(shared) {
        let a_byte = a_bytes.get(shared).copied().unwrap_or(b'0');
        if a_byte != b_byte {
            break;
        }
        shared = shared.saturating_add(1);
    }
    let low = a_bytes.get(shared).copied().map_or(0, digit);
    let high = b_bytes.get(shared).copied().map_or(0, digit);
    let prefix = b_bytes.get(..shared).unwrap_or_default();
    if high.saturating_sub(low) > 1 {
        let mut out = Vec::with_capacity(shared.saturating_add(1));
        out.extend_from_slice(prefix);
        out.push(byte_of(low.saturating_add(high).div_ceil(2)));
        return String::from_utf8(out).unwrap_or_default();
    }
    if b_bytes.len() > shared.saturating_add(1) {
        return b.get(..shared.saturating_add(1)).unwrap_or_default().to_owned();
    }
    let rest_a = a.get(shared.saturating_add(1)..).unwrap_or("");
    let mut out = Vec::with_capacity(shared.saturating_add(rest_a.len()).saturating_add(2));
    out.extend_from_slice(prefix);
    out.push(byte_of(low));
    push_after(&mut out, rest_a);
    String::from_utf8(out).unwrap_or_default()
}

#[inline]
fn between_valid(low: Option<&str>, high: Option<&str>) -> String {
    match (low, high) {
        (None, None) => FIRST.into(),
        (Some(low), None) => after(low),
        (None, Some(high)) => before(high),
        (Some(low), Some(high)) if low < high => midpoint(low, high),
        (Some(low), Some(_)) => after(low),
    }
}

/// A key strictly between `low` and `high` (either may be absent). A bound
/// that is not a valid key counts as absent; keys that are equal or out of
/// order fall back to a key after `low` (the caller renumbers then, see
/// [`needs_spread`]).
pub fn between(low: Option<&str>, high: Option<&str>) -> String {
    let low = low.filter(|key| is_valid(key));
    let high = high.filter(|key| is_valid(key));
    between_valid(low, high)
}

/// Whether keys between `low` and `high` cannot keep the order (a bound is
/// invalid, or the bounds are equal or reversed): the siblings need
/// [`spread`].
pub fn needs_spread(low: Option<&str>, high: Option<&str>) -> bool {
    low.is_some_and(|key| !is_valid(key))
        || high.is_some_and(|key| !is_valid(key))
        || matches!((low, high), (Some(low), Some(high)) if low >= high)
}

/// `count` keys strictly between `low` and `high`, in order.
pub fn sequence(low: Option<&str>, high: Option<&str>, count: usize) -> Vec<String> {
    let valid_low = low.filter(|key| is_valid(key));
    let valid_high = high.filter(|key| is_valid(key));
    let mut keys = Vec::with_capacity(count);
    for _ in 0..count {
        let prev = keys.last().map(String::as_str).or(valid_low);
        keys.push(between_valid(prev, valid_high));
    }
    keys
}

/// `count` evenly spaced short keys (the renumbering of a sibling list).
pub fn spread(count: usize) -> Vec<String> {
    if count == 0 {
        return Vec::new();
    }
    let count_u128 = u128::try_from(count).unwrap_or(u128::MAX);
    let threshold = count_u128.saturating_mul(2);
    let mut width = 1usize;
    let mut space = BASE_U128;
    while space <= threshold {
        width = width.saturating_add(1);
        space = space.saturating_mul(BASE_U128);
    }
    let denom = count_u128.saturating_add(1);
    let mut out = Vec::with_capacity(count);
    if width <= U64_MAX_WIDTH
        && let (Ok(space_u64), Ok(denom_u64), Ok(count_u64)) =
            (u64::try_from(space), u64::try_from(denom), u64::try_from(count))
    {
        let step = space_u64.checked_div(denom_u64).unwrap_or(0);
        let mut buf = [b'0'; U64_MAX_WIDTH];
        for index in 1..=count_u64 {
            let mut value = index.saturating_mul(step);
            for slot in buf.iter_mut().take(width).rev() {
                let rem = usize::try_from(value.checked_rem(BASE_U64).unwrap_or(0)).unwrap_or(0);
                *slot = byte_of(rem);
                value = value.checked_div(BASE_U64).unwrap_or(0);
            }
            let mut end = width;
            while end > 0 && buf.get(end.saturating_sub(1)) == Some(&b'0') {
                end = end.saturating_sub(1);
            }
            let slice = buf.get(..end).unwrap_or_default();
            out.push(std::str::from_utf8(slice).unwrap_or_default().to_owned());
        }
        return out;
    }
    let step = space.checked_div(denom).unwrap_or(0);
    let mut digits = vec![b'0'; width];
    for index in 1..=count_u128 {
        let mut value = index.saturating_mul(step);
        for slot in digits.iter_mut().rev() {
            let rem = usize::try_from(value.checked_rem(BASE_U128).unwrap_or(0)).unwrap_or(0);
            *slot = byte_of(rem);
            value = value.checked_div(BASE_U128).unwrap_or(0);
        }
        let mut end = width;
        while end > 0 && digits.get(end.saturating_sub(1)) == Some(&b'0') {
            end = end.saturating_sub(1);
        }
        let slice = digits.get(..end).unwrap_or_default();
        out.push(std::str::from_utf8(slice).unwrap_or_default().to_owned());
    }
    out
}
