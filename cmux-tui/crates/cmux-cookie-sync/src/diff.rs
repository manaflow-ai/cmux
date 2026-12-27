//! Which cookie domains changed between two fingerprints.
//!
//! Domains are host keys without a leading dot (`.github.com` and
//! `github.com` are one domain for the app's importer). A domain is
//! `removed` when no host key of it is left; any other domain with a host
//! key added, changed or removed is `changed`, and the app re-imports it
//! whole. Both lists are deduplicated and sorted.

use crate::fingerprint::Fingerprint;
use std::cmp::Ordering;

/// What changed between two fingerprints.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Diff {
    pub changed: Vec<String>,
    pub removed: Vec<String>,
}

impl Diff {
    pub fn is_empty(&self) -> bool {
        self.changed.is_empty() && self.removed.is_empty()
    }
}

/// `host_key` without one leading dot.
#[inline]
pub fn domain(host: &str) -> &str {
    host.strip_prefix('.').unwrap_or(host)
}

/// Whether any `host_key` in `fingerprint` normalizes to `dom` via [`domain`].
///
/// Since `domain` strips at most one leading `.`, a host key maps to `dom` iff
/// it is `".{dom}"`, or `dom` itself when `dom` does not start with `.`.
pub(crate) fn domain_present(fingerprint: &Fingerprint, dom: &str, dot_buf: &mut String) -> bool {
    if !dom.starts_with('.') && fingerprint.contains_key(dom) {
        return true;
    }
    dot_buf.clear();
    dot_buf.push('.');
    dot_buf.push_str(dom);
    fingerprint.contains_key(dot_buf.as_str())
}

/// The domains that differ from `old` to `new`.
///
/// Single-pass sorted merge over both `BTreeMap`s: zero allocations when the
/// fingerprints are identical, and O(K log N) presence checks for the K
/// touched domains instead of rebuilding a full-size `BTreeSet` over `new`.
pub fn diff(old: &Fingerprint, new: &Fingerprint) -> Diff {
    let mut touched: Vec<&str> = Vec::new();
    let mut old_iter = old.iter().peekable();
    let mut new_iter = new.iter().peekable();

    while let (Some(&(old_host, old_hash)), Some(&(new_host, new_hash))) =
        (old_iter.peek(), new_iter.peek())
    {
        match old_host.cmp(new_host) {
            Ordering::Equal => {
                if old_hash != new_hash {
                    touched.push(domain(new_host));
                }
                let _ = old_iter.next();
                let _ = new_iter.next();
            }
            Ordering::Less => {
                touched.push(domain(old_host));
                let _ = old_iter.next();
            }
            Ordering::Greater => {
                touched.push(domain(new_host));
                let _ = new_iter.next();
            }
        }
    }
    for (old_host, _) in old_iter {
        touched.push(domain(old_host));
    }
    for (new_host, _) in new_iter {
        touched.push(domain(new_host));
    }

    if touched.is_empty() {
        return Diff::default();
    }

    touched.sort_unstable();
    touched.dedup();

    let mut out = Diff::default();
    let mut dot_buf = String::new();
    for dom in touched {
        if domain_present(new, dom, &mut dot_buf) {
            out.changed.push(dom.to_owned());
        } else {
            out.removed.push(dom.to_owned());
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::{diff, domain};
    use crate::fingerprint::Fingerprint;

    #[test]
    fn double_dot_host_key_presence_is_exact() {
        let mut old = Fingerprint::new();
        old.insert("..example.com".into(), 1);
        old.insert(".example.com".into(), 2);
        let mut new = Fingerprint::new();
        new.insert(".example.com".into(), 2);
        // `..example.com` had domain `.example.com`; only `.example.com`
        // (whose domain is `example.com`) remains in `new`, so `.example.com`
        // is removed, not changed.
        assert_eq!(domain("..example.com"), ".example.com");
        let d = diff(&old, &new);
        assert!(d.changed.is_empty());
        assert_eq!(d.removed, vec![".example.com"]);
    }
}
