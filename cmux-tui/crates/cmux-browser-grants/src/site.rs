//! The site (registrable domain) of a host. Moved here from the browser
//! host's policy so the daemon's grant rows and the host's enforcement
//! name a site the same way: both go through [`normalize_host`], then the
//! full Public Suffix List (ICANN and private sections, zstd-compressed from
//! `Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/Resources/PublicSuffixList.dat`).

use std::collections::HashSet;
use std::net::{Ipv4Addr, Ipv6Addr};
use std::sync::OnceLock;

/// The full Public Suffix List (ICANN and private sections, one punycode rule
/// per line, MPL-2.0), stored zstd-19 compressed (~38 KiB vs ~515 KiB of
/// generated match-tree code from the `psl` crate).
static PSL_DATA: cmux_embed::PackedStr = cmux_embed::packed_str!(include_str!(
    "../../../../Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/Resources/PublicSuffixList.dat"
));

struct PublicSuffixRules {
    exact: HashSet<&'static str>,
    wildcard: HashSet<&'static str>,
    exception: HashSet<&'static str>,
}

impl PublicSuffixRules {
    fn parse(text: &'static str) -> Self {
        let mut exact = HashSet::with_capacity(10_240);
        let mut wildcard = HashSet::with_capacity(320);
        let mut exception = HashSet::with_capacity(16);
        for line in text.lines() {
            let Some(rule) = line.split_whitespace().next() else {
                continue;
            };
            if rule.starts_with("//") {
                continue;
            }
            if let Some(rest) = rule.strip_prefix('!') {
                if !rest.is_empty() {
                    exception.insert(rest);
                }
            } else if let Some(rest) = rule.strip_prefix("*.") {
                if !rest.is_empty() {
                    wildcard.insert(rest);
                }
            } else {
                exact.insert(rule);
            }
        }
        Self { exact, wildcard, exception }
    }

    fn shared() -> &'static Self {
        static RULES: OnceLock<PublicSuffixRules> = OnceLock::new();
        RULES.get_or_init(|| {
            let raw: &'static str =
                Box::leak(PSL_DATA.inflate().to_ascii_lowercase().into_boxed_str());
            Self::parse(raw)
        })
    }

    /// Number of trailing labels forming the known public suffix of `host`
    /// (normalized lowercase ASCII/punycode, no trailing dot), or `None` when
    /// no rule in the Public Suffix List matches (fail closed on unknown TLDs).
    ///
    /// Implements the Mozilla Public Suffix List matching algorithm:
    /// 1. Exception rules (`!rule`) always take precedence over all other rules
    ///    and remove their leftmost label from the suffix.
    /// 2. Otherwise, the matching exact or wildcard (`*.rule`) rule with the
    ///    greatest number of labels prevails.
    fn known_suffix_labels(&self, host: &str, label_starts: &[usize]) -> Option<usize> {
        let count = label_starts.len();
        if count == 0 {
            return None;
        }
        for (start, &offset) in label_starts.iter().enumerate() {
            if let Some(suffix) = host.get(offset..)
                && self.exception.contains(suffix)
            {
                return count.checked_sub(start)?.checked_sub(1).filter(|&len| len > 0);
            }
        }
        for (start, &offset) in label_starts.iter().enumerate() {
            if let Some(suffix) = host.get(offset..)
                && self.exact.contains(suffix)
            {
                return count.checked_sub(start);
            }
            if let Some(&next_offset) = start.checked_add(1).and_then(|idx| label_starts.get(idx))
                && let Some(parent_suffix) = host.get(next_offset..)
                && self.wildcard.contains(parent_suffix)
            {
                return count.checked_sub(start);
            }
        }
        None
    }
}

fn label_starts(host: &str) -> Option<Vec<usize>> {
    if host.is_empty() {
        return None;
    }
    let mut starts = Vec::with_capacity(8);
    let mut cursor: usize = 0;
    for label in host.split('.') {
        if label.is_empty() {
            return None;
        }
        starts.push(cursor);
        cursor = cursor.saturating_add(label.len()).saturating_add(1);
    }
    Some(starts)
}

/// One spelling of a host for grants and matching: lowercase, no trailing
/// dot, a Unicode name in its punycode (IDNA) form, an IP address in its
/// canonical form and an IPv6 address without brackets. `None` when it is
/// not a host.
pub fn normalize_host(host: &str) -> Option<String> {
    let h = host.trim().trim_end_matches('.');
    if h.is_empty() {
        return None;
    }
    let bare = h.strip_prefix('[').and_then(|rest| rest.strip_suffix(']')).unwrap_or(h);
    if let Ok(ip) = bare.parse::<Ipv6Addr>() {
        return Some(ip.to_string());
    }
    if bare.len() != h.len() {
        return None;
    }
    match url::Host::parse(h).ok()? {
        url::Host::Domain(domain) => Some(domain),
        url::Host::Ipv4(ip) => Some(ip.to_string()),
        url::Host::Ipv6(ip) => Some(ip.to_string()),
    }
}

fn is_ip(host: &str) -> bool {
    host.parse::<Ipv4Addr>().is_ok() || host.parse::<Ipv6Addr>().is_ok()
}

/// Whether `host` (normalized) is itself a public suffix on the list
/// (`com`, `co.uk`, `github.io`, `co.ke`).
pub(crate) fn is_public_suffix(host: &str) -> bool {
    let Some(starts) = label_starts(host) else {
        return false;
    };
    PublicSuffixRules::shared().known_suffix_labels(host, &starts) == Some(starts.len())
}

/// The site (registrable domain) of a host, for leases, cookie scoping and
/// storageState. An IP address, a single label, a host whose suffix is not
/// on the list, or one that is not a host at all is its own site, so it
/// never shares a key with another host (fail closed).
pub fn site_of(host: &str) -> String {
    let Some(h) = normalize_host(host) else {
        return host.trim().to_ascii_lowercase();
    };
    if is_ip(&h) || !h.contains('.') {
        return h;
    }
    let Some(starts) = label_starts(&h) else {
        return h;
    };
    let Some(suffix_labels) = PublicSuffixRules::shared().known_suffix_labels(&h, &starts) else {
        return h;
    };
    let Some(domain_idx) = starts.len().checked_sub(suffix_labels).and_then(|n| n.checked_sub(1))
    else {
        // The host is a public suffix itself.
        return h;
    };
    let Some(&domain_start) = starts.get(domain_idx) else {
        return h;
    };
    h.get(domain_start..).map_or(h.clone(), str::to_owned)
}
