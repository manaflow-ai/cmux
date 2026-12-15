//! What the focus state machine knows about the workspace a window shows:
//! panes in layout order, their tabs (strip order), the selected tab, and
//! the columns of every screen (plans/cmux-next/focus.md section 4).
//! The app builds it from the daemon mirror and the window's client-local
//! selection, and sends it only when it changed. A topology keeps pane and
//! tab indexes, so a lookup by id is O(1) (`Topology::index`).

use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet, HashMap};

/// The kind of a tab's content.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Kind {
    Terminal,
    Browser,
    /// An agent chat tab: the acpmux React pane's web view.
    Agent,
    /// An internal page tab (Settings, Debug Settings): a native view.
    Page,
    /// A conversation tab (Home): its message box is the primary input.
    Conversation,
    /// A tab kind the app shows no content for.
    Other,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Tab {
    pub id: String,
    /// Daemon surface id; none for session-local browser tabs.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub surface: Option<String>,
    pub kind: Kind,
    /// A terminal tab's host terminal id: the client mints it for a new
    /// terminal, so a creation's stand-in tab and the daemon's tab that
    /// replaces it name the same terminal (the input router's sink, see
    /// [`crate::input`]). None when the app does not know it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub terminal: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Pane {
    pub id: String,
    pub tabs: Vec<Tab>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub selected: Option<String>,
}

impl Pane {
    pub fn tab(&self, id: &str) -> Option<&Tab> {
        self.tabs.iter().find(|tab| tab.id == id)
    }

    pub fn selected_tab(&self) -> Option<&Tab> {
        self.selected.as_deref().and_then(|id| self.tab(id))
    }
}

/// One column of a screen: its stable id (the layout column id; a split
/// screen's one column uses the screen id) and its pane ids in layout order.
#[derive(Clone, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Column {
    pub id: String,
    pub panes: Vec<String>,
    /// Pane id -> the first pane of the subtree that takes its space when it
    /// closes (cmux classic's Bonsplit `closePaneRecursively` focus target),
    /// from the column's split tree. A pane without one (the column's only
    /// pane) is absent. The close rule falls back to it when no surviving
    /// pane is in the focus history (issue 38194).
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub siblings: BTreeMap<String, String>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(from = "TopologyWire")]
pub struct Topology {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace: Option<String>,
    #[serde(default)]
    pub panes: Vec<Pane>,
    /// Every screen's columns in visual order (left docked, strip, right
    /// docked; a split screen is one column). Empty means one screen with
    /// one column holding `panes` in order.
    #[serde(default)]
    pub screens: Vec<Vec<Column>>,
    /// Pane id -> index in `panes`; tab id -> (pane index, tab index).
    /// Derived from `panes` by `index`; not part of the value. Build a
    /// topology with `new` (or decode it); after any direct edit of `panes`
    /// other than a selection, call `index`.
    #[serde(skip)]
    panes_by_id: HashMap<String, usize>,
    #[serde(skip)]
    tabs_by_id: HashMap<String, (usize, usize)>,
    /// True once `index()` has populated `panes_by_id` and `tabs_by_id`.
    #[serde(skip)]
    indexed: bool,
}

/// The decoded shape; `From` builds the indexes.
#[derive(Deserialize)]
struct TopologyWire {
    #[serde(default)]
    workspace: Option<String>,
    #[serde(default)]
    panes: Vec<Pane>,
    #[serde(default)]
    screens: Vec<Vec<Column>>,
}

impl From<TopologyWire> for Topology {
    fn from(wire: TopologyWire) -> Topology {
        Topology::new(wire.workspace, wire.panes, wire.screens)
    }
}

impl PartialEq for Topology {
    fn eq(&self, other: &Self) -> bool {
        self.workspace == other.workspace
            && self.panes == other.panes
            && self.screens == other.screens
    }
}

impl Eq for Topology {}

impl Topology {
    pub fn new(workspace: Option<String>, panes: Vec<Pane>, screens: Vec<Vec<Column>>) -> Topology {
        let mut topology = Self::from_parts_unindexed(workspace, panes, screens);
        topology.index();
        topology
    }

    /// Builds a topology without allocating its id lookup maps yet. Callers
    /// that pass it straight to `set_topology` avoid indexing when the state is
    /// already settled on an equal topology; `apply_topology` calls
    /// `ensure_indexed()` before storing it.
    pub fn from_parts_unindexed(
        workspace: Option<String>,
        panes: Vec<Pane>,
        screens: Vec<Vec<Column>>,
    ) -> Topology {
        Topology {
            workspace,
            panes,
            screens,
            panes_by_id: HashMap::new(),
            tabs_by_id: HashMap::new(),
            indexed: false,
        }
    }

    /// Populates `panes_by_id` and `tabs_by_id` if this topology was created
    /// unindexed.
    pub fn ensure_indexed(&mut self) {
        if !self.indexed {
            self.index();
        }
    }

    /// Rebuilds the id indexes from `panes` (after a decode). The first pane
    /// or tab with an id wins, as the linear lookups did.
    pub fn index(&mut self) {
        self.panes_by_id.clear();
        self.tabs_by_id.clear();
        let total_tabs: usize = self.panes.iter().map(|pane| pane.tabs.len()).sum();
        self.panes_by_id.reserve(self.panes.len());
        self.tabs_by_id.reserve(total_tabs);
        for (p, pane) in self.panes.iter().enumerate() {
            self.panes_by_id.entry(pane.id.clone()).or_insert(p);
            for (t, tab) in pane.tabs.iter().enumerate() {
                self.tabs_by_id.entry(tab.id.clone()).or_insert((p, t));
            }
        }
        self.indexed = true;
    }

    /// The columns of the screen that holds `pane`.
    pub fn columns_containing(&self, pane: &str) -> Option<Vec<Column>> {
        if self.screens.is_empty() {
            return self.contains_pane(pane).then(|| {
                vec![Column {
                    id: String::new(),
                    panes: self.panes.iter().map(|p| p.id.clone()).collect(),
                    ..Column::default()
                }]
            });
        }
        self.screens
            .iter()
            .find(|screen| screen.iter().any(|column| column.panes.iter().any(|p| p == pane)))
            .cloned()
    }

    /// Column id -> panes, over every screen (the first column with an id wins).
    pub fn columns_by_id(&self) -> HashMap<String, Vec<String>> {
        if self.screens.is_empty() {
            return HashMap::from([(
                String::new(),
                self.panes.iter().map(|p| p.id.clone()).collect(),
            )]);
        }
        let mut map = HashMap::new();
        for column in self.screens.iter().flatten() {
            map.entry(column.id.clone()).or_insert_with(|| column.panes.clone());
        }
        map
    }

    pub fn pane(&self, id: &str) -> Option<&Pane> {
        self.panes_by_id.get(id).and_then(|&index| self.panes.get(index))
    }

    pub fn contains_pane(&self, id: &str) -> bool {
        self.panes_by_id.contains_key(id)
    }

    pub fn contains_tab(&self, id: &str) -> bool {
        self.tabs_by_id.contains_key(id)
    }

    /// Pane and tab holding the tab with this id.
    pub fn location_of_tab(&self, id: &str) -> Option<(String, String)> {
        self.tabs_by_id
            .get(id)
            .and_then(|&(pane, _)| self.panes.get(pane))
            .map(|p| (p.id.clone(), id.to_owned()))
    }

    /// Pane and tab showing this daemon surface.
    pub fn location_of_surface(&self, surface: &str) -> Option<(String, String)> {
        self.panes.iter().find_map(|pane| {
            pane.tabs
                .iter()
                .find(|tab| tab.surface.as_deref() == Some(surface))
                .map(|tab| (pane.id.clone(), tab.id.clone()))
        })
    }

    pub fn all_tab_ids(&self) -> BTreeSet<String> {
        self.panes.iter().flat_map(|pane| pane.tabs.iter().map(|tab| tab.id.clone())).collect()
    }

    /// O(1) lookup of `tab` inside `pane` via a single `tabs_by_id` probe,
    /// falling back to a pane-local scan only when duplicate tab ids exist across panes.
    pub fn tab_in_pane(&self, pane: &str, tab: &str) -> Option<&Tab> {
        let &(tab_pane, tab_idx) = self.tabs_by_id.get(tab)?;
        if let Some(model) = self.panes.get(tab_pane)
            && model.id == pane
        {
            return model.tabs.get(tab_idx);
        }
        let &pane_idx = self.panes_by_id.get(pane)?;
        self.panes.get(pane_idx)?.tab(tab)
    }

    /// O(1) lookup of `pane`'s currently selected tab via the topology indexes.
    pub fn selected_tab_of(&self, pane: &str) -> Option<&Tab> {
        let &pane_idx = self.panes_by_id.get(pane)?;
        self.selected_tab_at(pane_idx)
    }

    /// Resolves `pane` and its currently selected tab in a single `panes_by_id` lookup.
    pub(crate) fn pane_and_selected_tab(&self, pane: &str) -> Option<Option<&Tab>> {
        let &pane_idx = self.panes_by_id.get(pane)?;
        Some(self.selected_tab_at(pane_idx))
    }

    fn selected_tab_at(&self, pane_idx: usize) -> Option<&Tab> {
        let model = self.panes.get(pane_idx)?;
        let selected = model.selected.as_deref()?;
        if model.tabs.len() <= 8 {
            return model.tab(selected);
        }
        let &(tab_pane, tab_idx) = self.tabs_by_id.get(selected)?;
        if tab_pane == pane_idx { model.tabs.get(tab_idx) } else { model.tab(selected) }
    }

    /// Selects `tab` in `pane` in this copy (the applier makes it real).
    pub fn select(&mut self, tab: &str, pane: &str) {
        if let Some(&index) = self.panes_by_id.get(pane)
            && let Some(model) = self.panes.get_mut(index)
        {
            match &mut model.selected {
                Some(selected) => tab.clone_into(selected),
                slot => *slot = Some(tab.to_owned()),
            }
        }
    }

    pub(crate) fn selected_of(&self, pane: &str) -> Option<&str> {
        self.pane(pane).and_then(|p| p.selected.as_deref())
    }

    pub(crate) fn selected_kind(&self, pane: Option<&str>) -> Option<Kind> {
        pane.and_then(|p| self.selected_tab_of(p)).map(|tab| tab.kind)
    }
}

#[cfg(test)]
mod indexed_lookup_tests {
    use super::*;
    use crate::{
        event::{FocusEvent, Source},
        reducer::{reduce, set_topology},
        state::FocusState,
    };

    fn make_tab(id: &str, kind: Kind) -> Tab {
        Tab { id: id.to_owned(), surface: None, kind, terminal: None }
    }

    #[test]
    fn tab_in_pane_and_selected_tab_of_match_linear_including_duplicate_tab_ids() {
        let topology = Topology::new(
            Some("ws-1".into()),
            vec![
                Pane {
                    id: "p1".into(),
                    tabs: vec![make_tab("shared", Kind::Terminal), make_tab("t1", Kind::Browser)],
                    selected: Some("t1".into()),
                },
                Pane {
                    id: "p2".into(),
                    tabs: vec![make_tab("t2", Kind::Agent), make_tab("shared", Kind::Page)],
                    selected: Some("shared".into()),
                },
            ],
            vec![],
        );

        assert_eq!(topology.tab_in_pane("p1", "t1").map(|t| t.kind), Some(Kind::Browser));
        assert_eq!(topology.tab_in_pane("p1", "shared").map(|t| t.kind), Some(Kind::Terminal));
        assert_eq!(topology.tab_in_pane("p2", "shared").map(|t| t.kind), Some(Kind::Page));
        assert_eq!(topology.tab_in_pane("p1", "t2"), None);
        assert_eq!(topology.tab_in_pane("missing", "t1"), None);
        assert_eq!(topology.tab_in_pane("p1", "missing"), None);

        assert_eq!(topology.selected_tab_of("p1").map(|t| t.kind), Some(Kind::Browser));
        assert_eq!(topology.selected_tab_of("p2").map(|t| t.kind), Some(Kind::Page));
        assert_eq!(topology.selected_tab_of("missing"), None);
    }

    #[test]
    fn unindexed_topology_skips_indexing_when_settled_and_indexes_when_applied() {
        let panes = vec![Pane {
            id: "p1".into(),
            tabs: vec![make_tab("t1", Kind::Terminal), make_tab("t2", Kind::Browser)],
            selected: Some("t1".into()),
        }];
        let mut state = FocusState::default();
        let mut effects = Vec::new();

        // First apply: unindexed topology changes state and gets indexed automatically.
        let first = Topology::from_parts_unindexed(Some("ws-1".into()), panes.clone(), vec![]);
        assert!(!first.indexed);
        assert!(set_topology(&mut state, first, &mut effects));
        assert!(state.topology.indexed);
        assert_eq!(state.topology.selected_tab_of("p1").map(|t| t.id.as_str()), Some("t1"));

        // Second apply with equal unindexed topology: settled fast-path returns false cleanly.
        let repeat = Topology::from_parts_unindexed(Some("ws-1".into()), panes, vec![]);
        assert!(!set_topology(&mut state, repeat, &mut effects));
        assert!(effects.is_empty());

        // Subsequent tab switch uses O(1) indexed lookup and updates selection in place.
        assert!(reduce(
            &mut state,
            &FocusEvent::SelectTab {
                pane: "p1".into(),
                tab: "t2".into(),
                workspace: None,
                source: Source::Keyboard,
            },
            &mut effects,
        ));
        assert_eq!(state.topology.selected_tab_of("p1").map(|t| t.id.as_str()), Some("t2"));
        assert_eq!(state.derived.resolved.tab(), Some("t2"));
    }
}
