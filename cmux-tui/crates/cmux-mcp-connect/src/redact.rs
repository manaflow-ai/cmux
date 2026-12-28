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
const fn build_prefix_table(pos: usize) -> [u8; 128] {
    let mut table = [0u8; 128];
    let mut idx = 0usize;
    while idx < PREFIXES.len() {
        let b = PREFIXES[idx][pos];
        let bit = 1u8 << idx;
        table[b as usize] |= bit;
        if b >= b'a' && b <= b'z' {
            table[(b - 32) as usize] |= bit;
        }
        idx += 1;
    }
    table
}

const B0_MASK: [u8; 128] = build_prefix_table(0);
const B1_MASK: [u8; 128] = build_prefix_table(1);

#[inline]
fn is_secret_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~' | b'+' | b'/' | b'=' | b'%')
}

#[inline]
fn is_ident_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

#[inline]
fn match_key_sep(bytes: &[u8], i: usize, key: &[u8]) -> Option<usize> {
    let after_key = i + key.len();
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
                sep += 1;
            }
            b'"' | b'\'' | b' ' => sep += 1,
            _ => break,
        }
    }
    has_delim.then_some(after_key + sep)
}

#[inline]
fn check_candidate(bytes: &[u8], i: usize, mask: u8) -> Option<usize> {
    if mask == 1 {
        return bytes
            .get(i..i + 7)
            .is_some_and(|s| s.eq_ignore_ascii_case(b"bearer "))
            .then_some(i + 7);
    }
    if i > 0 && bytes.get(i - 1).is_some_and(|&p| is_ident_byte(p)) {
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

    while let (Some(&b0), Some(&b1)) = (bytes.get(i), bytes.get(i + 1)) {
        let mask = B0_MASK.get(usize::from(b0)).copied().unwrap_or(0)
            & B1_MASK.get(usize::from(b1)).copied().unwrap_or(0);
        if mask != 0
            && let Some(start) = check_candidate(bytes, i, mask)
        {
            let mut end = start;
            while bytes.get(end).is_some_and(|&c| is_secret_byte(c)) {
                end += 1;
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
        i += 1;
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
