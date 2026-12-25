//! What a workspace row's name says (moved from Swift `SidebarWorkspace.rowTitle`,
//! `spokenRowTitle` and `namesWorkspace`, `SidebarRowTitle.swift`).

use serde::{Deserialize, Serialize};
use unicode_normalization::{UnicodeNormalization, char::is_combining_mark};

/// Between the workspace (the root) and its tab (`SidebarRowTitleMode.crumb`).
pub const CRUMB: &str = " › ";
/// Between the other tabs (`WorkspaceRowContent.separator`).
pub const SEPARATOR: &str = " · ";

/// `SidebarRowTitleMode`'s raw values.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Mode {
    Workspace,
    Breadcrumb,
    FocusedTab,
    AllTabs,
}

/// One tab as the tab list titles it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Tab {
    pub id: String,
    pub title: String,
    /// An agent chat or a Home conversation (`SidebarTabKind.isChat`).
    #[serde(default)]
    pub chat: bool,
}

/// A row's name and its tabs.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TitleRequest {
    pub mode: Mode,
    pub title: String,
    #[serde(default)]
    pub tabs: Vec<Tab>,
    #[serde(default)]
    pub focused: Option<String>,
    #[serde(default)]
    pub inherits_single_chat: bool,
}

/// Swift's `trimmingCharacters(in: .whitespacesAndNewlines)`.
pub(crate) fn trimmed(text: &str) -> &str {
    text.trim_matches(|c: char| c.is_whitespace())
}

fn named(text: &str) -> Option<&str> {
    Some(trimmed(text)).filter(|t| !t.is_empty())
}

/// Case-insensitive string equality without heap allocation for ASCII inputs.
pub(crate) fn eq_ignore_case(a: &str, b: &str) -> bool {
    if a.is_ascii() && b.is_ascii() {
        a.eq_ignore_ascii_case(b)
    } else {
        a.to_lowercase() == b.to_lowercase()
    }
}

/// Whether `detail` is a synthetic `local · <title>` line matching `title` (ignoring case).
pub(crate) fn is_redundant_local_detail(detail: &str, title: &str) -> bool {
    let mut parts = detail.split(SEPARATOR).map(trimmed);
    matches!(
        (parts.next(), parts.next(), parts.next()),
        (Some(host), Some(name), None)
            if host.eq_ignore_ascii_case("local") && eq_ignore_case(name, trimmed(title))
    )
}

/// Lowercased alphanumeric characters, avoiding an intermediate String for ASCII inputs.
pub(crate) fn alnum_lower(text: &str) -> String {
    if text.is_ascii() {
        return text
            .bytes()
            .filter(u8::is_ascii_alphanumeric)
            .map(|b| b.to_ascii_lowercase() as char)
            .collect();
    }
    text.chars()
        .flat_map(char::to_lowercase)
        .filter(|c| c.is_alphabetic() || c.is_numeric())
        .collect()
}

/// Swift's case- and diacritic-insensitive comparison: both sides decomposed, their combining
/// marks dropped, lowercased.
pub(crate) fn folded(text: &str) -> String {
    if text.is_ascii() {
        return text.to_ascii_lowercase();
    }
    text.nfd().filter(|c| !is_combining_mark(*c)).collect::<String>().to_lowercase()
}

/// `same(a, b)`: `a` equals `b` trimmed, ignoring case and diacritics.
pub(crate) fn same(a: &str, b: &str) -> bool {
    let b = trimmed(b);
    if a.is_ascii() && b.is_ascii() {
        return a.eq_ignore_ascii_case(b);
    }
    folded(a) == folded(b)
}

/// The row's name (`rowTitle`).
pub fn row_title(request: &TitleRequest) -> String {
    let title = request.title.as_str();
    if title.is_empty() {
        return String::new();
    }
    let tabs = &request.tabs;
    if request.inherits_single_chat
        && let [only] = tabs.as_slice()
        && only.chat
        && let Some(chat) = named(&only.title)
    {
        return chat.to_owned();
    }
    if request.mode == Mode::Workspace {
        return title.to_owned();
    }
    let focused = request.focused.as_deref().and_then(|id| tabs.iter().find(|tab| tab.id == id));
    let tab_title = focused.and_then(|tab| named(&tab.title)).filter(|name| !same(name, title));
    match request.mode {
        Mode::Workspace => title.to_owned(),
        Mode::Breadcrumb => match tab_title {
            Some(tab) => format!("{title}{CRUMB}{tab}"),
            None => title.to_owned(),
        },
        Mode::FocusedTab => focused.and_then(|tab| named(&tab.title)).unwrap_or(title).to_owned(),
        Mode::AllTabs => {
            let focused_id = focused.map(|tab| tab.id.as_str());
            let others = tabs
                .iter()
                .filter(|tab| Some(tab.id.as_str()) != focused_id)
                .filter_map(|tab| named(&tab.title));
            let shown: Vec<&str> =
                tab_title.into_iter().chain(others).filter(|name| !same(name, title)).collect();
            if shown.is_empty() {
                title.to_owned()
            } else {
                format!("{title}{CRUMB}{}", shown.join(SEPARATOR))
            }
        }
    }
}

/// `shown` says the workspace's name: it is the name, or the name's breadcrumb (`namesWorkspace`).
pub fn names_workspace(title: &str, shown: &str) -> bool {
    shown == title || shown.starts_with(&format!("{title}{CRUMB}"))
}

/// What VoiceOver reads (`spokenRowTitle`): a name without the workspace says it first.
pub fn spoken_row_title(title: &str, shown: &str) -> String {
    if names_workspace(title, shown) { shown.to_owned() } else { format!("{title}{CRUMB}{shown}") }
}
