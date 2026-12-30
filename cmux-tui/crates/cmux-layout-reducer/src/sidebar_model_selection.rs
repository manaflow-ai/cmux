//! The sidebar model's selection gestures and list checks (`sidebar_model`, slice J), moved from
//! Swift (`CmuxNextSidebar/Model/SidebarModel+Selection.swift` and `SidebarModel.swift`): plain
//! click, Cmd-click, Shift-click and arrow keys over the visible rows, which sections a reveal
//! opens, whether a selection change re-projects the list, and whether a set of loose row edits
//! may be spliced into the drawn list.
//!
//! Each gesture reads the selection state and answers the state after it, plus the `.select`
//! intent it sends, if any. Swift keeps the intent plumbing: it assigns the answer, sends the
//! intent, and when `preserve` is set puts the answered selection back over the intent's singular
//! echo (the bridge's `.select` is singular; these gestures made an intentional multi-selection).

use crate::sidebar_model::{Id, ordered_selection};
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;

/// The model's selection state a gesture reads.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SelectionState {
    pub selection: BTreeSet<Id>,
    /// Where a Shift range starts (`selectionAnchor`).
    pub anchor: Option<Id>,
    /// A Shift range's moving end (`selectionExtent`).
    pub extent: Option<Id>,
    /// The workspace the window shows (`shownWorkspaceID`: the active one, or a selected pinned
    /// tile's).
    pub shown: Option<Id>,
    /// Rows still being made (a machine connecting): never selected or stepped onto.
    pub pending: BTreeSet<Id>,
}

/// A gesture's answer: the state after it, and the intent it sends.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Selected {
    pub selection: BTreeSet<Id>,
    pub anchor: Option<Id>,
    pub extent: Option<Id>,
    /// Set the active workspace to this before the intent (a Shift arrow step).
    pub set_active: Option<Id>,
    /// Send `.select` of this workspace.
    pub select: Option<Id>,
    /// After `.select`, put `selection` back if the intent left only the selected row.
    pub preserve: bool,
}

impl SelectionState {
    fn is_pending(&self, id: &Id) -> bool {
        self.pending.contains(id)
    }

    /// The row a Shift range starts from: the anchor while it is still selected (the App may have
    /// replaced the selection since), else the shown workspace (a pinned one too).
    fn range_anchor(&self) -> Option<Id> {
        self.anchor.clone().filter(|a| self.selection.contains(a)).or_else(|| self.shown.clone())
    }

    fn unchanged(&self) -> Selected {
        Selected {
            selection: self.selection.clone(),
            anchor: self.anchor.clone(),
            extent: self.extent.clone(),
            ..Selected::default()
        }
    }

    fn visible(&self, order: &[Id]) -> Vec<Id> {
        order.iter().filter(|id| !self.is_pending(id)).cloned().collect()
    }
}

/// The rows of `order` from `a` to `b` either way round; none when either is past its end.
fn range(order: &[Id], a: usize, b: usize) -> BTreeSet<Id> {
    order.get(a.min(b)..=a.max(b)).unwrap_or_default().iter().cloned().collect()
}

/// Plain click: select only `id` and show it. None for a row still being made.
pub fn click(state: &SelectionState, id: &Id) -> Option<Selected> {
    if state.is_pending(id) {
        return None;
    }
    Some(Selected {
        selection: BTreeSet::from([id.clone()]),
        anchor: Some(id.clone()),
        extent: None,
        set_active: None,
        select: Some(id.clone()),
        preserve: false,
    })
}

/// Cmd-click: toggle `id` in the selection without changing the shown workspace, unless it is the
/// only selected row (then nothing changes). Taking out the shown row shows the first one left, in
/// drawn order (`listed`: the selection in tree order; `drawn`: its pinned tiles in drawn order).
pub fn toggle_selection(
    state: &SelectionState,
    id: &Id,
    listed: &[Id],
    drawn: &[Id],
) -> Option<Selected> {
    if state.is_pending(id) {
        return None;
    }
    let mut out = state.unchanged();
    if state.selection.contains(id) {
        if state.selection.len() <= 1 {
            return None;
        }
        out.selection.remove(id);
        if state.shown.as_ref() == Some(id) {
            let listed: Vec<Id> = listed.iter().filter(|l| *l != id).cloned().collect();
            if let Some(next) = ordered_selection(&out.selection, &listed, drawn).into_iter().next()
            {
                out.select = Some(next);
                out.preserve = true;
            }
        }
    } else {
        out.selection.insert(id.clone());
        out.anchor = Some(id.clone());
    }
    out.extent = None;
    Some(out)
}

/// Shift-click: select the visible range from the anchor to `id`, across pinned and listed rows.
/// `adding` (Cmd-Shift-click) adds the range to the selection. With no anchor in the visible rows,
/// a plain click.
pub fn extend_selection(
    state: &SelectionState,
    id: &Id,
    visible_order: &[Id],
    adding: bool,
) -> Option<Selected> {
    if state.is_pending(id) {
        return None;
    }
    let order = state.visible(visible_order);
    let anchor = state.range_anchor();
    let at = |x: &Id| order.iter().position(|o| o == x);
    let (Some(anchor), Some(b)) = (anchor, at(id)) else { return click(state, id) };
    let Some(a) = at(&anchor) else { return click(state, id) };
    let span = range(&order, a, b);
    let mut out = state.unchanged();
    out.selection = if adding { state.selection.union(&span).cloned().collect() } else { span };
    out.anchor = Some(anchor);
    out.extent = Some(id.clone());
    Some(out)
}

/// Arrow keys over the visible rows, stepping over rows still being made. With Shift the selection
/// is the range from the anchor to the new row, so going back shrinks it. Clamped at an end on the
/// shown workspace, nothing moves (a plain step there settles the selection on it).
pub fn move_active(
    state: &SelectionState,
    delta: i64,
    extending: bool,
    visible_order: &[Id],
) -> Option<Selected> {
    let order = state.visible(visible_order);
    if order.is_empty() {
        return None;
    }
    let last = order.len().saturating_sub(1);
    // A Shift step continues from the range's moving end, which a Shift-click leaves off the shown row.
    let from = if extending {
        state.extent.clone().filter(|e| state.selection.contains(e)).or_else(|| state.shown.clone())
    } else {
        state.shown.clone()
    };
    let current = from.and_then(|f| order.iter().position(|o| *o == f));
    let next = match current {
        Some(c) => crate::num::clamp_i64_to_usize(
            i64::try_from(c).unwrap_or(i64::MAX).saturating_add(delta),
            last,
        ),
        None if delta > 0 => 0,
        None => last,
    };
    let id = order.get(next)?.clone();
    if current == Some(next) && state.shown.as_ref() == Some(&id) {
        if extending {
            return None;
        }
        return Some(Selected {
            selection: BTreeSet::from([id.clone()]),
            anchor: Some(id),
            ..Selected::default()
        });
    }
    if !extending {
        return click(state, &id);
    }
    let anchor = state.range_anchor().unwrap_or_else(|| id.clone());
    let a = order.iter().position(|o| *o == anchor).unwrap_or(next);
    Some(Selected {
        selection: range(&order, a, next),
        anchor: Some(anchor),
        extent: Some(id.clone()),
        set_active: Some(id.clone()),
        select: Some(id),
        preserve: true,
    })
}

/// One place a workspace is listed, as a reveal reads it.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Listing {
    /// The section that lists it.
    pub section: Id,
    /// That section is folded (this window's collapsed sections, or the section's own fold).
    pub section_collapsed: bool,
    /// The document section it is, when a custom one.
    pub layout_section: Option<Id>,
    /// That document section is folded in this window.
    pub layout_collapsed: bool,
}

/// The `expandSections` rule's answer: the sections to open.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Opened {
    pub sections: BTreeSet<Id>,
    pub layout_sections: BTreeSet<Id>,
}

/// The folded sections that hide a workspace, so the focused workspace has a row. A collapsed
/// group stays closed: it draws its active member as its one row.
pub fn expand_sections(listings: &[Listing]) -> Opened {
    let mut out = Opened::default();
    for l in listings {
        if l.section_collapsed {
            out.sections.insert(l.section.clone());
        }
        if let Some(layout) = &l.layout_section
            && l.layout_collapsed
        {
            out.layout_sections.insert(layout.clone());
        }
    }
    out
}

/// What `selectionReprojects` reads.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Reselect {
    /// The last projection showed the old selection only because it was selected.
    pub spared: bool,
    /// The newly selected workspace, when the item is one.
    pub workspace: Option<Id>,
    /// The settings hide that workspace by its own rule.
    pub hidden_by_rule: bool,
    /// The settings hide some section.
    pub hides_sections: bool,
    /// This window lists that workspace.
    pub listed: bool,
}

/// Whether selecting an item changes what the customization shows: the old selection was shown
/// only because it was selected, or the new one is a workspace the settings hide (its own rule, or
/// a hidden section's row, which this window does not list).
pub fn selection_reprojects(r: &Reselect) -> bool {
    if r.spared {
        return true;
    }
    if r.workspace.is_none() {
        return false;
    }
    r.hidden_by_rule || (r.hides_sections && !r.listed)
}

/// One node a loose edit takes out or adds.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct EditNode {
    /// Its workspace, when the node is a loose workspace row (not a group or an item).
    pub workspace: Option<Id>,
    /// How many places the stored list lists that workspace.
    pub listed: usize,
}

/// One changed section's loose edits.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SectionEdit {
    pub removed: Vec<EditNode>,
    pub inserted: Vec<EditNode>,
}

/// Whether the loose rows a set takes out and adds may be spliced into the drawn list: each taken
/// out is a workspace row listed once, taken out once; each added is a workspace row added once,
/// and new to the list unless the same set takes it out of its other place (a move).
pub fn splices_loose_edits(edits: &[SectionEdit]) -> bool {
    let mut gone: BTreeSet<&Id> = BTreeSet::new();
    let mut added: Vec<(&Id, usize)> = Vec::new();
    let mut added_ids: BTreeSet<&Id> = BTreeSet::new();
    for edit in edits {
        for node in &edit.removed {
            let Some(ws) = &node.workspace else { return false };
            if node.listed != 1 || !gone.insert(ws) {
                return false;
            }
        }
        for node in &edit.inserted {
            let Some(ws) = &node.workspace else { return false };
            if !added_ids.insert(ws) {
                return false;
            }
            added.push((ws, node.listed));
        }
    }
    added.iter().all(|(id, listed)| gone.contains(id) || *listed == 0)
}

#[cfg(test)]
#[path = "sidebar_model_selection_tests.rs"]
mod tests;
