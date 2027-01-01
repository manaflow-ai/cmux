//! Fractional order keys: base-62 digit strings (`0-9A-Za-z`, so byte order
//! is digit order) compared as strings. A key is never empty and never ends
//! in `0`, so a key always exists between two keys. Appending and prepending
//! grow a key by one digit every 61 steps; repeated inserts at one place grow
//! it faster, so a caller renumbers the siblings ([`spread`]) once a key
//! exceeds [`super::MAX_ORDER_KEY_CHARS`].

const DIGITS: &[u8; 62] = b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
const BASE: usize = 62;
/// The first key of an empty list: the middle digit, so both ends have room.
const FIRST: &str = "V";

#[inline]
fn digit(byte: u8) -> usize {
    match byte {
        b'0'..=b'9' => usize::from(byte.wrapping_sub(b'0')),
        b'A'..=b'Z' => usize::from(byte.wrapping_sub(b'A')).wrapping_add(10),
        b'a'..=b'z' => usize::from(byte.wrapping_sub(b'a')).wrapping_add(36),
        _ => 0,
    }
}

#[inline]
fn char_of(value: usize) -> char {
    DIGITS.get(value).copied().unwrap_or(b'0') as char
}

/// Whether `key` is a well-formed order key.
#[inline]
pub fn is_valid(key: &str) -> bool {
    !key.is_empty() && !key.ends_with('0') && key.bytes().all(|byte| byte.is_ascii_alphanumeric())
}

/// Appends a key after `a` into `out` without intermediate allocations.
fn push_after(mut a: &[u8], out: &mut String) {
    loop {
        let Some((&first_byte, rest)) = a.split_first() else {
            out.push_str(FIRST);
            return;
        };
        let first = digit(first_byte);
        let next = first.saturating_add(1);
        if next < BASE {
            out.push(char_of(next));
            return;
        }
        out.push(char_of(first));
        a = rest;
    }
}

/// A key after `a`.
fn after(a: &str) -> String {
    let mut out = String::with_capacity(a.len().saturating_add(1));
    push_after(a.as_bytes(), &mut out);
    out
}

/// A key before `b` (non-empty, no trailing zero), in a single allocation.
fn before(b: &str) -> String {
    let mut out = String::with_capacity(b.len().saturating_add(2));
    let mut slice = b.as_bytes();
    loop {
        let Some((&first_byte, rest)) = slice.split_first() else {
            out.push_str(FIRST);
            return out;
        };
        let first = digit(first_byte);
        if first >= 2 {
            out.push(char_of(first.saturating_sub(1)));
            return out;
        }
        if first == 1 {
            if !rest.is_empty() {
                out.push('1');
            } else {
                out.push_str("0z");
            }
            return out;
        }
        out.push('0');
        slice = rest;
    }
}

/// A key strictly between `a` and `b` (`a < b`; `a` may be empty), in a single allocation.
fn midpoint(a: &str, b: &str) -> String {
    let (a_bytes, b_bytes) = (a.as_bytes(), b.as_bytes());
    let mut out = String::with_capacity(a_bytes.len().max(b_bytes.len()).saturating_add(2));
    let mut shared = 0usize;
    while let Some(&b_byte) = b_bytes.get(shared) {
        if a_bytes.get(shared).copied().unwrap_or(b'0') != b_byte {
            break;
        }
        out.push(b_byte as char);
        shared = shared.saturating_add(1);
    }
    let rest_a = a_bytes.get(shared..).unwrap_or(&[]);
    let rest_b = b_bytes.get(shared..).unwrap_or(&[]);
    let low = rest_a.first().map_or(0, |&byte| digit(byte));
    let Some(&high_byte) = rest_b.first() else {
        push_after(rest_a, &mut out);
        return out;
    };
    let high = digit(high_byte);
    if high.saturating_sub(low) > 1 {
        out.push(char_of(low.saturating_add(high).div_ceil(2)));
        return out;
    }
    if rest_b.len() > 1 {
        out.push(high_byte as char);
        return out;
    }
    out.push(char_of(low));
    let tail_a = rest_a.get(1..).unwrap_or(&[]);
    push_after(tail_a, &mut out);
    out
}

/// A key strictly between `low` and `high` (either may be absent). A bound
/// that is not a valid key counts as absent; keys that are equal or out of
/// order fall back to a key after `low` (the caller renumbers then, see
/// [`needs_spread`]).
pub fn between(low: Option<&str>, high: Option<&str>) -> String {
    let low = low.filter(|key| is_valid(key));
    let high = high.filter(|key| is_valid(key));
    match (low, high) {
        (None, None) => FIRST.into(),
        (Some(low), None) => after(low),
        (None, Some(high)) => before(high),
        (Some(low), Some(high)) if low < high => midpoint(low, high),
        (Some(low), Some(_)) => after(low),
    }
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
    let mut keys: Vec<String> = Vec::with_capacity(count);
    for _ in 0..count {
        let prev = keys.last().map(String::as_str).or(low);
        keys.push(between(prev, high));
    }
    keys
}

/// `count` evenly spaced short keys (the renumbering of a sibling list).
pub fn spread(count: usize) -> Vec<String> {
    if count == 0 {
        return Vec::new();
    }
    let mut width = 1usize;
    let mut space = BASE as u128;
    let limit = (count as u128).saturating_mul(2);
    while space <= limit {
        width = width.saturating_add(1);
        space = space.saturating_mul(BASE as u128);
    }
    let step = space / (count as u128).saturating_add(1);
    let mut out = Vec::with_capacity(count);
    let mut buf = [b'0'; 32];
    for index in 1..=(count as u128) {
        let mut value = index.saturating_mul(step);
        let used = width.min(buf.len());
        if let Some(window) = buf.get_mut(..used) {
            for slot in window.iter_mut().rev() {
                let rem = usize::try_from(value % (BASE as u128)).unwrap_or(0);
                *slot = DIGITS.get(rem).copied().unwrap_or(b'0');
                value /= BASE as u128;
            }
            let mut end = window.len();
            while end > 0 && window.get(end.saturating_sub(1)) == Some(&b'0') {
                end = end.saturating_sub(1);
            }
            let text = window.get(..end).and_then(|s| std::str::from_utf8(s).ok()).unwrap_or("");
            out.push(text.to_owned());
        }
    }
    out
}

#[cfg(test)]
#[path = "order_key_wave178_tests.rs"]
mod wave178_tests;
