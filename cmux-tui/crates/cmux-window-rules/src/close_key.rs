//! What Cmd-W and Shift-Cmd-W do in a main window when they name no object.
//!
//! One rule for the keys, the menu bar, the palette and an untargeted CLI or
//! MCP run (the app's key window table asks it before the action's handler,
//! plans/cmux-next/close-keys.md):
//!
//! 1. the innermost transient thing that has the keys closes first: the Chief
//!    panel (Cmd-I, floating or docked) hides, never the tab under it;
//! 2. else, when the close would leave the window holding nothing a person can
//!    close (only its Home's Chief, only an empty workspace, nothing), the
//!    window closes as its close button does. The window keeps all it held as
//!    one closed group: Reopen Closed (Shift-Cmd-T) or a Dock click brings it
//!    back with its Chief, its tabs and their drafts, so nothing is lost and
//!    no question is needed (Lawrence 2026-12-05: "if user has a window with
//!    only chief, and presses cmd w or cmd shift w, we should close that
//!    window");
//! 3. else the action's own handler closes the focused tab or workspace, with
//!    its question for a running program and its undo toast, and Home's own
//!    rules (Cmd-W on the Chief does nothing while other things are open;
//!    Close Workspace on Home is refused).
//!
//! Palettes, popups, sheets, menus and tool windows (Settings, DevTools,
//! Quick Look) take their close key before this rule is asked.

use serde::{Deserialize, Serialize};

/// A close key that names no object.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum CloseKey {
    /// Cmd-W (`closeTab`): the focused tab.
    #[default]
    Tab,
    /// Shift-Cmd-W (`closeWorkspace`): the shown workspace.
    Workspace,
}

/// What one main window holds when the key is pressed. Counts are of things
/// a person's close can close: a pinned dock's first tab (Home's Chief) is
/// never one.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct CloseKeyFacts {
    pub key: CloseKey,
    /// The Chief panel (Cmd-I, floating or docked) has the keys.
    pub chief_panel_has_keys: bool,
    /// A creation the key may act on is still under way (a Cmd-T, Cmd-D or
    /// new workspace not listed yet): the handler's own rules decide.
    pub settling: bool,
    /// The window shows a top page (Home page, History, an app page).
    pub top_page: bool,
    /// The shown workspace (under a top page, the parked one) is a Home.
    pub shown_is_home: bool,
    /// Closable tabs of the shown workspace.
    pub shown_tabs: u32,
    /// Of them, the tabs this Cmd-W closes (the focused tab, or the selected
    /// ones); 0 when the focused tab cannot close (Home's Chief) or no tab
    /// has the focus.
    pub tabs_this_key_closes: u32,
    /// The window's other workspaces that are not a Home.
    pub other_workspaces: u32,
    /// Closable tabs of the window's Homes that are not shown (tools beside a
    /// Chief).
    pub other_home_tabs: u32,
}

/// What the key does.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum CloseKeyDecision {
    /// Hide the Chief panel; the stage under it takes the keys.
    HideChiefPanel,
    /// Close the window as its close button does.
    CloseWindow,
    /// The action's own handler.
    Run,
}

/// The decision for one press ([module rule](self)).
pub fn decide(facts: &CloseKeyFacts) -> CloseKeyDecision {
    if facts.chief_panel_has_keys {
        return CloseKeyDecision::HideChiefPanel;
    }
    if facts.settling || facts.other_workspaces > 0 || facts.other_home_tabs > 0 {
        return CloseKeyDecision::Run;
    }
    let empties = if facts.top_page || facts.shown_is_home {
        // Home (or a page over it): only when the Chief is all there is. A tool
        // beside the Chief closes as a tab and leaves the Chief shown.
        facts.shown_tabs == 0
    } else {
        match facts.key {
            // The window's last workspace: the window would hold only its Home's Chief.
            CloseKey::Workspace => true,
            // An empty workspace, or the press closes its last tabs (the
            // workspace then closes with them).
            CloseKey::Tab => {
                facts.shown_tabs == 0
                    || facts.tabs_this_key_closes > 0
                        && facts.tabs_this_key_closes >= facts.shown_tabs
            }
        }
    };
    if empties { CloseKeyDecision::CloseWindow } else { CloseKeyDecision::Run }
}

#[cfg(test)]
#[path = "close_key_tests.rs"]
mod tests;
