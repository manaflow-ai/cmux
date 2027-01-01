//! The tab drag session's drop target rules, ported from the app's `TabDropTargets`,
//! `BonsplitDropRules`, `TabPromotion`, `StripOrder` and `TabDragSession+Commit`, `+State`,
//! `+Workspaces`, `+WorkspaceMerge`, `+SourceWorkspace` (step A of the Swift-to-Rust move in
//! RFD why-swift; the Swift stays until the app-ffi re-pin, then goes). No I/O.
//!
//! The session's own decisions (velocity, commit path, gap slot, reveal) are
//! [`crate::tab_drag_session`]; the pane edge mapping (`TabDropEdgeMapping`), the own-place
//! check, the split-behind rule and the column anchor are `cmux-layout-reducer`'s
//! `tab_drag_rules` and `cmux_pane_edge_*`. [`DropKind`] has the same JSON as that crate's, so
//! an answer here feeds `tab_drag_rule_resolve` as it is.
//!
//! - [`drag_id`], [`own_place`]: the key a surface reads a drag by, and the dragged tabs' own
//!   slot in a strip (bonsplit, #22287).
//! - [`sidebar_kind`]: the drop a sidebar hit (or a row that refuses) proposes.
//! - [`clamp_to_layout`], [`layout_kind`]: a point of the window moved into the layout, and the
//!   drop a layout target proposes.
//! - [`PROMOTE_ACTIONS`], [`stays_put_kind`], [`tab_stays_put`], [`menu_removals`]: Home keeps
//!   its own tab.
//! - [`merge_allowed`], [`merge_hit_keeps`], [`finish_closing`]: a sidebar workspace merged into
//!   a shown one, and the emptied workspace's close.
//! - [`whole_group`], [`drags_all_of_source`], [`workspace_highlight`], [`landing_frame`]: a
//!   sidebar workspace drag's hit and landing.
//! - [`source_workspace_move`], [`emptied_pane`], [`group_split`], [`reorder_continues`]: the
//!   commit's smaller choices.

use serde::{Deserialize, Serialize};

/// What is dragged, as a surface keys it (`TabDragPayload`).
#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum Payload {
    /// One tab.
    Tab { id: String },
    /// A tab group and its member tabs, in strip order.
    Group {
        id: String,
        #[serde(default)]
        tab_ids: Vec<String>,
    },
}

/// The tab or group id a surface keys the drag by (`TabDragPayload.dragID`).
pub fn drag_id(payload: &Payload) -> &str {
    match payload {
        Payload::Tab { id } | Payload::Group { id, .. } => id,
    }
}

/// A tab of a strip, in display order.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct StripTab {
    pub id: String,
    #[serde(default)]
    pub group_id: Option<String>,
}

/// Where a drop on a pane's body leaves the dragged tabs.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct OwnPlace {
    pub index: usize,
    pub group: Option<String>,
}

/// The dragged tabs' own slot in a strip showing `tabs`, and for a single tab its own tab group,
/// so a drop on their own pane's body changes nothing (bonsplit, #22287). None when they are not
/// in it.
pub fn own_place(payload: &Payload, tabs: &[StripTab]) -> Option<OwnPlace> {
    let first = match payload {
        Payload::Tab { id } => Some(id.as_str()),
        Payload::Group { tab_ids, .. } => tab_ids.first().map(String::as_str),
    };
    let index = tabs.iter().position(|tab| Some(tab.id.as_str()) == first)?;
    let group = match payload {
        Payload::Tab { .. } => tabs[index].group_id.clone(),
        Payload::Group { .. } => None,
    };
    Some(OwnPlace { index, group })
}

/// A pane edge (the drag's `TabDropEdge`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Edge {
    Left,
    Right,
    Top,
    Bottom,
}

/// Where a proposal lands (`TabDropKind`); the JSON of `cmux-layout-reducer`'s `DropKind`.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum DropKind {
    Strip {
        strip_id: String,
        index: i64,
        #[serde(default)]
        group_id: Option<String>,
    },
    NewSplit {
        pane_id: String,
        edge: Edge,
    },
    NewColumn {
        screen_id: String,
        #[serde(default)]
        after_column_id: Option<String>,
    },
    NewDock {
        screen_id: String,
        edge: String,
    },
    /// A new workspace at root `index` (negative: no slot), inside `group_id` when set.
    NewWorkspace {
        #[serde(default)]
        group_id: Option<String>,
        index: i64,
    },
    Workspace {
        id: String,
    },
}

/// What the sidebar answered under the pointer (`SidebarTabDropHit.drop`).
#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum SidebarDrop {
    /// Onto a workspace row: the tabs join it.
    IntoWorkspace { id: String },
    /// A gap: a new workspace there. `root_index` is the daemon root index the bridge resolved
    /// for the gap (none when it resolves to no slot).
    NewWorkspace {
        #[serde(default)]
        group: Option<String>,
        #[serde(default)]
        root_index: Option<i64>,
    },
    /// A collapsed group: a new workspace at its end.
    IntoGroup { group: String },
}

/// A sidebar proposal: the kind, and whether it is a refusal that previews with its reason.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SidebarProposal {
    pub kind: DropKind,
    pub refused: bool,
}

/// The drop the sidebar proposes for its `hit`. Without one, a row that refuses the tab
/// (`refuses`) still previews a new workspace with why (tab-dnd); else nothing.
pub fn sidebar_kind(hit: Option<&SidebarDrop>, refuses: bool) -> Option<SidebarProposal> {
    let kind = match hit {
        None if refuses => {
            return Some(SidebarProposal {
                kind: DropKind::NewWorkspace { group_id: None, index: -1 },
                refused: true,
            });
        }
        None => return None,
        Some(SidebarDrop::IntoWorkspace { id }) => DropKind::Workspace { id: id.clone() },
        Some(SidebarDrop::NewWorkspace { group, root_index }) => {
            DropKind::NewWorkspace { group_id: group.clone(), index: root_index.unwrap_or(-1) }
        }
        Some(SidebarDrop::IntoGroup { group }) => {
            DropKind::NewWorkspace { group_id: Some(group.clone()), index: -1 }
        }
    };
    Some(SidebarProposal { kind, refused: false })
}

/// A point or rect in one coordinate space.
#[derive(Clone, Copy, Debug, Default, PartialEq, Deserialize, Serialize)]
#[serde(default)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Rect {
    fn mid_x(&self) -> f64 {
        self.x + self.width / 2.0
    }
    fn mid_y(&self) -> f64 {
        self.y + self.height / 2.0
    }
}

/// A point.
#[derive(Clone, Copy, Debug, Default, PartialEq, Deserialize, Serialize)]
pub struct Point {
    pub x: f64,
    pub y: f64,
}

/// `point` (layout coordinates) moved to the nearest point half a point inside `bounds`, so a
/// drop anywhere in the window (title bar, window edges) lands on the layout. None for an empty
/// layout.
pub fn clamp_to_layout(point: Point, bounds: Rect) -> Option<Point> {
    if bounds.width <= 0.0 || bounds.height <= 0.0 {
        return None;
    }
    let (min_x, max_x) = (bounds.x + 0.5, bounds.x + bounds.width - 0.5);
    let (min_y, max_y) = (bounds.y + 0.5, bounds.y + bounds.height - 0.5);
    Some(Point { x: point.x.max(min_x).min(max_x), y: point.y.max(min_y).min(max_y) })
}

/// The layout's target under the pointer (`LayoutTabDragTarget`), with what the app knows of it.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum LayoutTarget {
    /// A pane's center: its strip, its tab count, and the dragged tabs' own place in it.
    Center {
        strip_id: String,
        tab_count: usize,
        #[serde(default)]
        own: Option<OwnPlace>,
    },
    /// A pane's edge zone.
    Edge {
        pane_id: String,
        edge: Edge,
    },
    NewColumn {
        screen_id: String,
        #[serde(default)]
        after: Option<String>,
    },
    NewDock {
        screen_id: String,
        edge: String,
    },
}

/// The drop a layout target proposes: a center joins the strip at its end, or keeps the dragged
/// tabs at their own place when they are in it.
pub fn layout_kind(target: LayoutTarget) -> DropKind {
    match target {
        LayoutTarget::Center { strip_id, tab_count, own } => {
            let OwnPlace { index, group } =
                own.unwrap_or(OwnPlace { index: tab_count, group: None });
            DropKind::Strip {
                strip_id,
                index: i64::try_from(index).unwrap_or(i64::MAX),
                group_id: group,
            }
        }
        LayoutTarget::Edge { pane_id, edge } => DropKind::NewSplit { pane_id, edge },
        LayoutTarget::NewColumn { screen_id, after } => {
            DropKind::NewColumn { screen_id, after_column_id: after }
        }
        LayoutTarget::NewDock { screen_id, edge } => DropKind::NewDock { screen_id, edge },
    }
}

/// The actions that promote a tab out of its workspace (`TabPromotion.actions`).
pub const PROMOTE_ACTIONS: &[&str] = &["palette.moveTabToNewWorkspace", "tab.moveToNewWindow"];

/// The workspace kinds that keep their tabs and never merge away (Home; Lawrence 2026-10-05).
pub const FIXED_KINDS: &[&str] = &["home"];

/// Whether a workspace of `kind` keeps its tabs (`WorkspaceMerge.staysPut`).
pub fn stays_put_kind(kind: Option<&str>) -> bool {
    FIXED_KINDS.contains(&kind.unwrap_or(""))
}

/// Whether a tab stays in its workspace: the workspace is a fixed kind and Home's dock keeps the
/// tab (`HomeDock.keepsTab`, read by the app). Leo 2026-10-09: Home keeps its own tab.
pub fn tab_stays_put(kind: Option<&str>, home_keeps_tab: bool) -> bool {
    stays_put_kind(kind) && home_keeps_tab
}

/// The tab menu entries a tab that stays put leaves out.
pub fn menu_removals(keeps_tab: bool) -> &'static [&'static str] {
    if keeps_tab { PROMOTE_ACTIONS } else { &[] }
}

/// Facts of a sidebar workspace drag over a shown workspace.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", default)]
pub struct MergeFacts {
    /// The dragged workspace ids.
    pub ids: Vec<String>,
    /// The drag carries a workspace group.
    pub is_group: bool,
    /// The first dragged workspace still exists, and its kind.
    pub source_exists: bool,
    pub source_kind: Option<String>,
    /// The workspace on screen under the pointer; none when there is none.
    pub shown_id: Option<String>,
    /// Both are on one machine's daemon.
    pub same_daemon: bool,
}

/// Whether the dragged workspaces may merge into the shown one: one workspace, not a group, not
/// a fixed kind, not the shown one, on the same machine (`WorkspaceMerge.allowed`).
pub fn merge_allowed(facts: &MergeFacts) -> bool {
    let [id] = facts.ids.as_slice() else { return false };
    !facts.is_group
        && facts.source_exists
        && !stays_put_kind(facts.source_kind.as_deref())
        && facts.shown_id.as_deref().is_some_and(|shown| shown != id)
        && facts.same_daemon
}

/// Whether a layout proposal stays a merge target: it is a kind a merge takes, and with
/// `sidebar.multiView` a screen edge dock band places the workspace beside instead.
pub fn merge_hit_keeps(kind: &DropKind, merges: bool, multi_view: bool) -> bool {
    merges && !(multi_view && matches!(kind, DropKind::NewDock { .. }))
}

/// What happens to a workspace a move emptied once the move settled.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Closing {
    /// It closes (`close-workspace`, if empty).
    Close,
    /// Repairs apply again: it was not moved out, it is gone, it kept a tab, or no daemon has it.
    EndClosing,
}

/// The emptied workspace's end (`WorkspaceMerge.finishClosing`).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ClosingFacts {
    pub moved: bool,
    pub exists: bool,
    /// Every pane of every screen has no tab.
    pub all_empty: bool,
    pub has_daemon: bool,
}

/// Whether the emptied workspace closes or lets repairs apply again.
pub fn finish_closing(facts: ClosingFacts) -> Closing {
    if facts.moved && facts.exists && facts.all_empty && facts.has_daemon {
        Closing::Close
    } else {
        Closing::EndClosing
    }
}

/// Whether a workspace drag's sidebar hit takes the whole group: a group dragged into another
/// window's sidebar.
pub fn whole_group(is_group: bool, other_window: bool) -> bool {
    is_group && other_window
}

/// Whether the drag carries every workspace of the source window (it moves the window instead).
pub fn drags_all_of_source(ids: &[String], members: &[String]) -> bool {
    !members.is_empty() && members.iter().all(|member| ids.contains(member))
}

/// What a workspace drag's outcome is, as the highlight reads it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum WorkspaceOutcome {
    Cancel,
    MoveWindow,
    NewWindow,
    /// Into a window: a sidebar slot, a group, a merge.
    Window,
    /// Into a window, appended (the window's content, not its sidebar).
    WindowAppend,
    /// Beside the shown workspace (`sidebar.multiView`).
    Beside,
}

/// Where the outline comes from.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Highlight {
    None,
    /// The sidebar's or layout's hit frame.
    Hit,
    /// The whole window's frame.
    WindowFrame,
    /// The beside highlight at the pointer's edge.
    Beside,
}

/// The workspace drag's outline: none for a cancel (and for a crossing of incognito and normal
/// windows, which cancels), the window frame for an append without a hit, the beside band when
/// the window has one, else the hit.
pub fn workspace_highlight(
    outcome: WorkspaceOutcome,
    crosses_incognito: bool,
    has_hit: bool,
    has_beside: bool,
) -> Highlight {
    match outcome {
        WorkspaceOutcome::Cancel => Highlight::None,
        WorkspaceOutcome::Window | WorkspaceOutcome::WindowAppend | WorkspaceOutcome::Beside
            if crosses_incognito =>
        {
            Highlight::None
        }
        WorkspaceOutcome::WindowAppend if !has_hit => Highlight::WindowFrame,
        WorkspaceOutcome::Beside if has_beside => Highlight::Beside,
        _ if has_hit => Highlight::Hit,
        _ => Highlight::None,
    }
}

/// The ghost's landing frame for a committed workspace drag: its card centered on the target.
pub fn landing_frame(target: Rect, card: Rect) -> Rect {
    Rect {
        x: target.mid_x() - card.width / 2.0,
        y: target.mid_y() - card.height / 2.0,
        width: card.width,
        height: card.height,
    }
}

/// How a whole workspace moves to the sidebar's last drop (`moveSourceWorkspace`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum SourceMove {
    /// At the gap, counted without the workspace's own row.
    AtGapExcludingSelf,
    IntoGroup,
    /// Appended (no slot).
    Append,
}

/// The kind of the sidebar's last drop, as the source workspace move reads it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum LastDropKind {
    NewWorkspace,
    IntoGroup,
    IntoWorkspace,
}

/// The move for the sidebar's `last` drop (none: no sidebar drop).
pub fn source_workspace_move(last: Option<LastDropKind>) -> SourceMove {
    match last {
        Some(LastDropKind::NewWorkspace) => SourceMove::AtGapExcludingSelf,
        Some(LastDropKind::IntoGroup) => SourceMove::IntoGroup,
        Some(LastDropKind::IntoWorkspace) | None => SourceMove::Append,
    }
}

/// The layout pane the drag empties (it closes with the move); none when it keeps a tab.
pub fn emptied_pane(empties_source_pane: bool, source_pane_id: &str) -> Option<&str> {
    empties_source_pane.then_some(source_pane_id)
}

/// How a group dropped on a pane edge splits.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum GroupSplit {
    /// The group's own pane with only it: the New Tab page opens behind it (`TabMoves.splitBehind`).
    Behind,
    /// A new split; `emptying` when the group empties its source pane (it closes in the same step).
    New { emptying: bool },
}

/// The group split for a pane edge (`executeGroup`'s new split).
pub fn group_split(splits_behind: bool, empties_source_pane: bool) -> GroupSplit {
    if splits_behind {
        GroupSplit::Behind
    } else {
        GroupSplit::New { emptying: empties_source_pane }
    }
}

/// Whether a multi-tab reorder takes another step: under one move per tab, and a step remains
/// (`StripOrder.reorder(toward:)`; else the strips settle).
pub fn reorder_continues(moved: usize, count: usize, has_step: bool) -> bool {
    moved < count && has_step
}

#[cfg(test)]
#[path = "tab_drop_targets_tests.rs"]
mod tests;
