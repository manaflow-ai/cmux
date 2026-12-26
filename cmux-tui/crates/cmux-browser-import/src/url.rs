//! URLs worth importing: web pages and files, never browser-internal pages
//! (`ImportableURL` in `BrowserTime.swift`), and a template's host
//! (`ImportedSearchEngine.host`).
//!
//! A reader keeps the source's text: the app turns it into a `URL` with `URL(string:)` when it
//! decodes the result, as the Swift reader did, so the URL is Foundation's own.

const SCHEMES: [&str; 4] = ["http", "https", "file", "ftp"];

/// SQL filter for the same schemes, so `LIMIT` counts only importable rows.
pub fn sql_filter(column: &str) -> String {
    format!(
        "({column} LIKE 'http:%' OR {column} LIKE 'https:%' OR {column} LIKE 'file:%' OR {column} LIKE 'ftp:%')"
    )
}

/// The scheme of `text` (RFC 3986: a letter, then letters, digits, `+`, `-` and `.`, then `:`).
pub fn scheme(text: &str) -> Option<&str> {
    let (scheme, _) = text.split_once(':')?;
    let mut bytes = scheme.bytes();
    let first = bytes.next()?;
    (first.is_ascii_alphabetic()
        && bytes.all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.')))
    .then_some(scheme)
}

/// `text` when its scheme is http, https, file or ftp (any case).
pub fn importable(text: &str) -> Option<&str> {
    let found = scheme(text)?;
    SCHEMES.iter().any(|allowed| found.eq_ignore_ascii_case(allowed)).then_some(text)
}

/// The host of an absolute URL (`URL.host()`), lowercased: the authority after `scheme://`,
/// without user info, port or IPv6 brackets. None without an authority or with an empty host.
pub fn host(text: &str) -> Option<String> {
    let scheme = scheme(text)?;
    let rest = text.get(scheme.len()..)?.strip_prefix("://")?;
    let authority = rest.split(['/', '?', '#']).next().unwrap_or_default();
    let host_port = authority.rsplit_once('@').map_or(authority, |(_, host)| host);
    let host = if let Some(bracketed) = host_port.strip_prefix('[') {
        bracketed.split_once(']').map(|(inner, _)| inner)?
    } else {
        host_port.split_once(':').map_or(host_port, |(host, _)| host)
    };
    if host.is_empty() {
        return None;
    }
    if !host.as_bytes().contains(&b'%') {
        return Some(if host.is_ascii() { host.to_ascii_lowercase() } else { host.to_lowercase() });
    }
    let decoded = percent_decode(host);
    Some(if decoded.is_ascii() { decoded.to_ascii_lowercase() } else { decoded.to_lowercase() })
}

#[inline]
fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// `%XX` decoded (`removingPercentEncoding`, lenient: a bad escape stays as it is).
pub fn percent_decode(text: &str) -> String {
    let bytes = text.as_bytes();
    if !bytes.contains(&b'%') {
        return text.to_owned();
    }
    let mut out = Vec::with_capacity(bytes.len());
    let mut index = 0usize;
    while let Some(&byte) = bytes.get(index) {
        if byte == b'%'
            && let Some(&h1) = bytes.get(index.saturating_add(1))
            && let Some(&h2) = bytes.get(index.saturating_add(2))
            && let (Some(hi), Some(lo)) = (hex_nibble(h1), hex_nibble(h2))
        {
            out.push((hi << 4) | lo);
            index = index.saturating_add(3);
            continue;
        }
        out.push(byte);
        index = index.saturating_add(1);
    }
    String::from_utf8_lossy(&out).into_owned()
}
