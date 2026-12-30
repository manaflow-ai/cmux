//! Just enough URL reading for the configuration rules, without a URL parser
//! (the app FFI links none): an absolute `scheme://authority/path?query#fragment`
//! split into its parts. A string without `://` has no host.

/// An absolute URL's parts. `host` is lowercased, without brackets.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Parts<'a> {
    pub scheme: String,
    pub user: Option<&'a str>,
    pub password: Option<&'a str>,
    pub host: String,
    pub port: Option<&'a str>,
    pub path: &'a str,
    pub query: Option<&'a str>,
    pub fragment: Option<&'a str>,
}

/// Borrowed parts of an absolute URL before case normalization.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct RawParts<'a> {
    pub scheme: &'a str,
    pub user: Option<&'a str>,
    pub password: Option<&'a str>,
    pub host: &'a str,
    pub port: Option<&'a str>,
    pub path: &'a str,
    pub query: Option<&'a str>,
    pub fragment: Option<&'a str>,
}

/// Whether `scheme` is a valid RFC 3986 URL scheme (`ALPHA *( ALPHA / DIGIT / "+" / "-" / "." )`).
pub(crate) fn is_valid_scheme(scheme: &str) -> bool {
    let mut bytes = scheme.bytes();
    bytes.next().is_some_and(|b| b.is_ascii_alphabetic())
        && bytes.all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'))
}

/// Zero-allocation parse of `raw` into borrowed URL slices.
pub(crate) fn parse_raw(raw: &str) -> Option<RawParts<'_>> {
    let (scheme, rest) = raw.split_once("://")?;
    if !is_valid_scheme(scheme) {
        return None;
    }
    let (rest, fragment) = match rest.split_once('#') {
        Some((rest, fragment)) => (rest, Some(fragment)),
        None => (rest, None),
    };
    let (rest, query) = match rest.split_once('?') {
        Some((rest, query)) => (rest, Some(query)),
        None => (rest, None),
    };
    let (authority, path) = match rest.split_once('/') {
        Some((authority, _)) => (authority, rest.strip_prefix(authority).unwrap_or_default()),
        None => (rest, ""),
    };
    let (userinfo, hostport) = match authority.rsplit_once('@') {
        Some((userinfo, hostport)) => (Some(userinfo), hostport),
        None => (None, authority),
    };
    let (user, password) = match userinfo {
        Some(info) => match info.split_once(':') {
            Some((user, password)) => (Some(user), Some(password)),
            None => (Some(info), None),
        },
        None => (None, None),
    };
    let (host, port) = if let Some(bracketed) = hostport.strip_prefix('[') {
        let (host, after) = bracketed.split_once(']')?;
        (host, after.strip_prefix(':'))
    } else {
        match hostport.rsplit_once(':') {
            Some((host, port)) => (host, Some(port)),
            None => (hostport, None),
        }
    };
    Some(RawParts { scheme, user, password, host, port, path, query, fragment })
}

/// The parts of `raw`, or `None` when it is not `scheme://…` with a valid scheme.
pub fn parse(raw: &str) -> Option<Parts<'_>> {
    let parts = parse_raw(raw)?;
    Some(Parts {
        scheme: parts.scheme.to_ascii_lowercase(),
        user: parts.user,
        password: parts.password,
        host: parts.host.to_ascii_lowercase(),
        port: parts.port,
        path: parts.path,
        query: parts.query,
        fragment: parts.fragment,
    })
}

/// The lowercased host of `raw`, `None` when it has none.
pub fn host(raw: &str) -> Option<String> {
    parse_raw(raw)
        .filter(|parts| !parts.host.is_empty())
        .map(|parts| parts.host.to_ascii_lowercase())
}

/// Whether `raw` names this machine (or no host at all, which reaches nothing but this machine).
pub fn is_loopback(raw: &str) -> bool {
    match parse_raw(raw).map(|parts| parts.host).filter(|host| !host.is_empty()) {
        None => true,
        Some(host) => host.eq_ignore_ascii_case("localhost") || matches!(host, "127.0.0.1" | "::1"),
    }
}

/// Whether `raw` is a bare origin: https, a host, and no credentials, port, path, query or fragment.
pub fn is_bare_https_origin(raw: &str) -> bool {
    parse_raw(raw).is_some_and(|parts| {
        parts.scheme.eq_ignore_ascii_case("https")
            && !parts.host.is_empty()
            && parts.user.is_none()
            && parts.password.is_none()
            && parts.port.is_none()
            && (parts.path.is_empty() || parts.path == "/")
            && parts.query.is_none()
            && parts.fragment.is_none()
    })
}

#[cfg(test)]
#[path = "origin_tests.rs"]
mod tests;
