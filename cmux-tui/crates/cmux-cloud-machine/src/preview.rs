//! A live preview's browser URL: the platform's short-lived authentication bootstrap URL, asked
//! to open a path on the preview. The bootstrap credential stays intact; the preview's server
//! validates `return_to` as a relative path before redirecting.

/// The URL to open for `path` on the preview whose bootstrap URL is `url`: only an `https` URL
/// with a host and no user or password; any other path than `/` replaces `return_to`. None for a
/// URL that is not one (`machine.preview_invalid_url`).
pub fn browser_url(url: &str, path: &str) -> Option<String> {
    let rest = url.strip_prefix("https://")?;
    if url.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return None;
    }
    let authority = rest.split(['/', '?', '#']).next().unwrap_or(rest);
    if authority.contains('@') {
        return None;
    }
    let (host, port) = match authority.strip_prefix('[') {
        Some(bracketed) => bracketed
            .split_once(']')
            .map_or(("", ""), |(host, port)| (host, port.trim_start_matches(':'))),
        None => authority.split_once(':').unwrap_or((authority, "")),
    };
    if !port.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    if host.is_empty() {
        return None;
    }
    if path == "/" {
        return Some(url.to_owned());
    }
    let (before_fragment, fragment) = match url.split_once('#') {
        Some((before, fragment)) => (before, Some(fragment)),
        None => (url, None),
    };
    let (base, query) = before_fragment
        .split_once('?')
        .map_or((before_fragment, None), |(base, query)| (base, Some(query)));
    let mut opened = String::with_capacity(url.len() + path.len() + 16);
    opened.push_str(base);
    opened.push('?');
    let mut has_item = false;
    if let Some(query) = query {
        for item in query.split('&') {
            if !item.is_empty() && item.split('=').next() != Some("return_to") {
                if has_item {
                    opened.push('&');
                }
                opened.push_str(item);
                has_item = true;
            }
        }
    }
    if has_item {
        opened.push('&');
    }
    opened.push_str("return_to=");
    push_encoded(&mut opened, path);
    if let Some(fragment) = fragment {
        opened.push('#');
        opened.push_str(fragment);
    }
    Some(opened)
}

const HEX_UPPER: &[u8; 16] = b"0123456789ABCDEF";

/// Appends `value` percent-encoded for a query value: unreserved characters and `/` `:` `@` stay.
fn push_encoded(out: &mut String, value: &str) {
    for byte in value.bytes() {
        if byte.is_ascii_alphanumeric()
            || matches!(
                byte,
                b'-' | b'.'
                    | b'_'
                    | b'~'
                    | b'/'
                    | b':'
                    | b'@'
                    | b'!'
                    | b'$'
                    | b'\''
                    | b'('
                    | b')'
                    | b'*'
                    | b','
                    | b';'
            )
        {
            out.push(char::from(byte));
        } else if let (Some(&hi), Some(&lo)) =
            (HEX_UPPER.get(usize::from(byte >> 4)), HEX_UPPER.get(usize::from(byte & 0x0f)))
        {
            out.push('%');
            out.push(char::from(hi));
            out.push(char::from(lo));
        }
    }
}

#[cfg(test)]
mod tests;
