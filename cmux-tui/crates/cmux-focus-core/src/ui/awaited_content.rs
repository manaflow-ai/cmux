//! The focused content that a key typed now would miss (Swift
//! `AwaitedContent`, REOPEN-F4): the focus names it, but its pane does not
//! show it yet. The window's key hold waits for it.

use serde::{Deserialize, Serialize};

/// What the focus names.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Kind {
    Terminal,
    /// A page: a browser tab's, an agent chat's or an internal page tab's.
    Browser,
}

/// The awaited content.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AwaitedContent {
    pub tab: String,
    pub kind: Kind,
}

impl AwaitedContent {
    /// Its held keys go to its terminal by a lane.
    pub fn has_terminal_lane(&self) -> bool {
        self.kind == Kind::Terminal
    }
}

/// The focused pane's controller now.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Pane {
    /// The tab its strip selects.
    pub selected_tab: Option<String>,
    /// The tab whose content it shows, and that content's kind.
    pub shown_tab: Option<String>,
    pub shown_kind: Option<Kind>,
    /// The selected tab is a terminal that will draw.
    pub selected_is_live_terminal: bool,
    /// The shown browser content's page is ready for keys.
    #[serde(default = "yes")]
    pub shown_page_ready: bool,
}

fn yes() -> bool {
    true
}

/// Whether a key typed now reaches the shown page: a browser tab's page, or
/// the page window of a cmux page or agent chat; neither: a native page.
pub fn page_ready(browser: Option<bool>, page_window: Option<bool>) -> bool {
    browser.or(page_window).unwrap_or(true)
}

/// What [`awaited`] reads: `awaited` (or `awaited_no_pane`) when the hold
/// waits for the content, else the first condition that fails.
pub fn reading(kind: Kind, tab: &str, pane: Option<&Pane>, pane_in_topology: bool) -> &'static str {
    let Some(pane) = pane else {
        return if pane_in_topology { "awaited_no_pane" } else { "pane_not_in_topology" };
    };
    if pane.shown_tab.as_deref() == Some(tab)
        && pane.shown_kind == Some(kind)
        && (kind != Kind::Browser || pane.shown_page_ready)
    {
        return "shown";
    }
    match pane.selected_tab.as_deref() {
        None => "none_selected",
        Some(selected) if selected != tab => "other_selected",
        Some(_) if kind == Kind::Browser || pane.selected_is_live_terminal => "awaited",
        Some(_) => "not_live_terminal",
    }
}

/// The content a key typed now would miss, or None.
pub fn awaited(
    kind: Kind,
    tab: &str,
    pane: Option<&Pane>,
    pane_in_topology: bool,
) -> Option<AwaitedContent> {
    reading(kind, tab, pane, pane_in_topology)
        .starts_with("awaited")
        .then(|| AwaitedContent { tab: tab.to_owned(), kind })
}

/// The app actions that need the focused page itself (its address bar).
pub const PAGE_ACTIONS: [&str; 3] =
    ["focusLocation", "focusBrowserAddressBar", "browser.focusSearch"];

/// Whether a page hold keeps a key: every key once one is held, a plain key
/// and a chord no app binding takes, and a page action (unless the page was
/// created and nothing is held).
pub fn page_hold_keeps(
    is_chord: bool,
    hold_is_empty: bool,
    command: Option<&str>,
    page_created: bool,
) -> bool {
    !hold_is_empty
        || !is_chord
        || command.is_none_or(|command| PAGE_ACTIONS.contains(&command) && !page_created)
}

#[cfg(test)]
#[path = "awaited_content_tests.rs"]
mod tests;
