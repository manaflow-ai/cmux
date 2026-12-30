//! The New Tab page's Recently Closed section (`NewTabClosed`, cx-d0d.60): the newest closed
//! rows of History as the page draws them, without favicons (the app adds those). A row
//! reopens through History's own path; a row gone since the page drew refuses.

use crate::reading::{HistoryAgentSession, HistoryKind};
use serde::{Deserialize, Serialize};
use std::borrow::Cow;

/// The most rows one push carries (`AgentPaneClosedItem.maximumPushed`).
pub const MAXIMUM_PUSHED: usize = 8;

/// A row's kind on the page (`AgentPaneClosedItem.Kind`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum PageKind {
    Terminal,
    Browser,
    Agent,
    Screen,
    Workspace,
}

/// The closed payload of a History row, as far as the page reads it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SourceItem {
    pub kind: HistoryKind,
    #[serde(default)]
    pub url: Option<String>,
    #[serde(default)]
    pub cwd: Option<String>,
    #[serde(default)]
    pub agent_session: Option<HistoryAgentSession>,
}

/// One History row (`HistoryEntry`) as the page reads it; a row that is not a closed one has
/// no `closed` and is skipped.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Source {
    pub id: String,
    #[serde(default)]
    pub time_ms: u64,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub detail: Option<String>,
    #[serde(default = "available")]
    pub is_available: bool,
    #[serde(default)]
    pub closed: Option<SourceItem>,
}

fn available() -> bool {
    true
}

/// One row of the section (`AgentPaneClosedItem`, its `json` shape without the icon).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PageItem {
    /// The History entry id.
    pub id: String,
    pub kind: PageKind,
    pub title: String,
    /// The address or folder under the title.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    /// Close time, ms since 1970.
    pub closed_at: u64,
    /// False while its machine is not connected: dimmed, not clickable.
    pub available: bool,
}

/// The page kind of a closed row (`kind(for:)`): a browser tab of an agent chat is an agent.
pub fn kind(item: &SourceItem) -> PageKind {
    match item.kind {
        HistoryKind::TerminalTab => PageKind::Terminal,
        HistoryKind::ConversationTab => PageKind::Agent,
        HistoryKind::BrowserTab if item.agent_session.is_some() => PageKind::Agent,
        HistoryKind::BrowserTab => PageKind::Browser,
        HistoryKind::Screen => PageKind::Screen,
        HistoryKind::Workspace => PageKind::Workspace,
    }
}

/// The section's rows (`items`): newest first, only closed rows, at most [`MAXIMUM_PUSHED`].
/// A row's detail is its address, else its folder with the home folder as `~`, else the
/// History row's detail. `home` is the user's home folder.
pub fn items(sources: &[Source], home: &str) -> Vec<PageItem> {
    // Keep only the newest MAXIMUM_PUSHED closed items (stable by original index on ties).
    let mut top: Vec<(usize, &Source, &SourceItem)> = Vec::with_capacity(MAXIMUM_PUSHED);
    for (orig_idx, source) in sources.iter().enumerate() {
        let Some(item) = source.closed.as_ref() else { continue };
        if top.len() == MAXIMUM_PUSHED
            && top.last().is_some_and(|(_, worst, _)| source.time_ms <= worst.time_ms)
        {
            continue;
        }
        let pos = top
            .iter()
            .position(|(idx, existing, _)| {
                source.time_ms > existing.time_ms
                    || (source.time_ms == existing.time_ms && orig_idx < *idx)
            })
            .unwrap_or(top.len());
        if top.len() == MAXIMUM_PUSHED {
            top.pop();
        }
        top.insert(pos, (orig_idx, source, item));
    }
    top.into_iter()
        .map(|(_, source, item)| {
            let detail = item
                .url
                .clone()
                .or_else(|| item.cwd.as_deref().map(|cwd| abbreviate_tilde(cwd, home)))
                .or_else(|| source.detail.clone());
            PageItem {
                id: source.id.clone(),
                kind: kind(item),
                title: title(&source.title, item.url.as_deref(), item.cwd.as_deref()),
                detail,
                closed_at: source.time_ms,
                available: source.is_available,
            }
        })
        .collect()
}

/// A title that is only the address or folder (a daemon record keeps no page title) reads as
/// host and path, or the folder's name, so the row does not repeat its detail (`title`).
#[inline]
const fn hex_nibble(b: u8) -> u8 {
    let d = b.wrapping_sub(b'0');
    if d < 10 {
        return d;
    }
    let a = (b | 0x20).wrapping_sub(b'a');
    if a < 6 {
        return a.wrapping_add(10);
    }
    0xFF
}

pub fn title(title: &str, url: Option<&str>, cwd: Option<&str>) -> String {
    if let Some(url) = url
        && title == url
        && let Some((host, path)) = host_and_path_cow(url)
    {
        if path == "/" {
            return host.into_owned();
        }
        let mut out = String::with_capacity(host.len().saturating_add(path.len()));
        out.push_str(&host);
        out.push_str(&path);
        return out;
    }
    if let Some(cwd) = cwd
        && title == cwd
    {
        return last_path_component(cwd);
    }
    title.to_owned()
}

fn host_and_path_cow(url: &str) -> Option<(Cow<'_, str>, Cow<'_, str>)> {
    let (scheme, after_colon) = url.split_once(':')?;
    let sb = scheme.as_bytes();
    let scheme_ok = sb.first().is_some_and(u8::is_ascii_alphabetic)
        && sb.iter().all(|&b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'));
    if !scheme_ok {
        return None;
    }
    let rest = after_colon.strip_prefix("//")?;
    let end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let (authority, after) = rest.split_at_checked(end)?;
    let host_port = authority.rsplit_once('@').map_or(authority, |(_, host)| host);
    let host = if let Some(bracketed) = host_port.strip_prefix('[') {
        bracketed.split_once(']').map(|(host, _)| host)?
    } else {
        host_port.split_once(':').map_or(host_port, |(host, _)| host)
    };
    if host.is_empty() {
        return None;
    }
    let path = after.split(['?', '#']).next().unwrap_or_default();
    Some((percent_decode_cow(host), percent_decode_cow(path)))
}

/// A URL's host and path as Foundation reads them (`URL.host()`, `URL.path()`, both
/// percent-decoded): None without an authority (`about:blank`, `mailto:`) or without a host.
/// The host drops any user info, port and IPv6 brackets; the path runs to the query or
/// fragment and may be empty.
pub fn host_and_path(url: &str) -> Option<(String, String)> {
    let (host, path) = host_and_path_cow(url)?;
    Some((host.into_owned(), path.into_owned()))
}

fn percent_decode_cow(text: &str) -> Cow<'_, str> {
    let bytes = text.as_bytes();
    let Some(first_pct) = bytes.iter().position(|&b| b == b'%') else {
        return Cow::Borrowed(text);
    };
    let mut out = Vec::with_capacity(bytes.len());
    let mut copied = 0usize;
    let mut index = first_pct;
    while index < bytes.len() {
        if let (Some(&hi_b), Some(&lo_b)) =
            (bytes.get(index.saturating_add(1)), bytes.get(index.saturating_add(2)))
        {
            let hi = hex_nibble(hi_b);
            let lo = hex_nibble(lo_b);
            if hi != 0xFF && lo != 0xFF {
                if let Some(span) = bytes.get(copied..index) {
                    out.extend_from_slice(span);
                }
                out.push((hi << 4) | lo);
                index = index.saturating_add(3);
                copied = index;
                match bytes.get(index..).and_then(|rest| rest.iter().position(|&b| b == b'%')) {
                    Some(rel) => index = index.saturating_add(rel),
                    None => break,
                }
                continue;
            }
        }
        index = index.saturating_add(1);
        match bytes.get(index..).and_then(|rest| rest.iter().position(|&b| b == b'%')) {
            Some(rel) => index = index.saturating_add(rel),
            None => break,
        }
    }
    if let Some(tail) = bytes.get(copied..) {
        out.extend_from_slice(tail);
    }
    match String::from_utf8(out) {
        Ok(decoded) => Cow::Owned(decoded),
        Err(_) => Cow::Borrowed(text),
    }
}

/// `%XX` decoded; text that does not decode to UTF-8 stays as it was.
pub fn percent_decode(text: &str) -> String {
    percent_decode_cow(text).into_owned()
}

/// `NSString.lastPathComponent`: the last piece after trailing slashes go; `/` for only
/// slashes, empty for empty.
pub fn last_path_component(path: &str) -> String {
    if path.is_empty() {
        return String::new();
    }
    let trimmed = path.trim_end_matches('/');
    if trimmed.is_empty() {
        return "/".to_owned();
    }
    trimmed.rsplit('/').next().unwrap_or(trimmed).to_owned()
}

/// `NSString.abbreviatingWithTildeInPath` for home folder `home`: the home folder itself reads
/// `~`, a path inside it `~/rest`; any other path, or an empty home, is unchanged.
pub fn abbreviate_tilde(path: &str, home: &str) -> String {
    let home = home.trim_end_matches('/');
    if home.is_empty() {
        return path.to_owned();
    }
    match path.strip_prefix(home) {
        Some("") => "~".to_owned(),
        Some(rest) if rest.starts_with('/') => {
            let mut out = String::with_capacity(1usize.saturating_add(rest.len()));
            out.push('~');
            out.push_str(rest);
            out
        }
        _ => path.to_owned(),
    }
}
