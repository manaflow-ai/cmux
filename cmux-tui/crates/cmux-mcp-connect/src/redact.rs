//! Secrets out of every line this feature writes (threat model T5): the
//! daemon passes each log, trace and error text through [`redact`].

const MASK: &str = "[redacted]";

const PREFIXES: [[u8; 2]; 8] = [
    *b"be", // 0: bearer
    *b"ac", // 1: access_token
    *b"ap", // 2: api_key, apikey
    *b"re", // 3: refresh_token
    *b"id", // 4: id_token
    *b"cl", // 5: client_secret
    *b"co", // 6: code_verifier, code
    *b"pa", // 7: password
];

#[allow(
    clippy::indexing_slicing,
    reason = "compile-time const table construction over fixed-size ASCII prefix arrays"
)]
const fn build_prefix_table(pos: usize) -> [u8; 256] {
    let mut table = [0u8; 256];
    let mut idx = 0usize;
    while idx < PREFIXES.len() {
        let b = PREFIXES[idx][pos];
        let bit = 1u8 << idx;
        table[b as usize] |= bit;
        if b >= b'a' && b <= b'z' {
            table[b.saturating_sub(32) as usize] |= bit;
        }
        idx = idx.saturating_add(1);
    }
    table
}

#[allow(
    clippy::indexing_slicing,
    reason = "compile-time const 256-byte LUT construction for secret byte classification"
)]
const fn build_secret_byte_table() -> [bool; 256] {
    let mut table = [false; 256];
    let mut byte = 0u8;
    loop {
        table[byte as usize] = byte.is_ascii_alphanumeric()
            || matches!(byte, b'-' | b'_' | b'.' | b'~' | b'+' | b'/' | b'=' | b'%');
        if byte == u8::MAX {
            break;
        }
        byte = byte.saturating_add(1);
    }
    table
}

const B0_MASK: [u8; 256] = build_prefix_table(0);
const B1_MASK: [u8; 256] = build_prefix_table(1);
const SECRET_BYTE: [bool; 256] = build_secret_byte_table();

#[inline]
fn is_secret_byte(b: u8) -> bool {
    SECRET_BYTE.get(usize::from(b)).copied().unwrap_or(false)
}

#[inline]
fn is_ident_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

#[inline]
fn match_key_sep(bytes: &[u8], i: usize, key: &[u8]) -> Option<usize> {
    let after_key = i.saturating_add(key.len());
    let head = bytes.get(i..after_key)?;
    if !head.eq_ignore_ascii_case(key) {
        return None;
    }
    let rest = bytes.get(after_key..)?;
    let mut sep = 0usize;
    let mut has_delim = false;
    while let Some(&b) = rest.get(sep) {
        match b {
            b':' | b'=' => {
                has_delim = true;
                sep = sep.saturating_add(1);
            }
            b'"' | b'\'' | b' ' => sep = sep.saturating_add(1),
            _ => break,
        }
    }
    has_delim.then_some(after_key.saturating_add(sep))
}

#[inline]
fn check_candidate(bytes: &[u8], i: usize, mask: u8) -> Option<usize> {
    if mask == 1 {
        let after_bearer = i.saturating_add(7);
        return bytes
            .get(i..after_bearer)
            .is_some_and(|s| s.eq_ignore_ascii_case(b"bearer "))
            .then_some(after_bearer);
    }
    if i.checked_sub(1).and_then(|prev| bytes.get(prev)).is_some_and(|&p| is_ident_byte(p)) {
        return None;
    }
    match mask {
        2 => match_key_sep(bytes, i, b"access_token"),
        4 => match_key_sep(bytes, i, b"api_key").or_else(|| match_key_sep(bytes, i, b"apikey")),
        8 => match_key_sep(bytes, i, b"refresh_token"),
        16 => match_key_sep(bytes, i, b"id_token"),
        32 => match_key_sep(bytes, i, b"client_secret"),
        64 => {
            match_key_sep(bytes, i, b"code_verifier").or_else(|| match_key_sep(bytes, i, b"code"))
        }
        128 => match_key_sep(bytes, i, b"password"),
        _ => None,
    }
}

/// `text` with bearer tokens and secret-named values masked.
pub fn redact(text: &str) -> String {
    let bytes = text.as_bytes();
    if bytes.len() < 5 {
        return text.to_owned();
    }
    let mut out: Option<String> = None;
    let mut copied = 0usize;
    let mut i = 0usize;

    while let (Some(&b0), Some(&b1)) = (bytes.get(i), bytes.get(i.saturating_add(1))) {
        let mask = B0_MASK.get(usize::from(b0)).copied().unwrap_or(0)
            & B1_MASK.get(usize::from(b1)).copied().unwrap_or(0);
        if mask != 0
            && let Some(start) = check_candidate(bytes, i, mask)
        {
            let mut end = start;
            while bytes.get(end).is_some_and(|&c| is_secret_byte(c)) {
                end = end.saturating_add(1);
            }
            if end > start {
                let buf = out.get_or_insert_with(|| String::with_capacity(text.len()));
                if let Some(prefix) = text.get(copied..start) {
                    buf.push_str(prefix);
                }
                buf.push_str(MASK);
                copied = end;
            }
            i = end;
            continue;
        }
        i = i.saturating_add(1);
    }

    match out {
        Some(mut buf) => {
            if let Some(tail) = text.get(copied..) {
                buf.push_str(tail);
            }
            buf
        }
        None => text.to_owned(),
    }
}
