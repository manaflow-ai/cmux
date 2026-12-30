use std::borrow::Cow;
use std::net::{Ipv4Addr, Ipv6Addr};

pub(super) fn ends_with_ascii_domain(name: &str, suffix: &str) -> bool {
    if name.eq_ignore_ascii_case(suffix) {
        return true;
    }
    let Some(dot_idx) = name.len().checked_sub(suffix.len().saturating_add(1)) else {
        return false;
    };
    name.as_bytes().get(dot_idx) == Some(&b'.')
        && name
            .get(dot_idx.saturating_add(1)..)
            .is_some_and(|tail| tail.eq_ignore_ascii_case(suffix))
}

fn valid_ascii_port(port: &str) -> bool {
    port.is_empty() || (port.bytes().all(|b| b.is_ascii_digit()) && port.parse::<u16>().is_ok())
}

/// Zero-allocation fast path for ASCII `Host` headers (`localhost[:port]`,
/// IPv4/IPv6 literals, and plain ASCII domains without punycode). Returns
/// `None` for unusual/non-ASCII inputs so the caller falls back to `url::Url`.
pub(super) fn fast_ascii_host_allowed(value: &str, public_suffixes: &[String]) -> Option<bool> {
    if let Some(rest) = value.strip_prefix('[') {
        let (addr, after) = rest.split_once(']')?;
        let port_ok = match after {
            "" => true,
            s => s.strip_prefix(':').is_some_and(valid_ascii_port),
        };
        return (port_ok && addr.parse::<Ipv6Addr>().is_ok()).then_some(true);
    }
    let host = match value.split_once(':') {
        Some((h, port)) => {
            if port.contains(':') || !valid_ascii_port(port) {
                return None;
            }
            h
        }
        None => value,
    };
    if host.is_empty() {
        return Some(false);
    }
    if host.parse::<Ipv4Addr>().is_ok() {
        return Some(true);
    }
    let bytes = host.as_bytes();
    if !bytes.iter().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-'))
        || bytes.windows(2).any(|w| w == b"..")
        || bytes.windows(4).any(|w| w.eq_ignore_ascii_case(b"xn--"))
    {
        return None;
    }
    let name = host.trim_end_matches('.');
    let last_label = name.rsplit('.').next().unwrap_or("");
    if name.is_empty() || !last_label.bytes().any(|b| b.is_ascii_alphabetic()) {
        return None;
    }
    Some(
        ends_with_ascii_domain(name, "localhost")
            || public_suffixes.iter().any(|suffix| ends_with_ascii_domain(name, suffix)),
    )
}

/// The decoded value when one raw query item names the capability
/// parameter. Names are percent-decoded first, so `%5F_chatmux_capability`
/// is caught too.
pub(super) fn capability_query_item(item: &str) -> Option<Cow<'_, str>> {
    if !item.as_bytes().iter().any(|byte| matches!(byte, b'%' | b'+')) {
        let (name, value) = item.split_once('=').unwrap_or((item, ""));
        return (name == super::CAPABILITY_QUERY).then_some(Cow::Borrowed(value));
    }
    let (name, value) = url::form_urlencoded::parse(item.as_bytes()).next()?;
    (name == super::CAPABILITY_QUERY).then_some(value)
}

/// The Referer without the capability parameter. An unparsable Referer
/// that still names the parameter is dropped.
pub(super) fn referer_without_capability(
    referer: &hyper::header::HeaderValue,
) -> Option<hyper::header::HeaderValue> {
    let names_capability =
        |query: &str| query.split('&').any(|item| capability_query_item(item).is_some());
    let Ok(text) = referer.to_str() else { return Some(referer.clone()) };
    if let Some((_, raw_query)) = text.split_once('?') {
        if !raw_query.contains(super::CAPABILITY_QUERY)
            && !raw_query.as_bytes().iter().any(|b| matches!(b, b'%' | b'+'))
        {
            return Some(referer.clone());
        }
    } else {
        return Some(referer.clone());
    }
    let Ok(mut url) = url::Url::parse(text) else {
        return (!names_capability(text.split_once('?').map_or("", |(_, query)| query)))
            .then(|| referer.clone());
    };
    let Some(query) = url.query() else { return Some(referer.clone()) };
    if !names_capability(query) {
        return Some(referer.clone());
    }
    let mut kept = String::with_capacity(query.len());
    for item in query.split('&') {
        if !item.is_empty() && capability_query_item(item).is_none() {
            if !kept.is_empty() {
                kept.push('&');
            }
            kept.push_str(item);
        }
    }
    url.set_query((!kept.is_empty()).then_some(kept.as_str()));
    hyper::header::HeaderValue::from_str(url.as_str()).ok()
}
