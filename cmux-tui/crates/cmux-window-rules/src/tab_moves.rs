//! The drag-and-drop move rules the Mac app's daemon IO and AppKit glue follow, moved out of its Swift
//! (`TabMoves`, `TabGroupMoves`, `PaneSwapDrag`, `LinkDragSession`, `DropReveal+Apply`,
//! `VerticalTabDrop` and `SidebarFilter` in `KeyboardReorder.swift`). Pure: the app sends the facts it
//! read (ids, flags, counts) and runs the answer. The drag's own preview and outcome rules are
//! `cmux_layout_reducer::tab_drag_rules`; the tab drag session's are `tab_drag_session`.

use crate::tabs::selection as tabs_selection;
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
use unicode_normalization::UnicodeNormalization;
use unicode_normalization::char::is_combining_mark;

// MARK: Move guards (`TabMoves.move`, `toNewSplit`, `toNewColumn`, `TabGroupMoves`)

/// Why a move is refused before any daemon command.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Refusal {
    /// Workspaces never mix machines: a drop onto another machine's pane.
    OtherMachine,
    /// An incognito window and a normal one never trade tabs.
    Incognito,
    /// The chat dock refuses the tab (its own rule says why).
    ChatDock,
}

/// What a tab or group move checks first, in the Swift's order.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct MoveGuard {
    pub same_machine: bool,
    pub crosses_incognito: bool,
    pub chat_dock_refuses: bool,
}

/// The first refusal of a move, None when it goes ahead.
#[must_use]
pub fn refusal(facts: MoveGuard) -> Option<Refusal> {
    if !facts.same_machine {
        Some(Refusal::OtherMachine)
    } else if facts.crosses_incognito {
        Some(Refusal::Incognito)
    } else if facts.chat_dock_refuses {
        Some(Refusal::ChatDock)
    } else {
        None
    }
}

// MARK: Departures (`TabMoves.depart`)

/// Whether a tab leaving its pane marks a departure: it sits in a pane (`located`) that is not the
/// pane it moves into (`target`, None: one the move makes), and that pane has a controller.
#[must_use]
pub fn departs(located: Option<&str>, target: Option<&str>, has_controller: bool) -> bool {
    located.is_some_and(|pane| Some(pane) != target) && has_controller
}

/// One tab of the source pane's strip as the departure reads it.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct StripTab {
    pub id: String,
    /// The daemon store has a record for it (app-local tabs have none).
    pub in_store: bool,
}

/// Whether the emptied pane leaves on the close's motion in this turn: the move asked for it, the
/// store's records hold no tab of the pane, and its strip holds no app-local tab but the departing one.
#[must_use]
pub fn departure_closes_pane(
    closes_pane: bool,
    pane_tab_count: usize,
    strip: &[StripTab],
    departing: &str,
) -> bool {
    closes_pane
        && pane_tab_count == 0
        && !strip.iter().any(|tab| tab.id != departing && !tab.in_store)
}

// MARK: Respawn (`TabMoves.respawn`)

/// The tab a split of a pane's only tab spawns there.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Respawn {
    /// A new shell in the dragged terminal's directory.
    Terminal,
    /// The New Tab page with the dragged tab's engine and profile.
    Browser,
    /// The kind cannot respawn: no split behind it.
    None,
}

/// What `respawn` reads of the dragged tab.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct RespawnFacts {
    /// The tab's kind (`pty`, `browser`, `remoteTerminal`, `conversation`, ...).
    pub kind: String,
    pub frontend_owned: bool,
    pub incognito: bool,
    /// The browser engine choice resolves to an open engine.
    pub engine_open: bool,
}

/// The new tab a split of `tab`'s own pane spawns when it is the pane's only tab. Remote-terminal
/// references, daemon-rendered or incognito browser tabs, conversations and app tabs never respawn.
#[must_use]
pub fn respawn(facts: &RespawnFacts) -> Respawn {
    match facts.kind.as_str() {
        "pty" => Respawn::Terminal,
        "browser" if facts.frontend_owned && !facts.incognito && facts.engine_open => {
            Respawn::Browser
        }
        _ => Respawn::None,
    }
}

// MARK: Moving into a workspace (`TabMoves.toWorkspace`)

/// How a move into an existing workspace runs.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum WorkspaceRoute {
    /// Between an incognito window and a normal one: refused with a message.
    RefusedIncognito,
    /// The workspace's daemon is gone: fails.
    Gone,
    /// Another session: the reference moves, never the process.
    Remote,
    /// Shown now as an intent where the daemon appends the tab; the tab departs.
    Intent,
    /// No pane yet: waits for the daemon's layout; `departs` when it leaves its workspace.
    Plain { departs: bool },
}

/// What `toWorkspace` reads.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct WorkspaceMove {
    pub crosses_incognito: bool,
    pub destination_known: bool,
    pub same_daemon: bool,
    /// The store has an append intent for the workspace (it has a pane).
    pub has_intent: bool,
    /// The tab already sits in that workspace.
    pub stays: bool,
}

/// The route of a tab move into a workspace.
#[must_use]
pub fn workspace_route(facts: WorkspaceMove) -> WorkspaceRoute {
    if facts.crosses_incognito {
        WorkspaceRoute::RefusedIncognito
    } else if !facts.destination_known {
        WorkspaceRoute::Gone
    } else if !facts.same_daemon {
        WorkspaceRoute::Remote
    } else if facts.has_intent {
        WorkspaceRoute::Intent
    } else {
        WorkspaceRoute::Plain { departs: !facts.stays }
    }
}

// MARK: Workspace names (`TabMoves.nameInput`, `ownName`)

/// The kind `NewWorkspaceName` reads of a tab.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum NameKind {
    /// A conversation, page or app tab: only a name it shows of its own names the workspace.
    Page,
    Terminal,
    Browser,
    RemoteTerminal,
}

/// The name kind of a tab of `kind`; `app_tab`: it is an app's tab.
#[must_use]
pub fn name_kind(kind: &str, app_tab: bool) -> NameKind {
    if kind == "conversation" || app_tab {
        return NameKind::Page;
    }
    match kind {
        "browser" => NameKind::Browser,
        "remoteTerminal" => NameKind::RemoteTerminal,
        // A terminal, or a kind this app does not know: its title still names it.
        _ => NameKind::Terminal,
    }
}

/// Whether the renderer's live page title names the workspace: a browser tab that is not incognito
/// (an incognito title stays in memory, R102).
#[must_use]
pub fn reads_page_title(kind: &str, incognito: bool) -> bool {
    kind == "browser" && !incognito
}

/// Where a conversation, page or app tab's own name comes from.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum OwnName {
    /// An agent chat or New Tab page: named from its chat, never here.
    None,
    /// Its app's page title.
    App,
    /// Its page's title.
    Page,
    /// Its Home conversation's title or the Chief's name (`home_own_name`).
    Home,
}

/// Where the tab's own name comes from.
#[must_use]
pub fn own_name_source(agent_session: bool, app_tab: bool, page: bool) -> OwnName {
    if agent_session {
        OwnName::None
    } else if app_tab {
        OwnName::App
    } else if page {
        OwnName::Page
    } else {
        OwnName::Home
    }
}

/// A Home tab's own name: its title unless it is a generic label (`generic`: Home's titles), which
/// written now would stay as the user's name.
#[must_use]
pub fn home_own_name(title: &str, generic: &[String]) -> Option<String> {
    (!generic.iter().any(|label| label == title)).then(|| title.to_owned())
}

// MARK: Whole-pane moves (`TabMoves.movePane`, `PaneSwapDrag`)

/// Where on a pane a drop lands.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Zone {
    Center,
    Left,
    Right,
    Top,
    Bottom,
}

/// A layout drop target (`DropTarget`).
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum Target {
    Pane {
        pane: String,
        zone: Zone,
    },
    #[serde(rename_all = "camelCase")]
    NewColumn {
        screen: String,
        #[serde(default)]
        after: Option<String>,
    },
    NewDock {
        screen: String,
        edge: String,
    },
}

/// What a whole pane dropped on a target does.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum PaneMove {
    /// A split on `edge` of `pane`, the lead tab's room already decided.
    Split { pane: String, edge: Zone },
    /// A new column after `after` on `screen` (the anchor: `tab_moves_column_anchor`).
    Column { screen: String, after: String },
    /// A new dock on `edge` of `screen`.
    Dock { screen: String, edge: String },
    /// A target on the pane itself, or one that cannot take the move.
    Refused,
}

/// The commit for every tab of `source` dropped on `target`.
#[must_use]
pub fn pane_move(target: &Target, source: &str) -> PaneMove {
    match target {
        Target::Pane { zone: Zone::Center, .. } => PaneMove::Refused,
        Target::Pane { pane, .. } if pane == source => PaneMove::Refused,
        Target::Pane { pane, zone } => PaneMove::Split { pane: pane.clone(), edge: *zone },
        Target::NewColumn { after: None, .. } => PaneMove::Refused,
        Target::NewColumn { screen, after: Some(after) } => {
            PaneMove::Column { screen: screen.clone(), after: after.clone() }
        }
        Target::NewDock { screen, edge } => {
            PaneMove::Dock { screen: screen.clone(), edge: edge.clone() }
        }
    }
}

/// A mouse-down on a pane's tab strip, as `PaneSwapDrag.starts` reads it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct PanePress {
    pub command: bool,
    pub control: bool,
    pub shift: bool,
    pub option: bool,
    /// The press is on empty strip space (not a tab, chip or +).
    pub on_empty_strip: bool,
    /// A plain press there stays put (it is not the window's top row, where it moves the window).
    pub stays_put: bool,
}

/// Whether the press drags its pane: on empty strip space, no modifier but Option, and in the top
/// row only with Option.
#[must_use]
pub fn pane_drag_starts(press: PanePress) -> bool {
    !(press.command || press.control || press.shift)
        && press.on_empty_strip
        && (press.option || press.stays_put)
}

/// Whether an Option-press in the top row drags a pane, so the window must not move for it.
#[must_use]
pub fn pane_drag_claims(press: PanePress, strip_drags_panes: bool) -> bool {
    press.option && strip_drags_panes && pane_drag_starts(press)
}

/// Whether the drag shows `target` (None over the pane itself, where a drop leaves it in place).
#[must_use]
pub fn pane_drag_shows(target: Option<&Target>, own: &str) -> bool {
    match target {
        None => false,
        Some(Target::Pane { pane, .. }) => pane != own,
        Some(_) => true,
    }
}

/// What a pane drag's release does.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum PaneRelease {
    /// Onto another pane's center: the two swap.
    Swap { with: String },
    /// Onto an edge, a column gap or a dock band: the whole pane moves there.
    Move,
    /// Escape disarmed it, or no target: nothing moves.
    Nothing,
}

/// The release of a pane drag over `target` (hit with no dwell).
#[must_use]
pub fn pane_release(armed: bool, target: Option<&Target>, own: &str) -> PaneRelease {
    if !armed || !pane_drag_shows(target, own) {
        return PaneRelease::Nothing;
    }
    match target {
        Some(Target::Pane { pane, zone: Zone::Center }) => PaneRelease::Swap { with: pane.clone() },
        _ => PaneRelease::Move,
    }
}

// MARK: Link drags (`LinkDragSession`)

/// The macOS key code of Escape.
pub const ESCAPE_KEY: u16 = 53;

/// An event the link drag's local monitor sees.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum LinkEvent {
    Dragged,
    Up,
    Down,
    Key { code: u16 },
    Other,
}

/// What the link drag does with an event.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LinkStep {
    /// Track the pointer (the ghost and the preview follow it).
    pub update: bool,
    /// End the drag; `Some(true)` opens the link at the plan.
    pub finish: Option<bool>,
    /// The event stops here (else it goes on to the app).
    pub consumes: bool,
}

/// The link drag's answer to `event`. A mouse-down means a lost mouse-up (another tracking loop ate
/// it): the drag ends with nothing opened, and the press goes on.
#[must_use]
pub fn link_event(event: LinkEvent) -> LinkStep {
    match event {
        LinkEvent::Dragged => LinkStep { update: true, finish: None, consumes: true },
        LinkEvent::Up => LinkStep { update: true, finish: Some(true), consumes: true },
        LinkEvent::Down => LinkStep { update: false, finish: Some(false), consumes: false },
        LinkEvent::Key { code: ESCAPE_KEY } => {
            LinkStep { update: false, finish: Some(false), consumes: true }
        }
        LinkEvent::Key { .. } | LinkEvent::Other => LinkStep::default(),
    }
}

/// Whether a link drag starts: none runs, no tab drag runs, and the link drags.
#[must_use]
pub fn link_begins(link_dragging: bool, tab_dragging: bool, link_drags: bool) -> bool {
    !link_dragging && !tab_dragging && link_drags
}

/// What the layout under a link drag shows.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum LinkHover {
    /// No window layout under the pointer: nothing to show, no plan.
    None,
    /// The pointer left the layout's bounds: its preview ends.
    Cancel,
    /// The layout shows no target yet (the split dwell): no plan.
    Wait,
    /// A target the link cannot drop on: the highlight hides, no plan.
    Hide,
    /// A target with a plan: the release opens the link there.
    Plan,
}

/// The hover over a window: `has_layout` (a window with a layout under the pointer), `inside` (in its
/// bounds), `has_target` (the layout's tab-drag hit test answered) and `has_plan` (`link_plan` is not
/// refused).
#[must_use]
pub fn link_hover(has_layout: bool, inside: bool, has_target: bool, has_plan: bool) -> LinkHover {
    if !has_layout {
        LinkHover::None
    } else if !inside {
        LinkHover::Cancel
    } else if !has_target {
        LinkHover::Wait
    } else if !has_plan {
        LinkHover::Hide
    } else {
        LinkHover::Plan
    }
}

// MARK: Reveals (`DropReveal+Apply`)

/// What `applyReveal` reads: window ids, never windows.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct RevealFacts {
    pub shows_workspace: bool,
    pub makes_key: bool,
    /// The move landed in a workspace (None: only the fallback window is in play).
    pub workspace: Option<String>,
    /// The window of the drop or action.
    pub fallback: Option<String>,
    /// `fallback` lists the workspace (a guest too: two windows on one space).
    pub fallback_lists: bool,
    /// The registry's owner window of the workspace.
    pub owner: Option<String>,
    /// The windows that are open.
    pub open: Vec<String>,
}

/// The window changes a reveal makes.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RevealPlan {
    /// Select the workspace in this window.
    pub select_in: Option<String>,
    /// File the workspace into this window (no open window shows it).
    pub claim_in: Option<String>,
    /// Bring this window to the front (key).
    pub bring_to_front: Option<String>,
}

/// The parts of a reveal the focus expectation does not apply: which window shows the workspace and
/// which one becomes key. Focus itself never lands from here.
#[must_use]
pub fn reveal_plan(facts: &RevealFacts) -> RevealPlan {
    let mut plan = RevealPlan::default();
    let mut controller = facts.fallback.clone();
    if facts.workspace.is_some() {
        let shows =
            facts.fallback.as_ref().filter(|_| facts.fallback_lists).or(facts.owner.as_ref());
        let owner = shows.filter(|window| facts.open.contains(window)).cloned();
        if facts.shows_workspace {
            if owner.is_some() {
                plan.select_in.clone_from(&owner);
            } else {
                plan.claim_in.clone_from(&facts.fallback);
            }
        }
        controller = owner.or(controller);
    }
    if facts.makes_key {
        plan.bring_to_front = controller;
    }
    plan
}

/// What `landingWindow` reads.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct LandingFacts {
    /// The move goes into a workspace.
    pub has_workspace: bool,
    /// The drop's window, and whether it lists the workspace.
    pub preferring: Option<String>,
    pub preferring_lists: bool,
    /// The workspace's acting window, and whether it is open.
    pub acting: Option<String>,
    pub acting_open: bool,
    /// The acting window of the tab's workspace now.
    pub tab_acting: Option<String>,
}

/// The window that shows a tab after a move: the drop's window when it lists the workspace, else
/// the workspace's open acting window, else the one showing the tab's workspace now.
#[must_use]
pub fn landing_window(facts: &LandingFacts) -> Option<String> {
    if facts.has_workspace {
        if let Some(preferring) = facts.preferring.as_ref().filter(|_| facts.preferring_lists) {
            return Some(preferring.clone());
        }
        if let Some(acting) = facts.acting.as_ref().filter(|_| facts.acting_open) {
            return Some(acting.clone());
        }
    }
    facts.tab_acting.clone()
}

// MARK: The vertical tab list's drop (`VerticalTabDrop`)

/// One tab of the vertical list, in `TabStripModel.orderedTabs` order.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ListTab {
    pub id: String,
    pub is_pinned: bool,
    pub group_id: Option<String>,
}

/// What a drop on a slot of the vertical tab list asks the app to do (`TabStripIntent`).
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum ListIntent {
    /// Within its own group (or outside groups): `to` is the tab's final index.
    Reorder { id: String, from: usize, to: usize },
    /// Several selected tabs moved together: every tab's final order.
    ReorderTabs { order: Vec<String> },
    /// The tab joins `group` at final index `index`.
    AddToGroup { id: String, group: String, index: usize },
    /// The grouped tab leaves its group, at final index `index`.
    RemoveFromGroup { id: String, index: usize },
}

/// The vertical list a drop lands in.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct VerticalDrop {
    pub tabs: Vec<ListTab>,
    /// The multi-selection (empty while only the active tab is selected).
    pub selection: BTreeSet<String>,
    /// The strip has groups: a drag moves its one tab (a group keeps its members together).
    pub has_groups: bool,
}

impl VerticalDrop {
    /// A drag of `id` moves every selected tab (Chrome's `MoveSelectedTabsTo`).
    #[must_use]
    pub fn moves_selection(&self, id: &str) -> bool {
        self.selection.len() > 1 && self.selection.contains(id) && !self.has_groups
    }

    /// The intent for dropping `id` before `tabs[index]` (`tabs.len()`: at the end) in `group`
    /// (None: outside every group). None when the drop changes nothing. Pinned tabs stay among the
    /// pinned tabs, and other tabs after them.
    #[must_use]
    pub fn intent(&self, id: &str, index: i64, group: Option<&str>) -> Option<ListIntent> {
        let from = self.tabs.iter().position(|tab| tab.id == id)?;
        let count = self.tabs.len();
        let position = index.clamp(0, count as i64) as usize;
        if self.moves_selection(id) {
            let current: Vec<String> = self.tabs.iter().map(|tab| tab.id.clone()).collect();
            let pinned: BTreeSet<String> =
                self.tabs.iter().filter(|tab| tab.is_pinned).map(|tab| tab.id.clone()).collect();
            let rest = self
                .tabs
                .iter()
                .take(position)
                .filter(|tab| !self.selection.contains(&tab.id))
                .count();
            let order = tabs_selection::moving(&current, &pinned, &self.selection, rest as i64);
            return (order != current).then_some(ListIntent::ReorderTabs { order });
        }
        let dragged = self.tabs.get(from)?;
        let pinned_count = self.tabs.iter().filter(|tab| tab.is_pinned).count();
        let final_index = if position > from { position - 1 } else { position };
        let reorder =
            |to: usize| (to != from).then(|| ListIntent::Reorder { id: id.to_owned(), from, to });
        if dragged.is_pinned {
            return reorder(final_index.min(pinned_count.saturating_sub(1)));
        }
        let final_index = final_index.max(pinned_count).min(count - 1);
        if dragged.group_id.as_deref() == group {
            return reorder(final_index);
        }
        Some(match group {
            Some(group) => ListIntent::AddToGroup {
                id: id.to_owned(),
                group: group.to_owned(),
                index: final_index,
            },
            None => ListIntent::RemoveFromGroup { id: id.to_owned(), index: final_index },
        })
    }
}

// MARK: The sidebar's filter (`SidebarFilter`)

/// One sidebar row the filter reads.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct FilterRow {
    pub id: String,
    pub title: String,
    pub folder_line: Option<String>,
    pub status: Option<String>,
}

/// Case-, diacritic- and width-insensitive folding (Foundation's `folding([.caseInsensitive,
/// .diacriticInsensitive, .widthInsensitive])`): compatibility-decomposed, marks dropped, lowercased.
#[must_use]
pub fn fold(text: &str) -> String {
    text.nfkd().filter(|c| !is_combining_mark(*c)).flat_map(char::to_lowercase).collect()
}

/// The rows whose title, folder line or status hold every whitespace-separated token of `query`, in
/// row order; None for a query with no token (no filter).
#[must_use]
pub fn filter_matches(query: &str, rows: &[FilterRow]) -> Option<Vec<String>> {
    let tokens: Vec<String> = query.split_whitespace().map(fold).collect();
    if tokens.is_empty() {
        return None;
    }
    let mut seen = BTreeSet::new();
    let matches = rows
        .iter()
        .filter(|row| {
            let haystack = fold(&format!(
                "{} {} {}",
                row.title,
                row.folder_line.as_deref().unwrap_or(""),
                row.status.as_deref().unwrap_or("")
            ));
            tokens.iter().all(|token| haystack.contains(token.as_str()))
        })
        .filter(|row| seen.insert(row.id.clone()))
        .map(|row| row.id.clone())
        .collect();
    Some(matches)
}

#[cfg(test)]
#[path = "tab_moves_tests.rs"]
mod tests;
