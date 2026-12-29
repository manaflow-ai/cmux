//! Which device opens a web link the person opens on the phone: a link in a
//! terminal, which the Mac's shell printed, tapped on the phone, or one a
//! program in a terminal the phone drives asks a browser for (the daemon's
//! `offer-link-to-phone`). The phone's `link_open_side` (cmux-mobile-link-ffi)
//! and the daemon read this one classifier.
//!
//! A public address (github.com) opens on the phone, in a browser with
//! Safari's passkeys. An address only the Mac can reach opens on the Mac, as
//! the Mac's Cmd-click does: its loopback (a dev server), a LAN or tailnet
//! host, a bare host name. Anything that is not an `http(s)` page opens nowhere.
//!
//! Hosts are read the way a browser reads them (WHATWG, the `url` crate):
//! lowercased, IDN as punycode, `2130706433` as `127.0.0.1`, userinfo apart
//! from the host, so `https://github.com@127.0.0.1/` is the Mac's loopback.

use std::net::{Ipv4Addr, Ipv6Addr};

use url::{Host, Url};

/// Where a web link opened on the phone goes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LinkSide {
    /// A public address: the phone's own browser.
    Phone,
    /// An address only the Mac can reach: a browser tab on the Mac.
    Mac,
    /// Not a web page (`javascript:`, `file:`, an app's scheme, no host).
    NotWeb,
}

/// Name suffixes that resolve only on the Mac's own network: mDNS, MagicDNS,
/// the private-use names routers and companies hand out, and `.test` (RFC
/// 6761: never on the public internet, only in the Mac's own resolver).
const MAC_NETWORK_SUFFIXES: [&str; 7] =
    [".localhost", ".local", ".ts.net", ".lan", ".home.arpa", ".internal", ".test"];

/// Which device opens `text`, a link the person opened on the phone.
pub fn link_side(text: &str) -> LinkSide {
    let text = text.trim();
    if let Some(side) = fast_link_side(text) {
        return side;
    }
    let Ok(url) = Url::parse(text) else {
        return if port_only(text) { LinkSide::Mac } else { LinkSide::NotWeb };
    };
    if !matches!(url.scheme(), "http" | "https") {
        return LinkSide::NotWeb;
    }
    match url.host() {
        None => LinkSide::NotWeb,
        Some(Host::Ipv4(ip)) => side_of_v4(ip),
        Some(Host::Ipv6(ip)) => side_of_v6(ip),
        Some(Host::Domain(name)) => side_of_name(name),
    }
}

/// Single-pass zero-allocation ASCII fast path for plain `http(s)://` URLs and
/// non-http schemes; returns `None` to fall back to full WHATWG `Url::parse`
/// for anything with control/non-ASCII bytes in scheme/authority, userinfo,
/// IPv6, percent-encoding, punycode, backslashes, or non-canonical IPv4 forms.
fn fast_link_side(text: &str) -> Option<LinkSide> {
    let bytes = text.as_bytes();
    if bytes.is_empty() {
        return Some(LinkSide::NotWeb);
    }
    let rest = if bytes.get(..7).is_some_and(|p| p.eq_ignore_ascii_case(b"http://")) {
        text.get(7..)?
    } else if bytes.get(..8).is_some_and(|p| p.eq_ignore_ascii_case(b"https://")) {
        text.get(8..)?
    } else {
        let Some(colon) = text.find(':') else {
            return Some(LinkSide::NotWeb);
        };
        let scheme = bytes.get(..colon)?;
        if scheme.iter().any(|&b| !(0x20..0x80).contains(&b))
            || scheme.eq_ignore_ascii_case(b"http")
            || scheme.eq_ignore_ascii_case(b"https")
        {
            return None;
        }
        return Some(LinkSide::NotWeb);
    };

    // Single pass over authority (up to `/`, `?`, `#`, or end of input): validates host & port
    // bytes, tracks dot positions and punycode labels, and never scans path/query/fragment.
    let rbytes = rest.as_bytes();
    let mut colon_pos: Option<usize> = None;
    let mut last_dot_pos: Option<usize> = None;
    let mut prev_was_dot = false;
    let mut label_start = 0usize;
    let mut port_val = 0u32;
    let mut port_digits = 0usize;
    let mut auth_end = rbytes.len();

    for (i, &b) in rbytes.iter().enumerate() {
        if matches!(b, b'/' | b'?' | b'#') {
            auth_end = i;
            break;
        }
        if let Some(colon) = colon_pos {
            // Inside port segment: must be ASCII digits forming a valid u16.
            let _ = colon;
            if !b.is_ascii_digit() {
                return None;
            }
            port_digits = port_digits.saturating_add(1);
            if port_digits > 5 {
                return None;
            }
            port_val =
                port_val.saturating_mul(10).saturating_add(u32::from(b.saturating_sub(b'0')));
            if port_val > u32::from(u16::MAX) {
                return None;
            }
        } else if b == b':' {
            colon_pos = Some(i);
        } else if b == b'.' {
            if i == 0 || prev_was_dot {
                return None;
            }
            last_dot_pos = Some(i);
            prev_was_dot = true;
            label_start = i.saturating_add(1);
        } else if b.is_ascii_alphanumeric() || b == b'-' {
            // Check for `xn--` punycode label start (defer to IDNA validation).
            if i == label_start
                && (b == b'x' || b == b'X')
                && rbytes
                    .get(i..i.saturating_add(4))
                    .is_some_and(|p| p.eq_ignore_ascii_case(b"xn--"))
            {
                return None;
            }
            prev_was_dot = false;
        } else {
            // `@`, `[`, `]`, `%`, `\`, space, control, non-ASCII, or punctuation -> fallback.
            return None;
        }
    }

    if auth_end == 0 {
        return Some(LinkSide::NotWeb);
    }
    let host_end = colon_pos.unwrap_or(auth_end);
    if host_end == 0 {
        // `http://:3000/` (empty host with port): valid port -> Mac, else NotWeb.
        return Some(if port_digits > 0 { LinkSide::Mac } else { LinkSide::NotWeb });
    }
    let trimmed_end = if prev_was_dot { host_end.saturating_sub(1) } else { host_end };
    if trimmed_end == 0 {
        return None;
    }
    let trimmed = rest.get(..trimmed_end)?;
    let last_label_start = if prev_was_dot {
        // `prev_was_dot` means `host_end - 1` was the trailing dot; find dot before it if any.
        trimmed.rfind('.').map_or(0, |d| d.saturating_add(1))
    } else {
        last_dot_pos.map_or(0, |d| d.saturating_add(1))
    };
    if rbytes.get(last_label_start).is_some_and(u8::is_ascii_digit) {
        let ip = parse_canonical_ipv4(trimmed)?;
        return Some(side_of_v4(ip));
    }
    Some(side_of_ascii_name(trimmed, last_label_start > 0))
}

/// Parses a strictly canonical 4-octet decimal IPv4 address (no leading zeros,
/// hex, octal, or shorthand forms like `2130706433`).
fn parse_canonical_ipv4(text: &str) -> Option<Ipv4Addr> {
    let mut octets = [0u8; 4];
    let mut parts = text.split('.');
    for slot in &mut octets {
        let part = parts.next()?;
        let bytes = part.as_bytes();
        if bytes.is_empty() || bytes.len() > 3 || (bytes.len() > 1 && bytes.first() == Some(&b'0'))
        {
            return None;
        }
        let mut val = 0u16;
        for &b in bytes {
            if !b.is_ascii_digit() {
                return None;
            }
            val = val.saturating_mul(10).saturating_add(u16::from(b.saturating_sub(b'0')));
        }
        *slot = u8::try_from(val).ok()?;
    }
    parts.next().is_none().then_some(Ipv4Addr::from(octets))
}

fn ends_with_ignore_ascii_case(haystack: &str, suffix: &str) -> bool {
    haystack
        .len()
        .checked_sub(suffix.len())
        .and_then(|start| haystack.as_bytes().get(start..))
        .is_some_and(|tail| tail.eq_ignore_ascii_case(suffix.as_bytes()))
}

fn side_of_ascii_name(name: &str, has_dot: bool) -> LinkSide {
    if name.is_empty() {
        return LinkSide::NotWeb;
    }
    // A bare host name resolves through the Mac's search domains or hosts file.
    if !has_dot {
        return LinkSide::Mac;
    }
    // Quick last-byte filter skips all 7 suffix checks for `.com`, `.org`, `.io`, `.dev`, etc.
    let mac_network = match name.as_bytes().last().map(u8::to_ascii_lowercase) {
        Some(b't') => {
            ends_with_ignore_ascii_case(name, ".localhost")
                || ends_with_ignore_ascii_case(name, ".ts.net")
                || ends_with_ignore_ascii_case(name, ".test")
        }
        Some(b'l') => {
            ends_with_ignore_ascii_case(name, ".local")
                || ends_with_ignore_ascii_case(name, ".internal")
        }
        Some(b'n') => ends_with_ignore_ascii_case(name, ".lan"),
        Some(b'a') => ends_with_ignore_ascii_case(name, ".home.arpa"),
        _ => false,
    };
    if mac_network { LinkSide::Mac } else { LinkSide::Phone }
}

/// `http://:3000/`: a port with no host, which only the Mac's browser fills in
/// (with its own loopback).
fn port_only(text: &str) -> bool {
    let bytes = text.as_bytes();
    let rest = if bytes.get(..8).is_some_and(|p| p.eq_ignore_ascii_case(b"http://:")) {
        text.get(8..)
    } else if bytes.get(..9).is_some_and(|p| p.eq_ignore_ascii_case(b"https://:")) {
        text.get(9..)
    } else {
        None
    };
    let Some(rest) = rest else {
        return false;
    };
    let port = rest.split(['/', '?', '#']).next().unwrap_or_default();
    !port.is_empty()
        && port.bytes().all(|byte| byte.is_ascii_digit())
        && port.parse::<u16>().is_ok()
}

fn side_of_name(name: &str) -> LinkSide {
    let name = name.strip_suffix('.').unwrap_or(name);
    if name.is_empty() {
        return LinkSide::NotWeb;
    }
    // A bare host name resolves through the Mac's search domains or hosts file.
    let mac_network = MAC_NETWORK_SUFFIXES.iter().any(|suffix| name.ends_with(suffix));
    if name == "localhost" || !name.contains('.') || mac_network {
        return LinkSide::Mac;
    }
    LinkSide::Phone
}

fn side_of_v4(ip: Ipv4Addr) -> LinkSide {
    let [a, b, ..] = ip.octets();
    // 100.64.0.0/10: carrier-grade NAT, where tailnet peers live.
    let shared = a == 100 && (64..=127).contains(&b);
    let local = ip.is_loopback()
        || ip.is_unspecified()
        || a == 0
        || ip.is_link_local()
        || ip.is_broadcast();
    if local || ip.is_private() || shared { LinkSide::Mac } else { LinkSide::Phone }
}

fn side_of_v6(ip: Ipv6Addr) -> LinkSide {
    if let Some(v4) = ip.to_ipv4_mapped() {
        return side_of_v4(v4);
    }
    let [first, ..] = ip.segments();
    // fc00::/7 unique local (tailnet addresses among them), fe80::/10 link-local.
    let unique_local = first & 0xfe00 == 0xfc00;
    let link_local = first & 0xffc0 == 0xfe80;
    if ip.is_loopback() || ip.is_unspecified() || unique_local || link_local {
        LinkSide::Mac
    } else {
        LinkSide::Phone
    }
}

#[cfg(test)]
mod tests {
    use super::{LinkSide, link_side};
    use LinkSide::{Mac, NotWeb, Phone};

    #[test]
    fn each_address_opens_where_it_can_be_reached() {
        let table: &[(&str, LinkSide)] = &[
            // Public pages: the phone.
            ("https://github.com/login", Phone),
            ("https://github.com/manaflow-ai/cmux/pull/1?tab=files#diff", Phone),
            ("http://example.com", Phone),
            ("HTTPS://GitHub.COM/Login", Phone),
            ("https://github.com./login", Phone),
            ("https://example.com:8443/a", Phone),
            ("https://user:secret@github.com/", Phone),
            ("https://bücher.de/", Phone),
            ("https://xn--bcher-kva.de/", Phone),
            ("https://8.8.8.8/", Phone),
            ("https://[2606:4700:4700::1111]/", Phone),
            ("https://100.128.0.1/", Phone),
            ("https://172.32.0.1/", Phone),
            ("https://my.local.example.com/", Phone),
            // The cases of #43061's WebLinkPlaceTests (the Swift classifier this replaces).
            ("https://github.com/manaflow-ai/cmux/pull/1", Phone),
            ("https://github.com", Phone),
            ("http://example.com:8080/x", Phone),
            ("https://docs.swift.org/", Phone),
            ("https://[2606:4700::1111]/", Phone),
            ("https://localhost.example.com/", Phone),
            ("https://GitHub.com./login", Phone),
            ("https://example.test.com/", Phone),
            // The Mac's loopback: a dev server.
            ("http://localhost:3000/", Mac),
            ("http://LOCALHOST:3000", Mac),
            ("http://localhost./", Mac),
            ("http://app.localhost:5173/", Mac),
            ("http://127.0.0.1:8080/", Mac),
            ("http://127.1.2.3/", Mac),
            ("http://2130706433/", Mac),
            ("http://0.0.0.0:8000/", Mac),
            ("http://[::1]:3000/", Mac),
            ("http://[::]/", Mac),
            ("http://[::ffff:127.0.0.1]/", Mac),
            ("http://:3000/", Mac),
            // Userinfo never decides the host.
            ("https://github.com@127.0.0.1/", Mac),
            ("https://localhost:pw@github.com/", Phone),
            // A LAN, link-local or tailnet host.
            ("http://10.0.0.5/", Mac),
            ("http://172.16.0.1/", Mac),
            ("http://172.31.255.255/", Mac),
            ("http://192.168.1.20:8080/", Mac),
            ("http://169.254.10.1/", Mac),
            ("http://100.64.0.1/", Mac),
            ("http://100.127.255.254/", Mac),
            ("http://[fd7a:115c:a1e0::1]/", Mac),
            ("http://[fc00::1]/", Mac),
            ("http://[fe80::1]/", Mac),
            ("http://[::ffff:192.168.0.1]/", Mac),
            ("http://printer.local/", Mac),
            ("http://devbox.tail1234.ts.net:3000/", Mac),
            ("http://router.lan/", Mac),
            ("http://nas.home.arpa/", Mac),
            ("http://db.internal/", Mac),
            ("http://app.test:3000/", Mac),
            // The cases of #43061's WebLinkPlaceTests.
            ("http://LOCALHOST:5173", Mac),
            ("http://127.0.0.1:8000/api", Mac),
            ("http://0.0.0.0:3000", Mac),
            ("http://172.16.4.2/", Mac),
            ("http://169.254.1.1/", Mac),
            ("http://100.101.102.103:3000", Mac),
            ("http://my-mac.local:3000", Mac),
            ("https://box.tail1234.ts.net/", Mac),
            ("http://[fd7a:115c:a1e0::1]:3000/", Mac),
            ("http://router.home.arpa/", Mac),
            ("http://svc.internal/", Mac),
            ("http://[::ffff:127.0.0.1]:3000/", Mac),
            // Broadcast: no page on the internet answers it (WebLinkPlace said phone).
            ("http://255.255.255.255/", Mac),
            // A bare host name, IDN included.
            ("http://devbox:8080/", Mac),
            ("http://devbox./", Mac),
            ("http://ñ/", Mac),
            // Not a web page: nowhere.
            ("javascript:alert(1)", NotWeb),
            ("file:///etc/passwd", NotWeb),
            ("ftp://example.com/", NotWeb),
            ("mailto:a@example.com", NotWeb),
            ("cmux://tab/1", NotWeb),
            ("data:text/html,hi", NotWeb),
            ("http://", NotWeb),
            ("not a url", NotWeb),
            ("", NotWeb),
        ];
        let wrong: Vec<String> = table
            .iter()
            .filter_map(|(text, want)| {
                let got = link_side(text);
                (got != *want).then(|| format!("{text:?}: got {got:?}, want {want:?}"))
            })
            .collect();
        assert!(
            wrong.is_empty(),
            "{} of {} wrong:\n{}",
            wrong.len(),
            table.len(),
            wrong.join("\n")
        );
    }

    fn link_side_ref(text: &str) -> LinkSide {
        let text = text.trim();
        let port_only_ref = |text: &str| {
            let lower = text.to_ascii_lowercase();
            let Some(rest) =
                lower.strip_prefix("http://:").or_else(|| lower.strip_prefix("https://:"))
            else {
                return false;
            };
            let port = rest.split(['/', '?', '#']).next().unwrap_or_default();
            !port.is_empty()
                && port.bytes().all(|byte| byte.is_ascii_digit())
                && port.parse::<u16>().is_ok()
        };
        let Ok(url) = super::Url::parse(text) else {
            return if port_only_ref(text) { Mac } else { NotWeb };
        };
        if !matches!(url.scheme(), "http" | "https") {
            return NotWeb;
        }
        match url.host() {
            None => NotWeb,
            Some(super::Host::Ipv4(ip)) => super::side_of_v4(ip),
            Some(super::Host::Ipv6(ip)) => super::side_of_v6(ip),
            Some(super::Host::Domain(name)) => super::side_of_name(name),
        }
    }

    #[test]
    fn link_side_differential_parity_edge_cases() {
        let cases = [
            "",
            "   ",
            "not a url",
            "http://",
            "https://",
            "http:///",
            "http://:3000/",
            "HTTPS://:8080/?x=1#y",
            "http://:0/",
            "http://:65535",
            "http://:65536/",
            "http://:abc/",
            "http://:/",
            "http:example.com",
            "https:localhost:3000",
            "http\t://example.com/",
            "http://exam\tple.com/",
            "  https://github.com/login  ",
            "HTTPS://GitHub.COM:443/path?a=1#frag",
            "http://localhost:3000/a b",
            "http://LOCALHOST./",
            "http://app.LOCALHOST:5173/",
            "http://printer.LOCAL/",
            "http://box.TS.NET/",
            "http://router.LAN/",
            "http://nas.HOME.ARPA/",
            "http://db.INTERNAL/",
            "http://app.TEST:3000/",
            "http://127.0.0.1:8080/",
            "http://0.0.0.0:8000/",
            "http://0.1.2.3/",
            "http://10.255.255.255/",
            "http://172.15.0.1/",
            "http://172.16.0.1/",
            "http://172.31.255.255/",
            "http://172.32.0.1/",
            "http://192.168.0.1/",
            "http://169.254.0.1/",
            "http://100.63.255.255/",
            "http://100.64.0.0/",
            "http://100.127.255.255/",
            "http://100.128.0.0/",
            "http://255.255.255.255/",
            "http://8.8.8.8/",
            "http://127.1/",
            "http://2130706433/",
            "http://0177.0.0.1/",
            "http://0x7f.0.0.1/",
            "http://127.0.0.01/",
            "http://127.0.0.256/",
            "http://example.com:65536/",
            "http://example.com:abc/",
            "http://example.com::80/",
            "http://example.com:/",
            "http://example..com/",
            "http://example.com../",
            "http://.example.com/",
            "http://./",
            "http://user:pass@127.0.0.1/",
            "http://localhost@github.com/",
            "http://example.com\\@127.0.0.1/",
            "http://[::1]:3000/",
            "http://[::]/",
            "http://[::ffff:127.0.0.1]/",
            "http://[2606:4700::1111]/",
            "http://xn--bcher-kva.de/",
            "http://xn--invalid---.com/",
            "https://bücher.de/",
            "http://devbox/",
            "http://devbox./",
            "http://devbox:8080/",
            "http://a_b.example.com/",
            "http://%31%32%37.0.0.1/",
            "javascript:alert(1)",
            "file:///etc/passwd",
            "ftp://example.com/",
            "cmux://tab/1",
            "mailto:a@b.com",
            "custom+scheme://localhost:3000/",
            "http://example.com/a\tb",
            "http://example.com/\x00/café",
        ];
        let mut h_got = 0xcbf2_9ce4_8422_2325u64;
        let mut h_want = 0xcbf2_9ce4_8422_2325u64;
        for case in cases {
            let got = link_side(case);
            let want = link_side_ref(case);
            assert_eq!(got, want, "link_side parity mismatch on {case:?}");
            h_got = (h_got ^ (got as u64)).wrapping_mul(0x0000_0100_0000_01b3);
            h_want = (h_want ^ (want as u64)).wrapping_mul(0x0000_0100_0000_01b3);
        }
        assert_eq!(h_got, h_want);
    }
}
