//! One window's sidebar model rules (`sidebar_model`), moved from Swift
//! (`CmuxNextSidebar/Model/SidebarModel.swift`): the decisions the `@Observable` model makes,
//! without its observation, caches or callbacks, which stay in Swift.
//!
//! Each request names one rule (`rule`):
//!
//! - `toggle`: Toggle Sidebar's next state (the rail opens and closes its full sidebar; otherwise
//!   shown and hidden swap, and a shown sidebar never floats).
//! - `orderedSelection`: the selection in drawn order, pinned tiles first (#27701).
//! - `dropClosed`: the selection and shown workspace after a close.
//! - `listMachines`: the machine marks, cloud machines and status labels the list draws.
//! - `click`, `toggleSelection`, `extendSelection`, `moveActive`: the selection gestures
//!   (`sidebar_model_selection`); `actionTargets`: the rows a row action acts on.
//! - `expandSections`, `selectionReprojects`, `looseEdits`: a reveal's sections, whether a
//!   selection change re-projects, whether loose row edits splice in place.
//!
//! Localized text stays in Swift. The width and inset reads, read on every layout pass, and the
//! one-line checks stay Swift too: a JSON call costs more than they do.

use crate::sidebar_model_selection::{
    Listing, Reselect, SectionEdit, SelectionState, click, expand_sections, extend_selection,
    move_active, selection_reprojects, splices_loose_edits, toggle_selection,
};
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

/// A presentation change's answer: the new view and whether the presentation changed.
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
    /// `marked` as indices into the request's machines: each id's first entry that passes the
    /// filter (the app's `uniquingKeysWith: { first, _ in first }` over the filtered list).
    pub marked_at: Vec<usize>,
    /// Every entry whose status a row shows, in list order; the app labels each in turn, so the
    /// last entry of an id listed twice names its status (the app's dictionary writes).
    pub status_labels_at: Vec<usize>,
}

/// The machine options of the list layout, from the sections' machines in order.
pub fn list_machines(listed: &[Machine], groups_by_computer: bool, shows_local: bool) -> Machines {
    let mut out = Machines {
        cloud: listed.iter().filter(|m| m.kind == "cloud").map(|m| m.id.clone()).collect(),
        ..Machines::default()
    };
    if !groups_by_computer {
        for (at, m) in listed.iter().enumerate() {
            if m.kind != "local" && !m.holds_status_label && m.attention {
                out.status_labels_at.push(at);
                if !out.status_labels.contains(&m.id) {
                    out.status_labels.push(m.id.clone());
                }
            }
        }
    }
    let distinct: BTreeSet<&Id> = listed.iter().map(|m| &m.id).collect();
    if distinct.len() > 1 {
        // Filtered first, then each id's first entry: an id listed as this Mac and again as
        // another kind keeps the other entry when this Mac draws no mark.
        let mut seen = BTreeSet::new();
        for (at, m) in listed.iter().enumerate() {
            if (m.kind != "local" || shows_local) && seen.insert(&m.id) {
                out.marked.push(m.id.clone());
                out.marked_at.push(at);
            }
        }
    }
    out
}

/// `listMachines` in a Space whose default computer is `default`
/// (plans/cmux-next/remote-spaces-DESIGN.md D8, S19): a row's mark says the row is not on that
/// computer, so every other listed machine is marked (this Mac too, also when it is the only one
/// listed) and the default's rows carry none. Without a default (a Space on this Mac),
/// [`list_machines`] as is.
pub fn list_machines_in_space(
    listed: &[Machine],
    groups_by_computer: bool,
    shows_local: bool,
    default: Option<&Id>,
) -> Machines {
    let mut out = list_machines(listed, groups_by_computer, shows_local);
    let Some(default) = default else { return out };
    out.marked.clear();
    out.marked_at.clear();
    let mut seen = BTreeSet::new();
    for (at, m) in listed.iter().enumerate() {
        if &m.id != default && seen.insert(&m.id) {
            out.marked.push(m.id.clone());
            out.marked_at.push(at);
        }
    }
    out
}

/// One `sidebar_model` request.
#[derive(Clone, Debug, Deserialize)]
#[serde(tag = "rule", rename_all = "camelCase")]
pub enum Request {
    Toggle {
        #[serde(default)]
        view: View,
    },
    #[serde(rename_all = "camelCase")]
    OrderedSelection {
        selection: BTreeSet<Id>,
        #[serde(default)]
        listed: Vec<Id>,
        #[serde(default)]
        drawn: Vec<Id>,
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
    ListMachines {
        machines: Vec<Machine>,
        #[serde(default)]
        groups_by_computer: bool,
        #[serde(default)]
        shows_local_machine: bool,
        /// The active Space's computer when it is not this Mac (`list_machines_in_space`).
        #[serde(default)]
        default_machine: Option<Id>,
    },
    Click {
        #[serde(default)]
        state: SelectionState,
        id: Id,
    },
    ToggleSelection {
        #[serde(default)]
        state: SelectionState,
        id: Id,
        #[serde(default)]
        listed: Vec<Id>,
        #[serde(default)]
        drawn: Vec<Id>,
    },
    #[serde(rename_all = "camelCase")]
    ExtendSelection {
        #[serde(default)]
        state: SelectionState,
        id: Id,
        #[serde(default)]
        visible_order: Vec<Id>,
        #[serde(default)]
        adding: bool,
    },
    #[serde(rename_all = "camelCase")]
    MoveActive {
        #[serde(default)]
        state: SelectionState,
        delta: i64,
        #[serde(default)]
        extending: bool,
        #[serde(default)]
        visible_order: Vec<Id>,
    },
    ActionTargets {
        #[serde(default)]
        selection: BTreeSet<Id>,
        id: Id,
        #[serde(default)]
        listed: Vec<Id>,
        #[serde(default)]
        drawn: Vec<Id>,
    },
    ExpandSections {
        #[serde(default)]
        listings: Vec<Listing>,
    },
    SelectionReprojects(Reselect),
    LooseEdits {
        #[serde(default)]
        edits: Vec<SectionEdit>,
    },
}

/// The rows a context-menu action on `id` acts on: the whole selection in drawn order when `id`
/// is one of several selected rows, else `id` alone.
pub fn action_targets(selection: &BTreeSet<Id>, id: &Id, listed: &[Id], drawn: &[Id]) -> Vec<Id> {
    if selection.len() > 1 && selection.contains(id) {
        ordered_selection(selection, listed, drawn)
    } else {
        vec![id.clone()]
    }
}

/// The answer to one `sidebar_model` request.
pub fn respond(request: Request) -> serde_json::Value {
    use serde_json::{json, to_value};
    let value = match request {
        Request::Toggle { view } => to_value(toggle(view)),
        Request::OrderedSelection { selection, listed, drawn } => {
            to_value(json!({ "ordered": ordered_selection(&selection, &listed, &drawn) }))
        }
        Request::DropClosed { selection, active, closed, successor } => {
            to_value(drop_closed(&selection, active.as_ref(), &closed, successor.as_ref()))
        }
        Request::ListMachines {
            machines,
            groups_by_computer,
            shows_local_machine,
            default_machine,
        } => to_value(list_machines_in_space(
            &machines,
            groups_by_computer,
            shows_local_machine,
            default_machine.as_ref(),
        )),
        Request::Click { state, id } => to_value(click(&state, &id)),
        Request::ToggleSelection { state, id, listed, drawn } => {
            to_value(toggle_selection(&state, &id, &listed, &drawn))
        }
        Request::ExtendSelection { state, id, visible_order, adding } => {
            to_value(extend_selection(&state, &id, &visible_order, adding))
        }
        Request::MoveActive { state, delta, extending, visible_order } => {
            to_value(move_active(&state, delta, extending, &visible_order))
        }
        Request::ActionTargets { selection, id, listed, drawn } => {
            to_value(json!({ "targets": action_targets(&selection, &id, &listed, &drawn) }))
        }
        Request::ExpandSections { listings } => to_value(expand_sections(&listings)),
        Request::SelectionReprojects(r) => {
            to_value(json!({ "reprojects": selection_reprojects(&r) }))
        }
        Request::LooseEdits { edits } => {
            to_value(json!({ "splices": splices_loose_edits(&edits) }))
        }
    };
    value.unwrap_or(serde_json::Value::Null)
}

#[cfg(test)]
#[path = "sidebar_model_tests.rs"]
mod tests;
