//! Text search and omnibar ranking over one profile's bookmarks
//! (plans/cmux-next/bookmarks.md section 5), and the URL rules they use:
//! what counts as the same page and how a URL reads in a list.
//!
//! [`search`] is the manager page's and `cmux bookmark list --search`'s
//! filter: every term in the title or the URL, folders by title, tree
//! order. [`rank`] is the omnibar's and the palette's: every term must
//! start a word of the title, start the host or appear in the URL, and the
//! best-named bookmark of a page wins.

use std::borrow::Cow;
use std::collections::HashMap;

use unicode_normalization::UnicodeNormalization as _;

use cmux_bookmarks_core::{Bookmark, Tree};

/// Bonus over an equal history match: a bookmarked page ranks like a
/// typed one (scores stay below the typed row's 1000).
pub const BOOKMARK_BONUS: f64 = 150.0;
/// Highest score a bookmark gets.
pub const MAX_SCORE: f64 = 999.0;

/// Case, diacritic and width folded text: NFKD, combining marks dropped,
/// lowercased.
pub fn fold(text: &str) -> String {
    if text.is_ascii() {
        return text.to_ascii_lowercase();
    }
    text.nfkd()
        .filter(|character| !unicode_normalization::char::is_combining_mark(*character))
        .flat_map(char::to_lowercase)
        .collect()
}

fn fold_cow(text: &str) -> Cow<'_, str> {
    if text.is_ascii() {
        if !text.bytes().any(|b| b.is_ascii_uppercase()) {
            return Cow::Borrowed(text);
        }
        return Cow::Owned(text.to_ascii_lowercase());
    }
    Cow::Owned(fold(text))
}

#[inline]
fn char_len(s: &str) -> usize {
    if s.is_ascii() { s.len() } else { s.chars().count() }
}

/// Most terms a query uses; the rest are ignored (each term is matched
/// against every node).
pub const MAX_TERMS: usize = 32;

/// Collects up to [`MAX_TERMS`] whitespace-separated slices from `folded` into `out` without
/// allocating a `Vec<String>`.
#[inline]
fn collect_terms<'a>(folded: &'a str, out: &mut [&'a str; MAX_TERMS]) -> usize {
    let mut len = 0usize;
    for term in folded.split_whitespace().take(MAX_TERMS) {
        if let Some(slot) = out.get_mut(len) {
            *slot = term;
            len = len.saturating_add(1);
        }
    }
    len
}

/// The folded terms of `text`, split at white space, at most
/// [`MAX_TERMS`].
pub fn tokens(text: &str) -> Vec<String> {
    fold_cow(text).split_whitespace().take(MAX_TERMS).map(str::to_string).collect()
}

/// Nodes whose title or URL holds every term of `text`, in tree order
/// (folders match by title). No terms, no results.
pub fn search(tree: &Tree, text: &str) -> Vec<Bookmark> {
    let folded = fold_cow(text);
    let mut term_buf = [""; MAX_TERMS];
    let term_len = collect_terms(&folded, &mut term_buf);
    let terms = term_buf.get(..term_len).unwrap_or_default();
    if terms.is_empty() {
        return Vec::new();
    }
    tree.listing()
        .into_iter()
        .filter(|node| {
            let title = fold_cow(&node.title);
            let mut folded_url: Option<Cow<'_, str>> = None;
            // Terms are split on whitespace and never contain a space, so matching
            // `"{title} {url}"` is equivalent to matching either `title` or `url`.
            terms.iter().all(|&term| {
                if title.contains(term) {
                    return true;
                }
                let Some(raw_url) = node.url.as_deref() else {
                    return false;
                };
                let url = folded_url.get_or_insert_with(|| fold_cow(raw_url));
                url.contains(term)
            })
        })
        .collect()
}

/// One ranked bookmark.
#[derive(Debug, Clone, PartialEq, serde::Serialize)]
pub struct Ranked {
    pub bookmark: Bookmark,
    pub score: f64,
}

/// The score of URL bookmark `node` for `text`, or `None` when a term
/// matches nothing (or `node` is a folder).
pub fn score(node: &Bookmark, text: &str, now_ms: u64) -> Option<f64> {
    let folded = fold_cow(text);
    let mut term_buf = [""; MAX_TERMS];
    let term_len = collect_terms(&folded, &mut term_buf);
    score_terms(node, term_buf.get(..term_len).unwrap_or_default(), now_ms)
}

/// [`score`] with `text` already split into borrowed folded terms.
fn score_terms(node: &Bookmark, terms: &[&str], now_ms: u64) -> Option<f64> {
    let url = node.url.as_deref()?;
    if terms.is_empty() {
        return None;
    }
    let host = stripped_host(url);
    let mut title_folded: Option<Cow<'_, str>> = None;
    let mut url_folded: Option<Cow<'_, str>> = None;
    let mut matched = 0.0;
    let mut covered = 0usize;
    for (index, &term) in terms.iter().enumerate() {
        if index == 0 && !host.is_empty() && host.starts_with(term) {
            matched += 600.0;
            continue;
        }
        let title = title_folded.get_or_insert_with(|| fold_cow(&node.title));
        if let Some(word) = title
            .split(|c: char| !c.is_alphanumeric())
            .find(|word| !word.is_empty() && word.starts_with(term))
        {
            matched += 450.0;
            covered = covered.saturating_add(char_len(term).min(char_len(word)));
        } else {
            let url_text = url_folded.get_or_insert_with(|| fold_cow(display_text_str(url)));
            if url_text.contains(term) {
                matched += 300.0;
            } else {
                return None;
            }
        }
    }
    matched /= terms.len() as f64;
    let title = title_folded.get_or_insert_with(|| fold_cow(&node.title));
    let title_length = char_len(title);
    let coverage = if title_length == 0 { 0.0 } else { covered as f64 / title_length as f64 };
    let recency = node.last_used_ms.map_or(0.0, |used| {
        let days = now_ms.saturating_sub(used) as f64 / 86_400_000.0;
        100.0 * (-days / 14.0).exp()
    });
    let url_text = url_folded.get_or_insert_with(|| fold_cow(display_text_str(url)));
    let brevity = (40.0 - char_len(url_text) as f64 / 4.0).max(0.0);
    Some((matched + 100.0 * coverage + recency + brevity + BOOKMARK_BONUS).min(MAX_SCORE))
}

/// The best `limit` URL bookmarks for `text`, highest first, one per page
/// ([`url_key`]): the best-scored bookmark of a URL wins, then the title.
pub fn rank<'a>(
    bookmarks: impl IntoIterator<Item = &'a Bookmark>,
    text: &str,
    now_ms: u64,
    limit: usize,
) -> Vec<Ranked> {
    if limit == 0 {
        return Vec::new();
    }
    let folded = fold_cow(text);
    let mut term_buf = [""; MAX_TERMS];
    let term_len = collect_terms(&folded, &mut term_buf);
    let terms = term_buf.get(..term_len).unwrap_or_default();
    if terms.is_empty() {
        return Vec::new();
    }
    let mut best = HashMap::<String, Ranked>::new();
    for node in bookmarks {
        let (Some(url), Some(score)) = (node.url.as_deref(), score_terms(node, terms, now_ms))
        else {
            continue;
        };
        let key = url_key_cow(url);
        if let Some(existing) = best.get_mut(key.as_ref()) {
            if existing.score < score {
                *existing = Ranked { bookmark: node.clone(), score };
            }
            continue;
        }
        best.insert(key.into_owned(), Ranked { bookmark: node.clone(), score });
    }
    let mut ranked = best.into_values().collect::<Vec<_>>();
    ranked.sort_unstable_by(|a, b| {
        b.score.total_cmp(&a.score).then_with(|| a.bookmark.title.cmp(&b.bookmark.title))
    });
    ranked.truncate(limit);
    ranked
}

// MARK: URLs

/// The parts of an absolute URL this module reads: the scheme, the
/// authority (empty without `//`) and the rest.
fn split_url(url: &str) -> Option<(&str, Option<&str>, &str)> {
    let (scheme, rest) = url.split_once(':')?;
    let Some(after) = rest.strip_prefix("//") else { return Some((scheme, None, rest)) };
    let end = after.find(['/', '?', '#']).unwrap_or(after.len());
    let (authority, tail) = after.split_at(end);
    Some((scheme, Some(authority), tail))
}

/// The host of an authority (`user@host:port`), without user or port.
fn host_of(authority: &str) -> &str {
    let host = authority.rsplit_once('@').map_or(authority, |(_, host)| host);
    if host.starts_with('[') {
        return host.find(']').and_then(|end| host.get(..=end)).unwrap_or(host);
    }
    host.split_once(':').map_or(host, |(host, _)| host)
}

fn push_ascii_lower(out: &mut String, s: &str) {
    if !s.bytes().any(|b| b.is_ascii_uppercase()) {
        out.push_str(s);
    } else {
        for c in s.chars() {
            out.push(c.to_ascii_lowercase());
        }
    }
}

fn push_lower(out: &mut String, s: &str) {
    if s.is_ascii() {
        push_ascii_lower(out, s);
    } else {
        out.push_str(&s.to_lowercase());
    }
}

fn url_key_cow(url: &str) -> Cow<'_, str> {
    let Some((scheme, authority, tail)) = split_url(url) else { return Cow::Borrowed(url) };
    let scheme_has_upper = scheme.bytes().any(|b| b.is_ascii_uppercase());
    let Some(authority) = authority else {
        if !scheme_has_upper {
            return Cow::Borrowed(url);
        }
        let mut out =
            String::with_capacity(scheme.len().saturating_add(1).saturating_add(tail.len()));
        push_ascii_lower(&mut out, scheme);
        out.push(':');
        out.push_str(tail);
        return Cow::Owned(out);
    };
    let host = host_of(authority);
    let needs_slash = tail.is_empty() || (tail.starts_with(['?', '#']) && !host.is_empty());
    if !needs_slash
        && !scheme_has_upper
        && host.is_ascii()
        && !host.bytes().any(|b| b.is_ascii_uppercase())
    {
        return Cow::Borrowed(url);
    }
    // Only the host component is lowercased; user info and port keep their case.
    let (userinfo, host_port) = match authority.rsplit_once('@') {
        Some((userinfo, host_port)) => (Some(userinfo), host_port),
        None => (None, authority),
    };
    let port = host_port.get(host.len()..).unwrap_or_default();
    let mut out = String::with_capacity(url.len().saturating_add(usize::from(needs_slash)));
    push_ascii_lower(&mut out, scheme);
    out.push_str("://");
    if let Some(userinfo) = userinfo {
        out.push_str(userinfo);
        out.push('@');
    }
    push_lower(&mut out, host);
    out.push_str(port);
    if needs_slash {
        out.push('/');
    }
    out.push_str(tail);
    Cow::Owned(out)
}

/// The same-page key: scheme and host lowercased, an empty path is `/`;
/// queries and fragments count.
pub fn url_key(url: &str) -> String {
    url_key_cow(url).into_owned()
}

/// The origin (`scheme://host[:port]`), the favicon cache key; `None`
/// without a host.
pub fn favicon_key(url: &str) -> Option<String> {
    let (scheme, authority, _) = split_url(url)?;
    let authority = authority?;
    let host = host_of(authority);
    if host.is_empty() {
        return None;
    }
    let after_user = authority.rsplit_once('@').map_or(authority, |(_, rest)| rest);
    let port = after_user
        .strip_prefix(host)
        .and_then(|rest| rest.strip_prefix(':'))
        .filter(|port| !port.is_empty() && port.bytes().all(|byte| byte.is_ascii_digit()));
    let port_extra = port.map_or(0, |p| p.len().saturating_add(1));
    let mut out = String::with_capacity(
        scheme.len().saturating_add(3).saturating_add(host.len()).saturating_add(port_extra),
    );
    push_ascii_lower(&mut out, scheme);
    out.push_str("://");
    push_lower(&mut out, host);
    if let Some(port) = port {
        out.push(':');
        out.push_str(port);
    }
    Some(out)
}

fn display_text_str(url: &str) -> &str {
    for prefix in ["https://", "http://"] {
        if let Some(head) = url.get(..prefix.len())
            && head.eq_ignore_ascii_case(prefix)
            && let Some(rest) = url.get(prefix.len()..)
        {
            let rest = match rest.get(..4) {
                Some(www) if www.eq_ignore_ascii_case("www.") => rest.get(4..).unwrap_or(""),
                _ => rest,
            };
            let trimmed = rest.strip_suffix('/').filter(|head| !head.contains('/'));
            return trimmed.unwrap_or(rest);
        }
    }
    url
}

/// `github.com/foo` for `https://github.com/foo`: http(s) and `www.`
/// dropped, and a lone trailing `/`; other schemes stay whole.
pub fn display_text(url: &str) -> String {
    display_text_str(url).to_string()
}

/// The host, lowercased, without `www.`.
fn stripped_host(url: &str) -> Cow<'_, str> {
    let raw = split_url(url).and_then(|(_, authority, _)| authority).map(host_of).unwrap_or("");
    let stripped = match raw.get(..4) {
        Some(www) if www.eq_ignore_ascii_case("www.") => raw.get(4..).unwrap_or(""),
        _ => raw,
    };
    if stripped.is_ascii() {
        if !stripped.bytes().any(|b| b.is_ascii_uppercase()) {
            Cow::Borrowed(stripped)
        } else {
            Cow::Owned(stripped.to_ascii_lowercase())
        }
    } else {
        Cow::Owned(stripped.to_lowercase())
    }
}

/// The URL a person typed in an edit field, else `None`. Text without a
/// scheme gets `https://` (`example.com`); `localhost:3000` gets `http://`.
pub fn parse_typed(text: &str) -> Option<String> {
    let trimmed = text.trim();
    if trimmed.is_empty() || trimmed.contains(char::is_whitespace) {
        return None;
    }
    if let Some((scheme, rest)) = trimmed.split_once(':') {
        let is_port = rest.starts_with(|c: char| c.is_ascii_digit()) && !rest.starts_with("//");
        if is_port {
            return Some(format!("http://{trimmed}"));
        }
        let scheme_ok = !scheme.is_empty()
            && scheme.chars().all(|c| c.is_alphanumeric() || matches!(c, '+' | '-' | '.'));
        if scheme_ok && cmux_bookmarks_core::validate_url(trimmed).is_ok() {
            return Some(trimmed.to_string());
        }
    }
    if !(trimmed.contains('.') || trimmed.starts_with("localhost")) {
        return None;
    }
    let url = format!("https://{trimmed}");
    cmux_bookmarks_core::validate_url(&url).ok().map(|()| url)
}
