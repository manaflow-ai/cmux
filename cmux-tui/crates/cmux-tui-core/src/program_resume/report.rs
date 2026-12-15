//! One OSC 7577 report body, checked in the specification's order
//! (docs/program-resume.md, "Validation"): the mac and the time first, so a
//! report that fails either is ignored and changes nothing; then the owner
//! pid; then every other rule, whose failure rejects the report (the caller
//! removes the owner's records).

use base64::Engine as _;
use sha2::Digest as _;

/// The clock window the specification asks for.
pub(crate) const TIME_WINDOW_SECS: u64 = 60;
/// Elements kept per command; the minimum a terminal must take is 64.
pub(crate) const MAX_ARGV: usize = 256;
/// Keys this terminal implements (what `need` may name).
const IMPLEMENTED: &[&str] = &["pid", "time", "mac", "argv", "cwd", "clear", "need"];

/// What one report asks for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Verdict {
    /// No effect at all: reserved body, bad or missing mac, bad or stale
    /// time, no usable pid.
    Ignore,
    /// Verified but not accepted: remove every record of `pid`.
    Reject { pid: u32, time: u64, why: &'static str },
    /// Remove the record of `pid`.
    Clear { pid: u32, time: u64 },
    /// Keep (or replace) the record of `pid`.
    Report { pid: u32, time: u64, argv: Vec<String>, cwd: Option<String> },
}

/// Checks `body` (the bytes after `7577;`) against the pane's `token` at
/// `now_secs`. `last_time(pid)` is the time of the last accepted report of
/// that pid on this pane.
pub(crate) fn evaluate(
    body: &[u8],
    token: &str,
    now_secs: u64,
    last_time: impl Fn(u32) -> Option<u64>,
) -> Verdict {
    if body == b"?" {
        return Verdict::Ignore;
    }
    // The mac is the last key: the body ends with `:mac=` and 64 hex digits.
    let Some(at) = find_last(body, b":mac=") else { return Verdict::Ignore };
    let (Some(signed), Some(mac)) = (body.get(..at), body.get(at.saturating_add(5)..)) else {
        return Verdict::Ignore;
    };
    if mac.len() != 64 || !mac.iter().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(b)) {
        return Verdict::Ignore;
    }
    let mut hasher = sha2::Sha256::new();
    hasher.update(signed);
    hasher.update(b":");
    hasher.update(token.as_bytes());
    let expected = hex_lower(&hasher.finalize());
    if !constant_time_eq(expected.as_bytes(), mac) {
        return Verdict::Ignore;
    }
    // Pairs, without judging them yet: a malformed or repeated pair rejects
    // only after the time and the owner are known.
    let mut pairs: Vec<(&[u8], &[u8])> = Vec::new();
    let mut malformed = false;
    for pair in signed.split(|b| *b == b':') {
        match pair.iter().position(|b| *b == b'=').and_then(|eq| pair.split_at_checked(eq)) {
            Some((key, value)) => {
                let value = value.get(1..).unwrap_or_default();
                if key.is_empty()
                    || !key.iter().all(u8::is_ascii_lowercase)
                    || !value.iter().all(|b| b.is_ascii_alphanumeric() || b"_.,+/=-".contains(b))
                {
                    malformed = true;
                }
                pairs.push((key, value));
            }
            None => malformed = true,
        }
    }
    let first = |key: &[u8]| pairs.iter().find(|(k, _)| *k == key).map(|(_, v)| *v);
    let Some(time) = first(b"time").and_then(decimal) else { return Verdict::Ignore };
    if now_secs.abs_diff(time) > TIME_WINDOW_SECS {
        return Verdict::Ignore;
    }
    let Some(pid) = first(b"pid").and_then(decimal).and_then(|pid| u32::try_from(pid).ok()) else {
        return Verdict::Ignore;
    };
    if last_time(pid).is_some_and(|last| time < last) {
        return Verdict::Ignore;
    }
    let reject = |why| Verdict::Reject { pid, time, why };
    if malformed {
        return reject("malformed pair");
    }
    for (index, (key, _)) in pairs.iter().enumerate() {
        if pairs.iter().take(index).any(|(earlier, _)| earlier == key) {
            return reject("repeated key");
        }
    }
    if let Some(need) = first(b"need") {
        for key in need.split(|b| *b == b',') {
            if key.is_empty() || !IMPLEMENTED.iter().any(|known| known.as_bytes() == key) {
                return reject("unimplemented need");
            }
        }
    }
    match (first(b"argv"), first(b"clear")) {
        (Some(_), Some(_)) => reject("argv and clear"),
        (None, None) => reject("neither argv nor clear"),
        (None, Some(clear)) if clear == b"1" => Verdict::Clear { pid, time },
        (None, Some(_)) => reject("bad clear"),
        (Some(argv), None) => {
            let mut elements = Vec::new();
            for element in argv.split(|b| *b == b',') {
                if elements.len() == MAX_ARGV {
                    return reject("too many arguments");
                }
                let Some(text) = decode_text(element) else { return reject("bad argument") };
                elements.push(text);
            }
            let Some(program) = elements.first() else { return reject("empty argv") };
            if program.is_empty()
                || program.starts_with('-')
                || (program.contains('/') && !program.starts_with('/'))
            {
                return reject("bad program");
            }
            let cwd = match first(b"cwd") {
                None => None,
                Some(cwd) => match decode_text(cwd) {
                    Some(cwd) if cwd.starts_with('/') => Some(cwd),
                    _ => return reject("bad cwd"),
                },
            };
            Verdict::Report { pid, time, argv: elements, cwd }
        }
    }
}

fn find_last(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    (0..=haystack.len().checked_sub(needle.len())?)
        .rev()
        .find(|&at| haystack.get(at..at.saturating_add(needle.len())) == Some(needle))
}

/// `[1-9][0-9]*` that fits `u64`.
fn decimal(value: &[u8]) -> Option<u64> {
    if value.first().is_none_or(|first| *first == b'0') || !value.iter().all(u8::is_ascii_digit) {
        return None;
    }
    std::str::from_utf8(value).ok()?.parse().ok()
}

/// Standard base64 of UTF-8 text with optional (but then correct) padding,
/// and no control characters (C0, DEL, C1).
fn decode_text(value: &[u8]) -> Option<String> {
    let unpadded_len = value.iter().rposition(|b| *b != b'=').map_or(0, |last| last + 1);
    let (data, padding) = value.split_at(unpadded_len);
    if data.contains(&b'=') || padding.len() > 2 {
        return None;
    }
    if !padding.is_empty() && !value.len().is_multiple_of(4) {
        return None;
    }
    let bytes = base64::engine::general_purpose::STANDARD_NO_PAD.decode(data).ok()?;
    let text = String::from_utf8(bytes).ok()?;
    (!text.chars().any(|c| c.is_control())).then_some(text)
}

fn hex_lower(bytes: &[u8]) -> String {
    let digit = |nibble: u8| char::from_digit(u32::from(nibble), 16).unwrap_or('0');
    bytes.iter().flat_map(|byte| [digit(byte >> 4), digit(byte & 0x0f)]).collect()
}

fn constant_time_eq(left: &[u8], right: &[u8]) -> bool {
    left.len() == right.len() && left.iter().zip(right).fold(0u8, |acc, (l, r)| acc | (l ^ r)) == 0
}
