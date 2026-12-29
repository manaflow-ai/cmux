//! The site (registrable domain) of a host. Moved here from the browser
//! host's policy so the daemon's grant rows and the host's enforcement
//! name a site the same way: both go through [`normalize_host`], then the
//! full Public Suffix List (the `psl` crate, ICANN and private sections).

use std::borrow::Cow;
use std::net::{Ipv4Addr, Ipv6Addr};

pub(crate) enum NormalizedHost<'a> {
    Domain { host: Cow<'a, str>, has_dot: bool },
    Ip(Cow<'a, str>),
}

/// Fast-path classification for plain ASCII domains without punycode,
/// forbidden characters, empty labels, or numeric last labels (which WHATWG
/// URL host parsing interprets as IPv4).
enum AsciiHostKind {
    PlainLowerDomain { has_dot: bool },
    PlainMixedDomain { has_dot: bool },
    DigitsAndDots,
    NeedsUrlParser,
}

#[inline]
fn classify_ascii_host(h: &str) -> AsciiHostKind {
    let bytes = h.as_bytes();
    let mut has_upper = false;
    let mut has_dot = false;
    let mut all_digits_or_dots = true;
    let mut label_start = 0usize;

    for (i, &b) in bytes.iter().enumerate() {
        match b {
            b'a'..=b'z' => {
                all_digits_or_dots = false;
            }
            b'A'..=b'Z' => {
                all_digits_or_dots = false;
                has_upper = true;
            }
            b'0'..=b'9' => {}
            b'-' => {
                all_digits_or_dots = false;
            }
            b'.' => {
                if i == label_start {
                    return AsciiHostKind::NeedsUrlParser;
                }
                if label_starts_with_xn(bytes, label_start, i) {
                    return AsciiHostKind::NeedsUrlParser;
                }
                has_dot = true;
                label_start = i + 1;
            }
            _ => return AsciiHostKind::NeedsUrlParser,
        }
    }

    if label_start == bytes.len() {
        return AsciiHostKind::NeedsUrlParser;
    }
    if all_digits_or_dots {
        return AsciiHostKind::DigitsAndDots;
    }
    if label_starts_with_xn(bytes, label_start, bytes.len()) {
        return AsciiHostKind::NeedsUrlParser;
    }
    // If the final label begins with an ASCII letter, WHATWG "ends in a
    // number" (decimal, octal, or 0x hex) is guaranteed false.
    let last_first = bytes.get(label_start).copied().unwrap_or(0);
    if !last_first.is_ascii_alphabetic() {
        return AsciiHostKind::NeedsUrlParser;
    }

    if has_upper {
        AsciiHostKind::PlainMixedDomain { has_dot }
    } else {
        AsciiHostKind::PlainLowerDomain { has_dot }
    }
}

#[inline]
fn label_starts_with_xn(bytes: &[u8], start: usize, end: usize) -> bool {
    end.saturating_sub(start) >= 4
        && bytes.get(start).is_some_and(|b| b.eq_ignore_ascii_case(&b'x'))
        && bytes.get(start + 1).is_some_and(|b| b.eq_ignore_ascii_case(&b'n'))
        && bytes.get(start + 2) == Some(&b'-')
        && bytes.get(start + 3) == Some(&b'-')
}

/// True when `s` (after trimming trailing dots) is a plain lowercase ASCII
/// domain with no punycode, uppercase, whitespace, or IPv6 syntax.
#[inline]
pub(crate) fn is_plain_ascii_lower_domain(s: &str) -> bool {
    let h = s.trim_end_matches('.');
    !h.is_empty() && matches!(classify_ascii_host(h), AsciiHostKind::PlainLowerDomain { .. })
}

#[inline]
fn ascii_lower_cow(s: &str) -> Cow<'_, str> {
    if s.bytes().any(|b| b.is_ascii_uppercase()) {
        Cow::Owned(s.to_ascii_lowercase())
    } else {
        Cow::Borrowed(s)
    }
}

pub(crate) fn normalize_host_classified(host: &str) -> Option<NormalizedHost<'_>> {
    let h = host.trim().trim_end_matches('.');
    if h.is_empty() {
        return None;
    }
    if h.as_bytes().iter().any(|&b| matches!(b, b':' | b'[' | b']')) {
        let bare = h.strip_prefix('[').and_then(|rest| rest.strip_suffix(']')).unwrap_or(h);
        if let Ok(ip) = bare.parse::<Ipv6Addr>() {
            return Some(NormalizedHost::Ip(Cow::Owned(ip.to_string())));
        }
        if bare.len() != h.len() {
            return None;
        }
    } else {
        match classify_ascii_host(h) {
            AsciiHostKind::PlainLowerDomain { has_dot } => {
                return Some(NormalizedHost::Domain { host: Cow::Borrowed(h), has_dot });
            }
            AsciiHostKind::PlainMixedDomain { has_dot } => {
                return Some(NormalizedHost::Domain {
                    host: Cow::Owned(h.to_ascii_lowercase()),
                    has_dot,
                });
            }
            AsciiHostKind::DigitsAndDots => {
                // `Ipv4Addr::from_str` accepts only canonical dotted-quads
                // with no leading zeros, so `h` is already canonical.
                if h.parse::<Ipv4Addr>().is_ok() {
                    return Some(NormalizedHost::Ip(Cow::Borrowed(h)));
                }
            }
            AsciiHostKind::NeedsUrlParser => {}
        }
    }
    match url::Host::parse(h).ok()? {
        url::Host::Domain(domain) => {
            let has_dot = domain.as_bytes().contains(&b'.');
            Some(NormalizedHost::Domain { host: Cow::Owned(domain), has_dot })
        }
        url::Host::Ipv4(ip) => Some(NormalizedHost::Ip(Cow::Owned(ip.to_string()))),
        url::Host::Ipv6(ip) => Some(NormalizedHost::Ip(Cow::Owned(ip.to_string()))),
    }
}

/// One spelling of a host for grants and matching: lowercase, no trailing
/// dot, a Unicode name in its punycode (IDNA) form, an IP address in its
/// canonical form and an IPv6 address without brackets. `None` when it is
/// not a host.
pub fn normalize_host(host: &str) -> Option<String> {
    match normalize_host_classified(host)? {
        NormalizedHost::Domain { host, .. } | NormalizedHost::Ip(host) => Some(host.into_owned()),
    }
}

/// Whether `host` (normalized) is itself a public suffix on the list
/// (`com`, `co.uk`, `github.io`, `co.ke`).
pub(crate) fn is_public_suffix(host: &str) -> bool {
    psl::suffix(host.as_bytes())
        .is_some_and(|suffix| suffix.is_known() && suffix.as_bytes() == host.as_bytes())
}

#[inline]
pub(crate) fn domain_from_normalized<'a>(h: Cow<'a, str>) -> Cow<'a, str> {
    let Some(domain) = psl::domain(h.as_bytes()) else {
        // The host is a public suffix itself.
        return h;
    };
    if !domain.suffix().is_known() {
        return h;
    }
    let domain_len = domain.as_bytes().len();
    let Some(start) = h.len().checked_sub(domain_len) else {
        return h;
    };
    if start == 0 {
        return h;
    }
    match h {
        Cow::Borrowed(s) => Cow::Borrowed(s.get(start..).unwrap_or(s)),
        Cow::Owned(mut s) => {
            if s.is_char_boundary(start) {
                s.drain(..start);
            }
            Cow::Owned(s)
        }
    }
}

pub(crate) fn site_of_cow(host: &str) -> Cow<'_, str> {
    match normalize_host_classified(host) {
        None => ascii_lower_cow(host.trim()),
        Some(NormalizedHost::Ip(ip)) => ip,
        Some(NormalizedHost::Domain { host: h, has_dot: false }) => h,
        Some(NormalizedHost::Domain { host: h, has_dot: true }) => domain_from_normalized(h),
    }
}

/// The site (registrable domain) of a host, for leases, cookie scoping and
/// storageState. An IP address, a single label, a host whose suffix is not
/// on the list, or one that is not a host at all is its own site, so it
/// never shares a key with another host (fail closed).
pub fn site_of(host: &str) -> String {
    site_of_cow(host).into_owned()
}
