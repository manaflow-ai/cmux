//! One window's sidebar model rules (`sidebar_model`), moved from Swift
//! (`CmuxNextSidebar/Model/SidebarModel.swift`): the decisions the `@Observable` model makes,
//! without its observation, caches or callbacks, which stay in Swift.
//!
//! Each request names one rule (`rule`):
//!
//! - `presentation`: the width the sidebar takes (`displayWidth`), how far the content sits from
//!   its edge (`contentInset`), the narrowest and widest it may be (`minimumWidth`, `widthRange`)
//!   and a width clamped to them.
//! - `toggle`: Toggle Sidebar's next state (the rail opens and closes its full sidebar; otherwise
//!   shown and hidden swap, and a shown sidebar never floats).
//! - `present`: a presentation set from any path (a shown sidebar stops floating) and whether it
//!   tells `onPresentationChange`.
//! - `orderedSelection`: the selection in drawn order, pinned tiles first (#27701).
//! - `actionTargets`: what a row verb on one row acts on (the selection, or the row alone).
//! - `locksReorder`: whether drag and keyboard reorder are off.
//! - `selectionReprojects`: whether a selection change must project the sections again.
//! - `listsOnce`: whether the sections list a workspace exactly once (reuses `sidebar_sections`).
//! - `dropClosed`: the selection and shown workspace after a close.
//! - `expandSections`: the collapsed sections to open so the shown workspace has a row.
//! - `groupFold`: what folding or opening one group does.
//! - `takeUserMove`: whether this structural set follows the user's keyboard move.
//! - `listMachines`: the machine marks, cloud machines and status labels the list draws.
//! - `rowLimit`: the list's row limit (Projects and Recents list a group's first rows).
//! - `clock`: the minute relative times count from.
//!
//! Localized text and the calendar's start of day stay in Swift.

use crate::sidebar_sections::{Node, Section};
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;

/// A workspace, section, layout section or machine id.
pub type Id = String;

/// Shown or hidden (`SidebarPresentation`).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Presentation {
    #[default]
    Shown,
    Hidden,
}

/// The standard sidebar or the thin rail (`SidebarLayoutStyle`).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Style {
    #[default]
    Standard,
    Rail,
}

/// The view state Toggle Sidebar and a presentation set change.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct View {
    pub presentation: Presentation,
    pub style: Style,
    /// The rail's full sidebar is open over the content (`isRailOpen`).
    pub rail_open: bool,
    /// The hidden sidebar floats over the content (`isFloating`).
    pub floating: bool,
}

/// The sidebar's widths: the user's, the titlebar row's need and the tunables.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Widths {
    pub width: f64,
    #[serde(default)]
    pub titlebar_controls_width: f64,
    /// `SidebarTunables` `sidebarMinWidth` and `sidebarMaxWidth`.
    pub min_width: f64,
    pub max_width: f64,
    /// `SidebarRailLayout.Metrics().railWidth`.
    pub rail_width: f64,
}

/// The `presentation` rule's answer.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Geometry {
    pub display_width: f64,
    pub content_inset: f64,
    pub minimum_width: f64,
    pub width_range: [f64; 2],
    /// `width` clamped to `width_range`, as the model's setter keeps it.
    pub width: f64,
    pub hidden: bool,
}

/// The narrowest the sidebar gets: the tunable or what the titlebar row's controls need.
pub fn minimum_width(widths: &Widths) -> f64 {
    widths.min_width.max(widths.titlebar_controls_width)
}

/// From `minimum_width` to the tunable maximum (never below the minimum).
pub fn width_range(widths: &Widths) -> [f64; 2] {
    let low = minimum_width(widths);
    [low, low.max(widths.max_width)]
}

/// A width clamped to `width_range`.
pub fn clamp_width(width: f64, widths: &Widths) -> f64 {
    let [low, high] = width_range(widths);
    width.max(low).min(high)
}

/// The sidebar's widths for `view`.
pub fn geometry(view: &View, widths: &Widths) -> Geometry {
    let width = clamp_width(widths.width, widths);
    let display_width = match view.presentation {
        Presentation::Shown if view.style == Style::Rail && !view.rail_open => widths.rail_width,
        Presentation::Shown => width,
        Presentation::Hidden if view.floating => width,
        Presentation::Hidden => 0.0,
    };
    let content_inset = match (view.presentation, view.style) {
        (Presentation::Hidden, _) => 0.0,
        (Presentation::Shown, Style::Standard) => width,
        (Presentation::Shown, Style::Rail) => widths.rail_width,
    };
    Geometry {
        display_width,
        content_inset,
        minimum_width: minimum_width(widths),
        width_range: width_range(widths),
        width,
        hidden: view.presentation == Presentation::Hidden,
    }
}

/// The `present` rule's answer: the new view and whether the presentation changed.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Presented {
    pub view: View,
    pub changed: bool,
}

/// `presentation` set to `to` from any path: shown, the sidebar has its place, nothing floats.
pub fn present(view: View, to: Presentation) -> Presented {
    let mut next = view;
    next.presentation = to;
    if to == Presentation::Shown {
        next.floating = false;
    }
    Presented { view: next, changed: to != view.presentation }
}

/// Toggle Sidebar: the rail, shown, opens or closes its full sidebar over the content; otherwise
/// shown and hidden swap (a floating sidebar is hidden, so it shows where it is).
pub fn toggle(view: View) -> Presented {
    if view.style == Style::Rail && view.presentation == Presentation::Shown {
        return Presented { view: View { rail_open: !view.rail_open, ..view }, changed: false };
    }
    let to = match view.presentation {
        Presentation::Hidden => Presentation::Shown,
        Presentation::Shown => Presentation::Hidden,
    };
    present(view, to)
}

/// The selection in drawn order: `listed` is the selection's rows in tree order; a pinned
/// workspace drawn only as a tile is no section node, so such ones come first, in `drawn` order.
pub fn ordered_selection(selection: &BTreeSet<Id>, listed: &[Id], drawn: &[Id]) -> Vec<Id> {
    if listed.len() >= selection.len() {
        return listed.to_vec();
    }
    let listed_set: BTreeSet<&Id> = listed.iter().collect();
    let mut out: Vec<Id> = drawn
        .iter()
        .filter(|id| selection.contains(*id) && !listed_set.contains(id))
        .cloned()
        .collect();
    out.extend(listed.iter().cloned());
    out
}

/// What a row verb on `id` acts on: the whole ordered selection when `id` is one of two or more
/// selected rows, else `id` alone.
pub fn action_targets(selection: &BTreeSet<Id>, ordered: &[Id], id: &str) -> Vec<Id> {
    if selection.len() > 1 && selection.contains(id) {
        ordered.to_vec()
    } else {
        vec![id.to_owned()]
    }
}

/// Drag and keyboard reorder are off while the drawn order is not the model's: filtering (unless
/// the sidebar document's anchored drag is on), or grouping.
pub fn locks_reorder(filtering: bool, doc_drag: bool, grouped: bool) -> bool {
    (filtering && !doc_drag) || grouped
}

/// The `selectionReprojects` rule's input.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Reprojection {
    /// The last projection showed the old selection only because it was selected.
    pub spared: bool,
    /// The new selection when it is a workspace.
    pub workspace: Option<Id>,
    /// The new workspace's own settings rule hides it.
    pub hidden_workspace: bool,
    /// Any section is hidden by the settings.
    pub hides_sections: bool,
    /// The shown sections list the new workspace.
    pub listed: bool,
}

/// Whether selecting changes what the customization shows: the old selection was spared, or the
/// new one is a workspace the settings hide (its own rule, or a hidden section's row).
pub fn selection_reprojects(r: &Reprojection) -> bool {
    if r.spared {
        return true;
    }
    if r.workspace.is_none() {
        return false;
    }
    r.hidden_workspace || (r.hides_sections && !r.listed)
}

/// Whether `sections` list workspace `id` once (a loose row or a group member); stops at a second.
pub fn lists_once(id: &str, sections: &[Section]) -> bool {
    let mut seen = 0;
    for section in sections {
        for node in &section.nodes {
            match node {
                Node::Workspace(ws) => seen += usize::from(ws.id == id),
                Node::Group(group) => {
                    seen += group.workspaces.iter().filter(|w| w.id == id).count()
                }
                Node::Item { .. } => {}
            }
            if seen > 1 {
                return false;
            }
        }
    }
    seen == 1
}

/// The `dropClosed` rule's answer.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AfterClose {
    pub selection: BTreeSet<Id>,
    pub active: Option<Id>,
    /// The shown workspace closed, so `active` is the successor (`SidebarCloseSuccessor`).
    pub moved: bool,
}

/// The selection less the closed workspaces; when the shown one closed, `successor` is shown and
/// is the whole selection.
pub fn drop_closed(
    selection: &BTreeSet<Id>,
    active: Option<&Id>,
    closed: &BTreeSet<Id>,
    successor: Option<&Id>,
) -> AfterClose {
    let mut out = AfterClose {
        selection: selection.difference(closed).cloned().collect(),
        active: active.cloned(),
        moved: false,
    };
    if let Some(active) = active
        && closed.contains(active)
    {
        out.active = successor.cloned();
        out.selection = successor.into_iter().cloned().collect();
        out.moved = true;
    }
    out
}

/// One section that lists the shown workspace, as `expandSections` reads it.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Listing {
    pub id: Id,
    /// The section's own `isCollapsed`.
    pub collapsed: bool,
    /// A document section's layout id (`SidebarSection.kind` `.custom`).
    pub layout: Option<Id>,
}

/// The `expandSections` rule's answer: what to take out of each collapsed set.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Expand {
    pub sections: BTreeSet<Id>,
    pub layout_sections: BTreeSet<Id>,
}

/// The collapsed sections that hide the shown workspace (a machine or Pinned section, a document
/// section). A collapsed group stays closed: it draws its active member as its one row.
pub fn expand_sections(
    listings: &[Listing],
    collapsed: &BTreeSet<Id>,
    collapsed_layout: &BTreeSet<Id>,
) -> Expand {
    let mut out = Expand::default();
    for listing in listings {
        if listing.collapsed || collapsed.contains(&listing.id) {
            out.sections.insert(listing.id.clone());
        }
        if let Some(layout) = &listing.layout
            && collapsed_layout.contains(layout)
        {
            out.layout_sections.insert(layout.clone());
        }
    }
    out
}

/// What `setGroupCollapsed` does.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Fold {
    /// No listed group has the id: false, nothing changes.
    Missing,
    /// Already folded or open as asked: true, nothing changes.
    Unchanged,
    /// The group folds or opens: its revealed members are forgotten, the revision moves and the
    /// list splices the group's rows.
    Changes,
}

/// Folding (`to`) or opening a group that is `current` (none when not listed).
pub fn group_fold(current: Option<bool>, to: bool) -> Fold {
    match current {
        None => Fold::Missing,
        Some(c) if c == to => Fold::Unchanged,
        Some(_) => Fold::Changes,
    }
}

/// Whether the set at `revision` follows the user's move marked at `mark`; the mark is taken then.
pub fn take_user_move(mark: Option<u64>, revision: u64) -> (bool, Option<u64>) {
    match mark {
        Some(m) if m != revision => (true, None),
        other => (false, other),
    }
}

/// A computer the sections list (`SidebarMachine`).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Machine {
    pub id: Id,
    /// `local`, `cloud` or `remote`.
    pub kind: String,
    /// Its header already shows its status (`holdsStatusLabel`).
    pub holds_status_label: bool,
    /// Its status asks for attention (`Strings.attentionStatus` has a label for it).
    pub attention: bool,
}

/// The `listMachines` rule's answer.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Machines {
    /// The cloud machines' ids.
    pub cloud: BTreeSet<Id>,
    /// The machines rows carry a mark for: none while one computer is listed; this Mac only with
    /// `showsLocalMachine`.
    pub marked: Vec<Id>,
    /// With one list (`groupsByComputer` off), the machines whose status a row shows.
    pub status_labels: Vec<Id>,
}

/// The machine options of the list layout, from the sections' machines in order.
pub fn list_machines(listed: &[Machine], groups_by_computer: bool, shows_local: bool) -> Machines {
    let mut out = Machines {
        cloud: listed.iter().filter(|m| m.kind == "cloud").map(|m| m.id.clone()).collect(),
        ..Machines::default()
    };
    if !groups_by_computer {
        for m in listed {
            if m.kind != "local"
                && !m.holds_status_label
                && m.attention
                && !out.status_labels.contains(&m.id)
            {
                out.status_labels.push(m.id.clone());
            }
        }
    }
    let distinct: BTreeSet<&Id> = listed.iter().map(|m| &m.id).collect();
    if distinct.len() > 1 {
        let mut seen = BTreeSet::new();
        for m in listed {
            if seen.insert(&m.id) && (m.kind != "local" || shows_local) {
                out.marked.push(m.id.clone());
            }
        }
    }
    out
}

/// The list's row limit: Projects and Recents list a group's first `project_limit` rows and
/// "Show N more" when no limit is set.
pub fn row_limit(groups_by_recents: bool, limit: i64, project_limit: i64) -> i64 {
    if groups_by_recents && limit == 0 { project_limit } else { limit }
}

/// The instant relative times (`2h`) count from: this minute. None: the caller's start of today.
pub fn clock(relative: bool, now: f64) -> Option<f64> {
    relative.then(|| (now / 60.0).floor() * 60.0)
}

/// One `sidebar_model` request.
#[derive(Clone, Debug, Deserialize)]
#[serde(tag = "rule", rename_all = "camelCase")]
pub enum Request {
    Presentation {
        #[serde(default)]
        view: View,
        widths: Widths,
    },
    Toggle {
        #[serde(default)]
        view: View,
    },
    Present {
        #[serde(default)]
        view: View,
        to: Presentation,
    },
    #[serde(rename_all = "camelCase")]
    OrderedSelection {
        selection: BTreeSet<Id>,
        #[serde(default)]
        listed: Vec<Id>,
        #[serde(default)]
        drawn: Vec<Id>,
    },
    ActionTargets {
        selection: BTreeSet<Id>,
        #[serde(default)]
        ordered: Vec<Id>,
        id: Id,
    },
    #[serde(rename_all = "camelCase")]
    LocksReorder {
        #[serde(default)]
        filtering: bool,
        #[serde(default)]
        doc_drag: bool,
        #[serde(default)]
        grouped: bool,
    },
    SelectionReprojects(Reprojection),
    ListsOnce {
        id: Id,
        sections: Vec<Section>,
    },
    DropClosed {
        #[serde(default)]
        selection: BTreeSet<Id>,
        #[serde(default)]
        active: Option<Id>,
        closed: BTreeSet<Id>,
        #[serde(default)]
        successor: Option<Id>,
    },
    #[serde(rename_all = "camelCase")]
    ExpandSections {
        listings: Vec<Listing>,
        #[serde(default)]
        collapsed: BTreeSet<Id>,
        #[serde(default)]
        collapsed_layout: BTreeSet<Id>,
    },
    GroupFold {
        #[serde(default)]
        current: Option<bool>,
        to: bool,
    },
    TakeUserMove {
        #[serde(default)]
        mark: Option<u64>,
        revision: u64,
    },
    #[serde(rename_all = "camelCase")]
    ListMachines {
        machines: Vec<Machine>,
        #[serde(default)]
        groups_by_computer: bool,
        #[serde(default)]
        shows_local_machine: bool,
    },
    #[serde(rename_all = "camelCase")]
    RowLimit {
        #[serde(default)]
        groups_by_recents: bool,
        #[serde(default)]
        limit: i64,
        project_limit: i64,
    },
    Clock {
        #[serde(default)]
        relative: bool,
        now: f64,
    },
}

/// The answer to one `sidebar_model` request.
pub fn respond(request: Request) -> serde_json::Value {
    use serde_json::{json, to_value};
    let value = match request {
        Request::Presentation { view, widths } => to_value(geometry(&view, &widths)),
        Request::Toggle { view } => to_value(toggle(view)),
        Request::Present { view, to } => to_value(present(view, to)),
        Request::OrderedSelection { selection, listed, drawn } => {
            to_value(json!({ "ordered": ordered_selection(&selection, &listed, &drawn) }))
        }
        Request::ActionTargets { selection, ordered, id } => {
            to_value(json!({ "targets": action_targets(&selection, &ordered, &id) }))
        }
        Request::LocksReorder { filtering, doc_drag, grouped } => {
            to_value(json!({ "locks": locks_reorder(filtering, doc_drag, grouped) }))
        }
        Request::SelectionReprojects(r) => {
            to_value(json!({ "reprojects": selection_reprojects(&r) }))
        }
        Request::ListsOnce { id, sections } => {
            to_value(json!({ "once": lists_once(&id, &sections) }))
        }
        Request::DropClosed { selection, active, closed, successor } => {
            to_value(drop_closed(&selection, active.as_ref(), &closed, successor.as_ref()))
        }
        Request::ExpandSections { listings, collapsed, collapsed_layout } => {
            to_value(expand_sections(&listings, &collapsed, &collapsed_layout))
        }
        Request::GroupFold { current, to } => to_value(json!({ "fold": group_fold(current, to) })),
        Request::TakeUserMove { mark, revision } => {
            let (taken, mark) = take_user_move(mark, revision);
            to_value(json!({ "taken": taken, "mark": mark }))
        }
        Request::ListMachines { machines, groups_by_computer, shows_local_machine } => {
            to_value(list_machines(&machines, groups_by_computer, shows_local_machine))
        }
        Request::RowLimit { groups_by_recents, limit, project_limit } => {
            to_value(json!({ "limit": row_limit(groups_by_recents, limit, project_limit) }))
        }
        Request::Clock { relative, now } => to_value(json!({ "now": clock(relative, now) })),
    };
    value.unwrap_or(serde_json::Value::Null)
}

#[cfg(test)]
#[path = "sidebar_model_tests.rs"]
mod tests;
