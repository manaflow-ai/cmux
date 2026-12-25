//! Panic-free string helpers shared by both policies: production code in
//! this crate never indexes or slices (plans/cmux-next/rust-panic-free.md).

/// `text` split before the first character `is_delimiter` accepts; the whole
/// text and `""` when none does.
pub(crate) fn split_before(text: &str, is_delimiter: impl FnMut(char) -> bool) -> (&str, &str) {
    text.find(is_delimiter).and_then(|at| text.split_at_checked(at)).unwrap_or((text, ""))
}

/// Appends `%HH` (upper-case hex) for `byte` without going through `std::fmt`.
#[inline]
pub(crate) fn push_percent_byte(out: &mut String, byte: u8) {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    out.push('%');
    if let Some(&hi) = HEX.get(usize::from(byte >> 4)) {
        out.push(char::from(hi));
    }
    if let Some(&lo) = HEX.get(usize::from(byte & 0x0f)) {
        out.push(char::from(lo));
    }
}

/// Parses 4 dot-separated `u8` octets without heap allocation.
pub(crate) fn parse_ipv4_octets(host: &str) -> Option<[u8; 4]> {
    let mut parts = host.split('.');
    let a = parts.next()?.parse::<u8>().ok()?;
    let b = parts.next()?.parse::<u8>().ok()?;
    let c = parts.next()?.parse::<u8>().ok()?;
    let d = parts.next()?.parse::<u8>().ok()?;
    if parts.next().is_some() {
        return None;
    }
    Some([a, b, c, d])
}

/// ASCII case-insensitive `starts_with` without allocation.
#[inline]
pub(crate) fn starts_with_ignore_ascii_case(text: &str, prefix: &str) -> bool {
    text.get(..prefix.len()).is_some_and(|head| head.eq_ignore_ascii_case(prefix))
}

/// ASCII case-insensitive check for `host == suffix || host.ends_with(".{suffix}")`.
#[inline]
pub(crate) fn has_domain_suffix_ignore_ascii_case(host: &str, suffix: &str) -> bool {
    if host.len() == suffix.len() {
        return host.eq_ignore_ascii_case(suffix);
    }
    let Some(dot_pos) = host.len().checked_sub(suffix.len().saturating_add(1)) else {
        return false;
    };
    host.as_bytes().get(dot_pos) == Some(&b'.')
        && host
            .get(dot_pos.saturating_add(1)..)
            .is_some_and(|tail| tail.eq_ignore_ascii_case(suffix))
}
