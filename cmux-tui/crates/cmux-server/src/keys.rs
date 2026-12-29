//! The baked release keys (server.md 4.2 step 2: current and next;
//! decision SV-R1).
//!
//! Release CI sets `CMUX_SERVER_RELEASE_KEYS` at build time to
//! `<id>:<64 hex public key>[,<id>:<hex>]` (the repository variable of the
//! same name). The value is compiled in with `option_env!`; nothing reads it
//! from the runtime environment, so a process environment cannot widen
//! trust. A build without it has no keys and refuses every manifest
//! (exit 7). A malformed value fails the build, so a release never ships
//! with a key silently dropped.

use std::collections::HashSet;

use cmux_server_core::manifest::TrustedKey;

use crate::host::UNHEX_LUT;

/// The build-time spec; empty when the build had none.
const BAKED_SPEC: &str = match option_env!("CMUX_SERVER_RELEASE_KEYS") {
    Some(spec) => spec,
    None => "",
};

// Checked by the compiler: a malformed build-time spec is a build error.
const _: () = if let Some(reason) = check(BAKED_SPEC) {
    // crash-allow: const evaluation only; a malformed build-time key spec is a compile error, never a runtime panic.
    panic!("{}", reason);
};

fn trim_ascii_spaces(s: &str) -> &str {
    let bytes = s.as_bytes();
    let Some(start) = bytes.iter().position(|&b| !is_space(b)) else {
        return "";
    };
    let end = bytes.iter().rposition(|&b| !is_space(b)).map_or(start, |i| i.saturating_add(1));
    s.get(start..end).unwrap_or("")
}

/// Parses `<id>:<hex>[,…]`. Ids are `[A-Za-z0-9._-]+` and unique; keys are
/// 64 hex digits. Whitespace around an entry is ignored; an empty spec is
/// no keys. Any malformed entry rejects the whole spec.
pub fn parse(spec: &str) -> Result<Vec<TrustedKey>, &'static str> {
    if spec.bytes().all(is_space) {
        return Ok(Vec::new());
    }
    let est = (spec.len() / 66).clamp(1, 32);
    let mut out: Vec<TrustedKey> = Vec::with_capacity(est);
    let mut seen_ids: Option<HashSet<&str>> = None;
    for raw in spec.split(',') {
        let trimmed = trim_ascii_spaces(raw);
        if trimmed.is_empty() {
            return Err("CMUX_SERVER_RELEASE_KEYS has an empty entry");
        }
        let Some((id, hex)) = trimmed.split_once(':') else {
            return Err("CMUX_SERVER_RELEASE_KEYS entry is not <id>:<64 hex>");
        };
        if id.is_empty() {
            return Err("CMUX_SERVER_RELEASE_KEYS entry has an empty id");
        }
        if !id.bytes().all(is_id_byte) {
            return Err("CMUX_SERVER_RELEASE_KEYS id is not [A-Za-z0-9._-]+");
        }
        let hex_bytes = hex.as_bytes();
        if hex_bytes.len() != 64 {
            return Err("CMUX_SERVER_RELEASE_KEYS key is not 64 hex digits");
        }
        let mut public_key = [0u8; 32];
        let (pairs, _) = hex_bytes.as_chunks::<2>();
        for (slot, &[hi_b, lo_b]) in public_key.iter_mut().zip(pairs) {
            let hi = UNHEX_LUT.get(usize::from(hi_b)).copied().unwrap_or(0xFF);
            let lo = UNHEX_LUT.get(usize::from(lo_b)).copied().unwrap_or(0xFF);
            if (hi | lo) & 0xF0 != 0 {
                return Err("CMUX_SERVER_RELEASE_KEYS key is not 64 hex digits");
            }
            *slot = (hi << 4) | lo;
        }
        if let Some(set) = seen_ids.as_mut() {
            if !set.insert(id) {
                return Err("CMUX_SERVER_RELEASE_KEYS repeats a key id");
            }
        } else if out.iter().any(|k| k.id == id) {
            return Err("CMUX_SERVER_RELEASE_KEYS repeats a key id");
        }
        out.push(TrustedKey { id: id.to_owned(), public_key });
        if seen_ids.is_none() && out.len() >= 16 {
            let mut set = HashSet::with_capacity(out.len().saturating_mul(2));
            for raw_prev in spec.split(',').take(out.len()) {
                if let Some((prev_id, _)) = trim_ascii_spaces(raw_prev).split_once(':') {
                    set.insert(prev_id);
                }
            }
            seen_ids = Some(set);
        }
    }
    Ok(out)
}

/// The keys baked into this build.
pub fn baked() -> Vec<TrustedKey> {
    // The compiler already rejected a malformed spec; an error here can
    // only trust nothing (fail closed).
    parse(BAKED_SPEC).unwrap_or_default()
}

const fn nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b.wrapping_sub(b'0')),
        b'a'..=b'f' => Some(b.wrapping_sub(b'a').wrapping_add(10)),
        b'A'..=b'F' => Some(b.wrapping_sub(b'A').wrapping_add(10)),
        _ => None,
    }
}

const fn is_space(b: u8) -> bool {
    matches!(b, b' ' | b'\t' | b'\n' | b'\r')
}

const fn is_id_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-')
}

const fn byte_at(s: &[u8], idx: usize) -> Option<u8> {
    let Some((_, tail)) = s.split_at_checked(idx) else {
        return None;
    };
    match tail.first() {
        Some(&b) => Some(b),
        None => None,
    }
}

/// One entry of `spec` that starts at `start`: the trimmed `[begin, end)`
/// and the index after its comma (`spec.len() + 1` after the last entry).
const fn entry(spec: &[u8], start: usize) -> (usize, usize, usize) {
    let mut stop = start;
    while let Some(b) = byte_at(spec, stop) {
        if b == b',' {
            break;
        }
        stop = stop.saturating_add(1);
    }
    let (mut begin, mut end) = (start, stop);
    while begin < end {
        match byte_at(spec, begin) {
            Some(b) if is_space(b) => begin = begin.saturating_add(1),
            _ => break,
        }
    }
    while end > begin {
        let prev = end.saturating_sub(1);
        match byte_at(spec, prev) {
            Some(b) if is_space(b) => end = prev,
            _ => break,
        }
    }
    (begin, end, stop.saturating_add(1))
}

/// The first `:` in `[begin, end)`.
const fn colon(spec: &[u8], begin: usize, end: usize) -> Option<usize> {
    let mut i = begin;
    while i < end {
        if matches!(byte_at(spec, i), Some(b':')) {
            return Some(i);
        }
        i = i.saturating_add(1);
    }
    None
}

const fn same(spec: &[u8], a: usize, a_end: usize, b: usize, b_end: usize) -> bool {
    let a_len = a_end.saturating_sub(a);
    let b_len = b_end.saturating_sub(b);
    if a_len != b_len {
        return false;
    }
    let mut i = 0;
    while i < a_len {
        match (byte_at(spec, a.saturating_add(i)), byte_at(spec, b.saturating_add(i))) {
            (Some(x), Some(y)) if x == y => {}
            _ => return false,
        }
        i = i.saturating_add(1);
    }
    true
}

/// `None` when `spec` is valid, else why not. `const` so the build-time
/// value is checked by the compiler with the same rules [`parse`] uses.
const fn check(spec: &str) -> Option<&'static str> {
    let spec = spec.as_bytes();
    let mut only_space = true;
    let mut i = 0;
    while let Some(b) = byte_at(spec, i) {
        if !is_space(b) {
            only_space = false;
        }
        i = i.saturating_add(1);
    }
    if only_space {
        return None;
    }
    let mut start = 0;
    while start <= spec.len() {
        let (begin, end, next) = entry(spec, start);
        if begin == end {
            return Some("CMUX_SERVER_RELEASE_KEYS has an empty entry");
        }
        let Some(sep) = colon(spec, begin, end) else {
            return Some("CMUX_SERVER_RELEASE_KEYS entry is not <id>:<64 hex>");
        };
        if sep == begin {
            return Some("CMUX_SERVER_RELEASE_KEYS entry has an empty id");
        }
        let mut j = begin;
        while j < sep {
            if !matches!(byte_at(spec, j), Some(b) if is_id_byte(b)) {
                return Some("CMUX_SERVER_RELEASE_KEYS id is not [A-Za-z0-9._-]+");
            }
            j = j.saturating_add(1);
        }
        if end.saturating_sub(sep).saturating_sub(1) != 64 {
            return Some("CMUX_SERVER_RELEASE_KEYS key is not 64 hex digits");
        }
        j = sep.saturating_add(1);
        while j < end {
            if !matches!(byte_at(spec, j), Some(b) if nibble(b).is_some()) {
                return Some("CMUX_SERVER_RELEASE_KEYS key is not 64 hex digits");
            }
            j = j.saturating_add(1);
        }
        // Ids are unique: compare with every earlier entry.
        let mut earlier = 0;
        while earlier < start {
            let (b, e, n) = entry(spec, earlier);
            if let Some(c) = colon(spec, b, e)
                && same(spec, b, c, begin, sep)
            {
                return Some("CMUX_SERVER_RELEASE_KEYS repeats a key id");
            }
            earlier = n;
        }
        start = next;
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_matches_const_check_on_all_error_and_valid_cases() {
        let hex64 = "0123456789abcdef".repeat(4);
        let hex64_upper = hex64.to_ascii_uppercase();
        let spec_20: String = (0..20u8)
            .map(|i| format!("key-{i:02}:{:02x}{}", i, "ab".repeat(31)))
            .collect::<Vec<_>>()
            .join(", ");
        let cases = [
            "",
            "   \t\r\n  ",
            ",",
            "a:00,",
            "no-colon",
            &format!(":{hex64}"),
            &format!("bad/id:{hex64}"),
            "k1:abcd",
            &format!("k1:zz{}", &hex64[2..]),
            &format!("k1:{hex64}, k1:{hex64_upper}"),
            &format!("  k1:{hex64} , k2:{hex64_upper}  "),
            &spec_20,
        ];
        for case in cases {
            let const_err = check(case);
            let runtime = parse(case);
            assert_eq!(
                const_err,
                runtime.as_ref().err().copied(),
                "mismatch between const check and runtime parse for {case:?}"
            );
        }
        let parsed = parse(&spec_20).expect("20 keys valid");
        assert_eq!(parsed.len(), 20);
        assert_eq!(parsed.first().map(|k| k.id.as_str()), Some("key-00"));
        assert_eq!(parsed.get(19).map(|k| k.public_key[0]), Some(19));

        // Duplicate after the HashSet threshold (>16 keys).
        let dup_after_16 = format!("{spec_20}, key-05:{hex64}");
        assert_eq!(check(&dup_after_16), parse(&dup_after_16).err());
        assert!(parse(&dup_after_16).is_err());
    }
}
