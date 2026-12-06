//! The Chief's sidebar rules (CmuxNextAgentLanes `ChiefSidebar.swift`): which item-menu actions a row
//! drops, whether the Chief's chat is unread, the top row's dot, and how a subagent link opens. The app
//! keeps the registry, the tabs and the tasks; it runs the plan these return.

use serde::{Deserialize, Serialize};

/// `sidebar.item.hideApp`: only an app row offers it.
pub const HIDE_APP: &str = "sidebar.item.hideApp";
/// `sidebar.chief.toggleIdleSubagents`: no row offers it; no subagent rows draw under the Chief (cmux#65795).
pub const TOGGLE_IDLE: &str = "sidebar.chief.toggleIdleSubagents";
/// `sidebar.item.toggleArchive`: a tile has no archive.
pub const TOGGLE_ARCHIVE: &str = "sidebar.item.toggleArchive";

/// `menuRemovals(isApp:isChief:isTile:)`: the item-menu actions a row leaves out, sorted.
pub fn menu_removals(is_app: bool, is_chief: bool, is_tile: bool) -> Vec<&'static str> {
    let mut removed = Vec::new();
    if !is_app {
        removed.push(HIDE_APP);
    }
    let _ = is_chief;
    removed.push(TOGGLE_IDLE);
    if is_tile {
        removed.push(TOGGLE_ARCHIVE);
    }
    removed.sort_unstable();
    removed
}

/// `isUnread(_:in:)`: the Chief's conversation is among the unread ones (no Chief: never).
pub fn is_unread(chief: Option<&str>, unread: &[String]) -> bool {
    chief.is_some_and(|chief| unread.iter().any(|id| id == chief))
}

/// `decorateHome`: the top row dots for any unread chat, the Chief's own among them.
pub fn home_unread_dot(home_unread: i64) -> bool {
    home_unread > 0
}

/// One step of opening a subagent link, tried in order; the first that works ends it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum LinkStep {
    /// Bring the tab that shows the session forward.
    Reveal,
    /// Open the session to the right of the tab the link was in.
    OpenRight,
}

/// What is left when no step worked.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum LinkThen {
    /// Not handled (no app host, or another home with no way to check its sessions).
    Unhandled,
    /// This home: open the workspace its spawn would have (a chat tab on the session).
    OpenHere,
    /// Another home: an open is already on its way; handled.
    AlreadyOpening,
    /// Another home: ask it whether its acpmux keeps the session, then open it (or refuse "gone").
    CheckKept,
}

/// `subagent_link_plan`'s reply.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LinkPlan {
    pub steps: Vec<LinkStep>,
    pub then: LinkThen,
}

/// `openSubagentLink`'s request: what the app knows when a link is clicked.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct LinkRequest {
    /// The host the link's Chief runs on.
    pub chief_host: String,
    /// This app's Chief host (`host.chiefHost()`); none: the link is not handled.
    pub app_host: Option<String>,
    /// A tab already shows the session.
    pub shown: bool,
    /// The tab the link was clicked in.
    pub beside_tab: Option<String>,
    /// The app can open a session to the right of a tab (`host.openRight`).
    pub can_open_right: bool,
    /// The app can ask another home which sessions it keeps (`host.keeps`).
    pub can_check_kept: bool,
    /// An open of this session is already on its way.
    pub opening: bool,
}

/// `openSubagentLink`: a shown tab first; on this home, beside the link's tab, else the workspace its
/// spawn would have; on another home only a session its acpmux keeps, so a link cannot open any id.
pub fn subagent_link_plan(request: &LinkRequest) -> LinkPlan {
    let Some(app_host) = request.app_host.as_deref() else {
        return LinkPlan { steps: Vec::new(), then: LinkThen::Unhandled };
    };
    let mut steps = Vec::new();
    if request.shown {
        steps.push(LinkStep::Reveal);
    }
    let here = request.chief_host == app_host;
    if here {
        if request.beside_tab.is_some() && request.can_open_right {
            steps.push(LinkStep::OpenRight);
        }
        return LinkPlan { steps, then: LinkThen::OpenHere };
    }
    let then = if !request.can_check_kept {
        LinkThen::Unhandled
    } else if request.opening {
        LinkThen::AlreadyOpening
    } else {
        LinkThen::CheckKept
    };
    LinkPlan { steps, then }
}
