//! The tab strip intent decisions of a pane (Swift `PaneController`, `PaneController+Intents`,
//! `PaneController+Groups`), as pure rules: the app gathers the facts, Rust decides, and Swift
//! runs the daemon commands, the focus sends and the view changes the answer names.
//!
//! - [`strip_chrome`]: what the strip shows for a pane's snapshot (`PaneController.structure`).
//! - [`after_apply`]: how a strip apply shows the selected tab (`PaneController.apply`).
//! - [`select`]: what a tab selection times, ends and routes (`PaneController.select`).
//! - [`new_terminal`]: placement, start folder and path of a New Terminal Tab
//!   (`PaneController.newTerminalTab`).
//! - [`close_route`] and [`close_settle`]: where one closed id goes and how a close's store
//!   intent settles (`PaneController.prepareClose`).
//! - [`pin_route`]: which pin write a daemon takes (`PaneController.setPinned`).
//! - [`tab_menu_removals`]: the rows a tab's context menu drops (`PaneController.tabMenuEntries`).
//! - [`group_command`]: a tab group command's daemon label and path (`PaneController.run`).
//! - [`group_membership`]: the membership write after a drag (`syncGroupMembership`).
//!
//! Swift stays the caller until step B; `respond` answers the `pane_intents_*` JSON ops.

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// The prefix of an app-local browser tab's id (Swift `LocalBrowserTab.prefix`).
pub const LOCAL_BROWSER_PREFIX: &str = "local-browser:";

/// The facts of a pane's snapshot that decide its strip.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct StripChromeFacts {
    /// The pane hides its tab bar itself.
    pub hides_tab_bar: bool,
    /// The pane's workspace is an app workspace (`app-screens-v1`).
    pub app_workspace: bool,
    /// The pane's column is a pinned dock.
    pub pinned_dock: bool,
    /// The pinned dock's own rule hides the tab bar for the shown tab count.
    pub dock_hides_tab_bar: bool,
    /// The docked workspaces tunable is on.
    pub docked_workspaces: bool,
    /// The window's dock hides this workspace's tab bar for the shown tab count.
    pub window_dock_hides_tab_bar: bool,
    /// The id of the first shown (not hidden) daemon tab.
    pub first_shown_tab: Option<String>,
    /// The id of the first daemon tab of the record.
    pub first_record_tab: Option<String>,
}

/// What the strip shows.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct StripChrome {
    /// The Home Chief pane's no-tab-bar mode.
    pub home_chief: bool,
    pub hides_strip: bool,
    /// The vertical tab list is refused, whatever its store says.
    pub vertical_tabs_refused: bool,
    /// The first tab cannot close (a pinned dock's own first tab).
    pub keeps_first_tab: bool,
    /// The strip shows its + button.
    pub takes_new_tabs: bool,
}

/// The strip a pane's snapshot shows.
pub fn strip_chrome(facts: &StripChromeFacts) -> StripChrome {
    let home_chief = (facts.pinned_dock && facts.dock_hides_tab_bar)
        || (facts.docked_workspaces && facts.window_dock_hides_tab_bar);
    let hides_strip = facts.hides_tab_bar || facts.app_workspace || home_chief;
    StripChrome {
        home_chief,
        hides_strip,
        vertical_tabs_refused: hides_strip || facts.pinned_dock,
        // Swift compares two optionals: no shown tab and no record tab are equal.
        keeps_first_tab: facts.pinned_dock && facts.first_shown_tab == facts.first_record_tab,
        takes_new_tabs: !facts.pinned_dock,
    }
}

/// The facts after a strip apply took its tabs.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct AfterApplyFacts {
    /// The apply selected a tab this window created.
    pub selected_new: bool,
    pub selected: Option<String>,
    /// The tab the pane's content shows.
    pub current: Option<String>,
    /// The selected tab is a New Tab page.
    pub selected_is_new_tab_page: bool,
    /// The selected tab's content view is alive.
    pub selected_content_alive: bool,
}

/// How the apply shows the selection.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum ShowSelection {
    /// `presentSelection`: shown in this turn, the frame rule making a missing view.
    Present,
    /// `showSelected`: shown now.
    ShowNow,
    /// `setNeedsShowSelected`: on the next frame, coalescing transient selections.
    NextFrame,
}

/// How a strip apply shows the selected tab.
pub fn after_apply(facts: &AfterApplyFacts) -> ShowSelection {
    if facts.selected_new {
        if facts.selected.is_some()
            && facts.selected_is_new_tab_page
            && !facts.selected_content_alive
        {
            ShowSelection::Present
        } else {
            ShowSelection::ShowNow
        }
    } else if facts.selected.is_some() && facts.selected != facts.current {
        ShowSelection::Present
    } else {
        ShowSelection::NextFrame
    }
}

/// Where a selection comes from (Swift `FocusEvent.Source`, its raw values).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SelectSource {
    #[default]
    Mouse,
    Keyboard,
    /// A user intent, never the person's own selection.
    Cli,
    Palette,
    /// App-driven (daemon echo, repair): not a user intent.
    Programmatic,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SelectFacts {
    pub source: SelectSource,
    /// The tab is already the strip's selection.
    pub already_selected: bool,
    /// The pane is in a workspace view (with its focus coordinator).
    pub has_workspace: bool,
    /// The running action may change the view.
    pub view_change_allowed: bool,
    /// The running action is the person's own.
    pub persons_action: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum SelectRoute {
    /// Through the workspace's focus coordinator.
    Focus,
    /// `applySelection` directly.
    Apply,
    /// Refused: nothing is selected.
    Drop,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SelectPlan {
    /// The tab switch is timed (`DebugTabSwitch.began`).
    pub times_switch: bool,
    /// Link-tab opener relations may end (Chrome's rule).
    pub ends_openers: bool,
    /// The close rule hears the person's selection.
    pub person_selects: bool,
    pub route: SelectRoute,
}

/// What a tab selection does.
pub fn select(facts: &SelectFacts) -> SelectPlan {
    let switching = !facts.already_selected;
    let user = facts.source != SelectSource::Programmatic && switching;
    SelectPlan {
        times_switch: switching && (facts.has_workspace || facts.view_change_allowed),
        ends_openers: user,
        person_selects: user && facts.source != SelectSource::Cli && facts.persons_action,
        route: if facts.has_workspace {
            SelectRoute::Focus
        } else if facts.view_change_allowed {
            SelectRoute::Apply
        } else {
            SelectRoute::Drop
        },
    }
}

/// The facts of a New Terminal Tab.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct NewTerminalFacts {
    /// The caller's explicit start folder.
    pub cwd: Option<String>,
    /// Text the shell gets once the tab exists.
    pub typing: bool,
    /// A New Tab page's type-ahead follows.
    pub typing_ahead: bool,
    /// New Terminal Tab itself: starts beside the selected tab.
    pub from_selected_tab: bool,
    pub daemon_resolves_cwd: bool,
    /// The caller's callback owns placement.
    pub placement_owner: bool,
    /// The caller passed a callback.
    pub has_then: bool,
    /// The pane opens beside Home's dock (`HomeDockOpens.opensBeside`).
    pub home_placement: bool,
    /// A selected agent view is there to ask for its folder.
    pub has_selected_agent: bool,
    pub daemon_is_local: bool,
    /// The selected tab's terminal folder on its (remote) daemon.
    pub agent_terminal_folder: Option<String>,
    /// The folder inherited beside the selected tab (`NewTerminalStart.inherited`).
    pub inherited: Option<String>,
    /// The selected tab's own cwd.
    pub selected_tab_cwd: Option<String>,
    pub has_workspace: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct NewTerminalPlan {
    pub owns_placement: bool,
    /// The new tab is selected here when it lands.
    pub select_here: bool,
    /// Without a callback of the caller's, Home's placing callback moves the tab beside it.
    pub home_places: bool,
    /// The selected agent is asked for its folder when the tab is made.
    pub asks_agent: bool,
    /// The folder sent with the spawn.
    pub cwd: Option<String>,
    /// A remote terminal beside the selected tab is tried first.
    pub tries_remote: bool,
    /// The window's keys wait for the new terminal.
    pub holds_window_keys: bool,
    /// The optimistic stand-in path may run (it still asks the command).
    pub may_be_optimistic: bool,
}

/// What a New Terminal Tab does.
pub fn new_terminal(facts: &NewTerminalFacts) -> NewTerminalPlan {
    let owns_placement = facts.placement_owner || (!facts.has_then && facts.home_placement);
    let types = facts.typing || facts.typing_ahead;
    let cwd = if facts.daemon_resolves_cwd {
        facts.cwd.clone()
    } else {
        let beside = if facts.from_selected_tab {
            let remote =
                if facts.daemon_is_local { None } else { facts.agent_terminal_folder.clone() };
            remote.or_else(|| facts.inherited.clone())
        } else {
            None
        };
        facts.cwd.clone().or(beside).or_else(|| facts.selected_tab_cwd.clone())
    };
    NewTerminalPlan {
        owns_placement,
        select_here: !owns_placement,
        home_places: !facts.has_then,
        asks_agent: facts.cwd.is_none()
            && facts.from_selected_tab
            && !facts.daemon_resolves_cwd
            && facts.has_selected_agent,
        cwd,
        tries_remote: facts.from_selected_tab && !types,
        holds_window_keys: facts.has_workspace && !types,
        may_be_optimistic: !types,
    }
}

/// The facts of one id of a close, in the order Swift asks them.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct CloseIdFacts {
    pub id: String,
    pub is_mirror: bool,
    /// An app-local tab took the close (`closeLocalTab`).
    pub local_tab_closed: bool,
    /// The daemon cancelled a creation still in flight.
    pub creation_cancelled: bool,
    /// The pane's records hold the tab.
    pub has_tab: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum CloseRoute {
    /// The mirror leaves; the tab stays in its own pane.
    Mirror,
    /// An app-local browser tab leaves the window state.
    LocalBrowser,
    LocalTab,
    /// A creation is cancelled; its typed keys go.
    Creation,
    /// A daemon close command.
    Daemon,
    /// Nothing to close.
    Skip,
}

/// Where one closed id goes. Swift asks `local_tab_closed` and `creation_cancelled` only
/// when the routes before them did not take the id (both act as they answer).
pub fn close_route(facts: &CloseIdFacts) -> CloseRoute {
    if facts.is_mirror {
        CloseRoute::Mirror
    } else if facts.id.starts_with(LOCAL_BROWSER_PREFIX) {
        CloseRoute::LocalBrowser
    } else if facts.local_tab_closed {
        CloseRoute::LocalTab
    } else if facts.creation_cancelled {
        CloseRoute::Creation
    } else if facts.has_tab {
        CloseRoute::Daemon
    } else {
        CloseRoute::Skip
    }
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct CloseSettleFacts {
    /// The store took a close intent.
    pub has_transaction: bool,
    pub failed: bool,
    /// A close missed its deadline.
    pub unknown: bool,
    /// The daemon connection answered its event sequence.
    pub has_sequence: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum SettleStep {
    /// No intent to settle.
    None,
    /// The daemon kept some: the records show what it has.
    Reject,
    /// Out until a snapshot after the closes, read now.
    NextSnapshotAndRefresh,
    /// Out until the store applied the events before the reply.
    AtSequence,
    NextSnapshot,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ClosePlan {
    pub settle: SettleStep,
    /// The strip takes daemon truth again.
    pub resync: bool,
}

/// How a close's intent settles once its commands answered.
pub fn close_settle(facts: &CloseSettleFacts) -> ClosePlan {
    let settle = if !facts.has_transaction {
        SettleStep::None
    } else if facts.failed {
        SettleStep::Reject
    } else if facts.unknown {
        SettleStep::NextSnapshotAndRefresh
    } else if facts.has_sequence {
        SettleStep::AtSequence
    } else {
        SettleStep::NextSnapshot
    };
    ClosePlan { settle, resync: facts.failed || facts.unknown }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum WriteRoute {
    /// The v2 state resource operation.
    State,
    /// The raw daemon command.
    Raw,
    /// The daemon lacks the capability: refused.
    Refuse,
}

/// Which pin write a daemon takes: `tab.pin` on state resources, else `tab-metadata`.
pub fn pin_route(
    serves_state_resources: bool,
    has_resource: bool,
    tab_metadata: bool,
) -> WriteRoute {
    if serves_state_resources && has_resource {
        WriteRoute::State
    } else if tab_metadata {
        WriteRoute::Raw
    } else {
        WriteRoute::Refuse
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TabMenuKind {
    /// A browser tab.
    Browser,
    /// Any other tab, or none.
    #[default]
    Other,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct TabMenuFacts {
    pub kind: TabMenuKind,
    /// The browser tab is on Chromium (CEF).
    pub cef: bool,
    /// The tab stays put (Home): no promote rows.
    pub keeps_tab: bool,
    /// The rows Restart hides for the tab (`TabRestart.hiddenMenuItems`).
    pub restart_hidden: Vec<String>,
    /// The rows the Cloud moves hide for the tab (`CloudMove.hiddenMenuItems`).
    pub cloud_hidden: Vec<String>,
}

/// The tab's promote rows (Swift `TabPromotion.actions`).
pub const PROMOTE_ROWS: [&str; 2] = ["palette.moveTabToNewWorkspace", "tab.moveToNewWindow"];
/// A page's rows a terminal drops.
pub const PAGE_ROWS: [&str; 6] = [
    "hibernateTab",
    "wakeTab",
    "neverHibernateSite",
    "toggleTabAudioMute",
    "reloadTab",
    "tab.pictureInPicture",
];
/// A terminal's rows a page drops (besides the other engine).
pub const TERMINAL_ROWS: [&str; 6] = [
    "terminal.setTheme",
    "terminal.clearTheme",
    "terminal.keep",
    "tab.restart",
    "cloudMove",
    "cloudBringBack",
];

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TabMenu {
    /// The removed rows, sorted.
    pub removing: Vec<String>,
    /// The menu implies a focused browser.
    pub browser_focused: bool,
}

/// The rows a tab's context menu drops.
pub fn tab_menu_removals(facts: &TabMenuFacts) -> TabMenu {
    let mut removing: Vec<String> = Vec::new();
    if facts.keeps_tab {
        removing.extend(PROMOTE_ROWS.iter().map(|row| row.to_string()));
    }
    let browser = facts.kind == TabMenuKind::Browser;
    if browser {
        removing.push(
            if facts.cef { "browser.openInChromium" } else { "browser.openInWebKit" }.to_string(),
        );
        removing.extend(TERMINAL_ROWS.iter().map(|row| row.to_string()));
    } else {
        removing.extend(PAGE_ROWS.iter().map(|row| row.to_string()));
        removing.extend(facts.restart_hidden.iter().cloned());
        removing.extend(facts.cloud_hidden.iter().cloned());
    }
    removing.sort();
    removing.dedup();
    TabMenu { removing, browser_focused: browser }
}

/// A tab group command (Swift `TabGroupCommand`, and the strip's collapse and move intents).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum GroupCommand {
    Collapse,
    Move,
    Add,
    Remove,
    Create,
    Rename,
    SetColor,
    NewTab,
    Ungroup,
    Close,
    MoveToNewWindow,
    Save,
    Unsave,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GroupCommandPlan {
    /// The daemon command's label; none for a command that runs an action instead.
    pub label: Option<&'static str>,
    pub route: Option<WriteRoute>,
    /// The action it runs instead.
    pub action: Option<&'static str>,
    /// A new tab in the group (`StripNewTab.requestInGroup`), no daemon command.
    pub new_tab_in_group: bool,
}

/// A tab group command's daemon label and path. `state_groups`: the daemon serves state
/// resources and the pane has a resource id. Add, remove and create go through the
/// membership writes (`TabGroupWrites`), which pick their own path.
pub fn group_command(command: GroupCommand, state_groups: bool) -> GroupCommandPlan {
    let v2 = if state_groups { WriteRoute::State } else { WriteRoute::Raw };
    let (label, route, action) = match command {
        GroupCommand::Collapse | GroupCommand::Rename | GroupCommand::SetColor => {
            (Some("update-tab-group"), Some(v2), None)
        }
        GroupCommand::Move => (Some("move-tab-group"), Some(v2), None),
        GroupCommand::Ungroup => (Some("ungroup-tab-group"), Some(v2), None),
        GroupCommand::Close => (Some("close-tab-group"), Some(v2), None),
        GroupCommand::Add => (Some("add-tabs-to-group"), None, None),
        GroupCommand::Remove => (Some("remove-tabs-from-group"), None, None),
        GroupCommand::Create => (Some("create-tab-group"), None, None),
        GroupCommand::Save => (Some("save-tab-group"), Some(WriteRoute::Raw), None),
        GroupCommand::Unsave => (Some("unsave-tab-group"), Some(WriteRoute::Raw), None),
        GroupCommand::NewTab => (None, None, None),
        GroupCommand::MoveToNewWindow => (None, None, Some("tabGroup.moveToNewWindow")),
    };
    GroupCommandPlan { label, route, action, new_tab_in_group: command == GroupCommand::NewTab }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Membership {
    /// Already in it, or the daemon has no tab groups.
    Keep,
    Join,
    Leave,
}

/// The membership write after a drag moved a tab into `target` (none: no group).
pub fn group_membership(
    current: Option<&str>,
    target: Option<&str>,
    tab_groups: bool,
) -> Membership {
    if current == target || !tab_groups {
        Membership::Keep
    } else if target.is_some() {
        Membership::Join
    } else {
        Membership::Leave
    }
}

/// Whether `operation` is one of `respond`'s.
pub fn handles(operation: &str) -> bool {
    matches!(
        operation,
        "pane_intents_strip_chrome"
            | "pane_intents_after_apply"
            | "pane_intents_select"
            | "pane_intents_new_terminal"
            | "pane_intents_close"
            | "pane_intents_close_settle"
            | "pane_intents_pin"
            | "pane_intents_tab_menu"
            | "pane_intents_group_command"
            | "pane_intents_group_membership"
    )
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CloseRequest {
    ids: Vec<CloseIdFacts>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", default)]
#[derive(Default)]
struct PinRequest {
    serves_state_resources: bool,
    has_resource: bool,
    tab_metadata: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct GroupCommandRequest {
    command: GroupCommand,
    #[serde(default)]
    state_groups: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MembershipRequest {
    #[serde(default)]
    current: Option<String>,
    #[serde(default)]
    target: Option<String>,
    #[serde(default)]
    tab_groups: bool,
}

/// One `pane_intents_*` op: its JSON request in, its JSON answer out; `None` for an unknown
/// op or a request that does not parse.
pub fn respond(operation: &str, request: &[u8]) -> Option<Value> {
    fn read<T: for<'a> Deserialize<'a>>(request: &[u8]) -> Option<T> {
        serde_json::from_slice(request).ok()
    }
    let answer = match operation {
        "pane_intents_strip_chrome" => json!(strip_chrome(&read(request)?)),
        "pane_intents_after_apply" => json!({ "show": after_apply(&read(request)?) }),
        "pane_intents_select" => json!(select(&read(request)?)),
        "pane_intents_new_terminal" => json!(new_terminal(&read(request)?)),
        "pane_intents_close" => {
            let request: CloseRequest = read(request)?;
            json!({ "routes": request.ids.iter().map(close_route).collect::<Vec<_>>() })
        }
        "pane_intents_close_settle" => json!(close_settle(&read(request)?)),
        "pane_intents_pin" => {
            let request: PinRequest = read(request)?;
            json!({ "route": pin_route(request.serves_state_resources, request.has_resource, request.tab_metadata) })
        }
        "pane_intents_tab_menu" => json!(tab_menu_removals(&read(request)?)),
        "pane_intents_group_command" => {
            let request: GroupCommandRequest = read(request)?;
            json!(group_command(request.command, request.state_groups))
        }
        "pane_intents_group_membership" => {
            let request: MembershipRequest = read(request)?;
            json!({ "membership": group_membership(request.current.as_deref(), request.target.as_deref(), request.tab_groups) })
        }
        _ => return None,
    };
    Some(answer)
}

#[cfg(test)]
#[path = "pane_intents_tests.rs"]
mod tests;
