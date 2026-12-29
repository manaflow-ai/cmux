//! Where to read a GitHub release asset or archive from on this machine.
//!
//! A Cloud machine's git cache proxy (`cmux host git-cache serve`, crate `cmux-git-cache`)
//! writes [`BASE_FILE`] while it listens and removes it when it stops. For a URL it caches
//! ([`cacheable`]: `github.com/OWNER/REPO/releases/download/...`, `github.com/OWNER/REPO/archive/...`
//! and `codeload.github.com/...`), [`cached_url`] names the same file at the proxy. The proxy
//! answers from its cache when GitHub still names the same bytes (a release asset's id, a
//! codeload archive's ETag), and otherwise redirects to the original URL, so a caller reads
//! identical bytes either way. A caller still tries the original URL itself when the proxied
//! one fails ([`fetch_order`]).
//!
//! Off for one process tree: `CMUX_TRANSPORT_REWRITE=0` ([`SWITCH`], shared with the package
//! manager rewrites). Off on a machine: the proxy is not running, so there is no base file.

use std::path::Path;

/// The switch every transport rewrite shares: `0` turns them off.
pub const SWITCH: &str = "CMUX_TRANSPORT_REWRITE";
/// The proxy's base URL (`http://127.0.0.1:PORT`), present only while it listens.
pub const BASE_FILE: &str = "/run/cmux/git-cache/base";

/// True unless `CMUX_TRANSPORT_REWRITE=0`.
pub fn enabled() -> bool {
    std::env::var(SWITCH).map_or(true, |v| v.trim() != "0")
}

/// The proxy's base URL from `path`, when it names a loopback HTTP listener.
pub fn read_base(path: &Path) -> Option<String> {
    let mut text = std::fs::read_to_string(path).ok()?;
    let trimmed_start = text.trim_start();
    let lead = text.len().saturating_sub(trimmed_start.len());
    let base = trimmed_start.trim_end().trim_end_matches('/');
    let port = base.strip_prefix("http://127.0.0.1:")?;
    if port.is_empty() || !port.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let len = base.len();
    if lead != 0 {
        text.drain(..lead);
    }
    text.truncate(len);
    Some(text)
}

#[inline]
fn valid_segment(s: &str) -> bool {
    !s.is_empty() && s != "." && s != ".." && !s.bytes().any(|b| b == b'?' || b == b'#')
}

/// `url` without `https://` when it is a GitHub release asset or archive the proxy caches.
pub fn cacheable(url: &str) -> Option<&str> {
    let rest = url.strip_prefix("https://")?;
    let (is_github, after_host) = if let Some(after) = rest.strip_prefix("github.com/") {
        (true, after)
    } else if let Some(after) = rest.strip_prefix("codeload.github.com/") {
        (false, after)
    } else {
        return None;
    };
    let mut segs = after_host.split('/');
    let owner = segs.next()?;
    let repo = segs.next()?;
    let kind = segs.next()?;
    if !valid_segment(owner) || !valid_segment(repo) {
        return None;
    }
    let ok = if is_github {
        match kind {
            "releases" => {
                segs.next() == Some("download")
                    && segs.next().is_some_and(valid_segment)
                    && segs.next().is_some_and(valid_segment)
                    && segs.next().is_none()
            }
            "archive" => segs.next().is_some_and(valid_segment) && segs.all(valid_segment),
            _ => false,
        }
    } else {
        matches!(kind, "tar.gz" | "zip" | "legacy.tar.gz" | "legacy.zip")
            && segs.next().is_some_and(valid_segment)
            && segs.all(valid_segment)
    };
    ok.then_some(rest)
}

/// The proxied URL of `url` for a proxy at `base`, if it caches `url`.
pub fn rewrite(url: &str, base: &str) -> Option<String> {
    let rest = cacheable(url)?;
    let trimmed = base.trim_end_matches('/');
    let mut out = String::with_capacity(trimmed.len().saturating_add(1).saturating_add(rest.len()));
    out.push_str(trimmed);
    out.push('/');
    out.push_str(rest);
    Some(out)
}

/// The proxied URL of `url` on this machine: `None` when the switch is off, no proxy listens
/// or the proxy does not cache `url`.
pub fn cached_url(url: &str) -> Option<String> {
    if !enabled() {
        return None;
    }
    rewrite(url, &read_base(Path::new(BASE_FILE))?)
}

/// The URLs to try in order: the proxied one first (when there is one), then `url` itself.
pub fn fetch_order(url: &str) -> Vec<String> {
    match cached_url(url) {
        Some(proxied) => vec![proxied, url.to_owned()],
        None => vec![url.to_owned()],
    }
}

#[cfg(test)]
#[path = "tests.rs"]
mod tests;
