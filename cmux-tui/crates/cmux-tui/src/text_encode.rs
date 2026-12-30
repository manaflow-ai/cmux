//! Low-allocation hex and RFC 3986 percent-encoding helpers shared across `cmux-tui`.

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";
const HEX_UPPER: &[u8; 16] = b"0123456789ABCDEF";

#[inline]
fn hex_nibble_lower(nibble: u8) -> u8 {
    HEX_LOWER.get(usize::from(nibble & 0x0f)).copied().unwrap_or(b'0')
}

#[inline]
fn hex_nibble_upper(nibble: u8) -> u8 {
    HEX_UPPER.get(usize::from(nibble & 0x0f)).copied().unwrap_or(b'0')
}

/// Encodes `bytes` as lowercase ASCII hex in a single allocation.
pub(crate) fn hex_lower(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    push_hex_lower(&mut out, bytes);
    out
}

/// Appends lowercase ASCII hex for `bytes` onto `out` without intermediate allocations.
pub(crate) fn push_hex_lower(out: &mut String, bytes: &[u8]) {
    out.reserve(bytes.len() * 2);
    for &b in bytes {
        out.push(hex_nibble_lower(b >> 4) as char);
        out.push(hex_nibble_lower(b) as char);
    }
}

/// Percent-encodes every byte outside RFC 3986 unreserved (`A-Za-z0-9-_.~`) using uppercase hex
/// in a single allocation.
pub(crate) fn percent_encode_unreserved(value: &str) -> String {
    let bytes = value.as_bytes();
    let escaped_count = bytes
        .iter()
        .filter(
            |&&b| !matches!(b, b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~'),
        )
        .count();
    if escaped_count == 0 {
        return value.to_owned();
    }
    let mut out = String::with_capacity(bytes.len() + escaped_count * 2);
    for &b in bytes {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(b as char);
            }
            _ => {
                out.push('%');
                out.push(hex_nibble_upper(b >> 4) as char);
                out.push(hex_nibble_upper(b) as char);
            }
        }
    }
    out
}

/// Escapes XML text entities (`&`, `<`, `>`) in a single pass, fast-pathing clean inputs.
pub(crate) fn xml_escape_text(s: &str) -> String {
    if !s.bytes().any(|b| matches!(b, b'&' | b'<' | b'>')) {
        return s.to_owned();
    }
    let mut out = String::with_capacity(s.len() + 8);
    for ch in s.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            _ => out.push(ch),
        }
    }
    out
}

/// Quotes one systemd unit-file word in double quotes (`\`, `"`, `%`) in a single pass.
pub(crate) fn systemd_quote(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '%' => out.push_str("%%"),
            _ => out.push(ch),
        }
    }
    out.push('"');
    out
}

/// Cached `file.ext:line[:column]` regex for JS/TS/MJS/JSON build diagnostics.
pub(crate) fn js_ts_position_regex() -> Option<&'static regex::Regex> {
    static POSITION_PATTERN: std::sync::LazyLock<Option<regex::Regex>> =
        std::sync::LazyLock::new(|| {
            regex::Regex::new(
                r"((?:[A-Za-z]:)?[A-Za-z0-9_./@~-]*\.(?:m?[jt]sx?|json)):(\d+)(?::(\d+))?",
            )
            .ok()
        });
    POSITION_PATTERN.as_ref()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hex_lower_matches_format_for_all_bytes() {
        let all: Vec<u8> = (0u8..=255).collect();
        let expected: String = all.iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(hex_lower(&all), expected);
        let mut buf = String::from("pre-");
        push_hex_lower(&mut buf, &all);
        assert_eq!(buf, format!("pre-{expected}"));
    }

    #[test]
    fn percent_encode_unreserved_matches_rfc3986_for_all_ascii_and_utf8() {
        let sample = "abcXYZ09-_.~ /?&=+#%\"\\é🚀";
        let expected: String = sample
            .bytes()
            .map(|b| {
                if b.is_ascii_alphanumeric() || b"-_.~".contains(&b) {
                    (b as char).to_string()
                } else {
                    format!("%{b:02X}")
                }
            })
            .collect();
        assert_eq!(percent_encode_unreserved(sample), expected);
        assert_eq!(percent_encode_unreserved("plain_slug-1.2~"), "plain_slug-1.2~");
    }

    #[test]
    fn xml_escape_and_systemd_quote_match_reference() {
        assert_eq!(xml_escape_text("plain/path/bin"), "plain/path/bin");
        assert_eq!(xml_escape_text("a&b<c>d"), "a&amp;b&lt;c&gt;d");
        assert_eq!(systemd_quote("/usr/bin/cmux"), "\"/usr/bin/cmux\"");
        assert_eq!(systemd_quote(r#"a\b"c%d"#), r#""a\\b\"c%%d""#);
    }

    #[test]
    fn js_ts_position_regex_matches_diagnostics() {
        let re = js_ts_position_regex().expect("regex compiles");
        let caps = re.captures("init: src/main.tsx:42:7 SyntaxError").expect("matches");
        assert_eq!(caps.get(1).map(|m| m.as_str()), Some("src/main.tsx"));
        assert_eq!(caps.get(2).map(|m| m.as_str()), Some("42"));
        assert_eq!(caps.get(3).map(|m| m.as_str()), Some("7"));
    }
}
