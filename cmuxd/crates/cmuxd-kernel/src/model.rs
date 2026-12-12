use crate::clock::IdGenerator;
use cmuxd_proto::{
    AgentKind, AgentSessionId, EventSeq, PaneId, ScreenId, SplitDirection, SplitPlacement, TabId,
    TabKind, TerminalId, WorkspaceId,
};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

/// Maximum closed tabs retained in the undo stack.
pub const MAX_CLOSED_TAB_UNDO: usize = 64;

/// Binary split-tree layout for panes within a screen.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum SplitNode {
    Leaf(PaneId),
    Split {
        #[serde(default)]
        id: u64,
        direction: SplitDirection,
        ratio_bps: u16,
        first: Box<SplitNode>,
        second: Box<SplitNode>,
    },
}

impl SplitNode {
    pub fn contains(&self, target: &PaneId) -> bool {
        match self {
            Self::Leaf(id) => id == target,
            Self::Split { first, second, .. } => first.contains(target) || second.contains(target),
        }
    }

    pub fn leaves(&self) -> Vec<PaneId> {
        let mut out = Vec::new();
        self.collect_leaves(&mut out);
        out
    }

    fn collect_leaves(&self, out: &mut Vec<PaneId>) {
        match self {
            Self::Leaf(id) => out.push(id.clone()),
            Self::Split { first, second, .. } => {
                first.collect_leaves(out);
                second.collect_leaves(out);
            }
        }
    }

    /// Returns true if a split node with persistent `target_id` exists in this subtree.
    pub fn contains_split(&self, target_id: u64) -> bool {
        match self {
            Self::Leaf(_) => false,
            Self::Split {
                id, first, second, ..
            } => {
                *id == target_id
                    || first.contains_split(target_id)
                    || second.contains_split(target_id)
            }
        }
    }

    /// Largest persistent split ID in this subtree (`0` if leaf-only or unassigned).
    pub fn max_split_id(&self) -> u64 {
        match self {
            Self::Leaf(_) => 0,
            Self::Split {
                id, first, second, ..
            } => (*id).max(first.max_split_id()).max(second.max_split_id()),
        }
    }

    /// Backfill missing (`id == 0`) split IDs after recovering a legacy snapshot.
    pub fn assign_missing_ids(&mut self, ids: &mut dyn IdGenerator) {
        if let Self::Split {
            id, first, second, ..
        } = self
        {
            if *id == 0 {
                *id = ids.next_split();
            }
            first.assign_missing_ids(ids);
            second.assign_missing_ids(ids);
        }
    }

    fn collect_split_ids(&self, out: &mut Vec<u64>) {
        if let Self::Split {
            id, first, second, ..
        } = self
        {
            out.push(*id);
            first.collect_split_ids(out);
            second.collect_split_ids(out);
        }
    }

    /// Update `ratio_bps` of the split node with persistent `target_id`.
    pub fn set_ratio_by_id(&mut self, target_id: u64, new_ratio_bps: u16) -> bool {
        match self {
            Self::Leaf(_) => false,
            Self::Split {
                id,
                ratio_bps,
                first,
                second,
                ..
            } => {
                if *id == target_id {
                    *ratio_bps = new_ratio_bps.clamp(1_000, 9_000);
                    true
                } else {
                    first.set_ratio_by_id(target_id, new_ratio_bps)
                        || second.set_ratio_by_id(target_id, new_ratio_bps)
                }
            }
        }
    }

    /// Replace leaf `target` with a split node, placing `new_pane` before or after `target`.
    pub fn split_leaf(
        &mut self,
        target: &PaneId,
        new_pane: PaneId,
        split_id: u64,
        direction: SplitDirection,
        placement: SplitPlacement,
        ratio_bps: u16,
    ) -> bool {
        match self {
            Self::Leaf(id) if id == target => {
                let existing = id.clone();
                let (first, second) = match placement {
                    SplitPlacement::Before => (Self::Leaf(new_pane), Self::Leaf(existing)),
                    SplitPlacement::After => (Self::Leaf(existing), Self::Leaf(new_pane)),
                };
                *self = Self::Split {
                    id: split_id.max(1),
                    direction,
                    ratio_bps: ratio_bps.clamp(1_000, 9_000),
                    first: Box::new(first),
                    second: Box::new(second),
                };
                true
            }
            Self::Leaf(_) => false,
            Self::Split { first, second, .. } => {
                first.split_leaf(
                    target,
                    new_pane.clone(),
                    split_id,
                    direction,
                    placement,
                    ratio_bps,
                ) || second.split_leaf(target, new_pane, split_id, direction, placement, ratio_bps)
            }
        }
    }

    /// Sibling pane that naturally absorbs focus when `target` is removed from the split tree.
    pub fn close_sibling(&self, target: &PaneId) -> Option<PaneId> {
        match self {
            Self::Leaf(_) => None,
            Self::Split { first, second, .. } => {
                if matches!(first.as_ref(), Self::Leaf(id) if id == target) {
                    second.leaves().into_iter().next()
                } else if matches!(second.as_ref(), Self::Leaf(id) if id == target) {
                    first.leaves().into_iter().last()
                } else if first.contains(target) {
                    first
                        .close_sibling(target)
                        .or_else(|| second.leaves().into_iter().next())
                } else if second.contains(target) {
                    second
                        .close_sibling(target)
                        .or_else(|| first.leaves().into_iter().last())
                } else {
                    None
                }
            }
        }
    }

    /// Remove leaf `target`, collapsing its parent split into its remaining sibling.
    /// Returns `Ok(None)` if `target` was the only leaf in the tree.
    pub fn remove_leaf(self, target: &PaneId) -> Result<Option<Self>, Self> {
        match self {
            Self::Leaf(ref id) if id == target => Ok(None),
            Self::Leaf(_) => Err(self),
            Self::Split {
                id,
                direction,
                ratio_bps,
                first,
                second,
            } => match first.remove_leaf(target) {
                Ok(None) => Ok(Some(*second)),
                Ok(Some(new_first)) => Ok(Some(Self::Split {
                    id,
                    direction,
                    ratio_bps,
                    first: Box::new(new_first),
                    second,
                })),
                Err(orig_first) => match second.remove_leaf(target) {
                    Ok(None) => Ok(Some(orig_first)),
                    Ok(Some(new_second)) => Ok(Some(Self::Split {
                        id,
                        direction,
                        ratio_bps,
                        first: Box::new(orig_first),
                        second: Box::new(new_second),
                    })),
                    Err(orig_second) => Err(Self::Split {
                        id,
                        direction,
                        ratio_bps,
                        first: Box::new(orig_first),
                        second: Box::new(orig_second),
                    }),
                },
            },
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Workspace {
    pub id: WorkspaceId,
    pub title: String,
    pub cwd: String,
    pub screen_order: Vec<ScreenId>,
    pub active_screen: ScreenId,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Screen {
    pub id: ScreenId,
    pub workspace_id: WorkspaceId,
    pub title: String,
    pub layout: SplitNode,
    pub active_pane: PaneId,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Pane {
    pub id: PaneId,
    pub workspace_id: WorkspaceId,
    pub screen_id: ScreenId,
    pub tab_order: Vec<TabId>,
    pub active_tab: Option<TabId>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Tab {
    pub id: TabId,
    pub workspace_id: WorkspaceId,
    pub pane_id: PaneId,
    pub kind: TabKind,
    pub title: String,
    pub terminal_id: Option<TerminalId>,
    pub agent_session_id: Option<AgentSessionId>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClosedTabRecord {
    pub tab: Tab,
    pub closed_at_ms: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TerminalMeta {
    pub id: TerminalId,
    pub tab_id: Option<TabId>,
    pub cwd: String,
    pub cols: u16,
    pub rows: u16,
    pub alive: bool,
    pub exit_code: Option<i32>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AgentMeta {
    pub id: AgentSessionId,
    pub kind: AgentKind,
    pub tab_id: Option<TabId>,
    pub title: String,
    pub cwd: String,
    pub status: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RoomState {
    pub room_id: String,
    pub workspace_id: WorkspaceId,
    pub members: Vec<String>,
}

/// Complete deterministic state owned by `cmuxd-kernel`.
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct KernelState {
    pub head_seq: EventSeq,
    pub workspace_order: Vec<WorkspaceId>,
    pub active_workspace: Option<WorkspaceId>,
    pub workspaces: BTreeMap<WorkspaceId, Workspace>,
    pub screens: BTreeMap<ScreenId, Screen>,
    pub panes: BTreeMap<PaneId, Pane>,
    pub tabs: BTreeMap<TabId, Tab>,
    pub terminals: BTreeMap<TerminalId, TerminalMeta>,
    pub agents: BTreeMap<AgentSessionId, AgentMeta>,
    pub closed_tabs: Vec<ClosedTabRecord>,
    pub rooms: BTreeMap<String, RoomState>,
}

impl KernelState {
    pub fn new() -> Self {
        Self::default()
    }

    /// Maximum persistent split ID across every screen in kernel state.
    pub fn max_split_id(&self) -> u64 {
        self.screens
            .values()
            .map(|s| s.layout.max_split_id())
            .max()
            .unwrap_or(0)
    }

    /// Assign persistent non-zero split IDs to any legacy (`id == 0`) split nodes.
    pub fn normalize_split_ids(&mut self, ids: &mut dyn IdGenerator) {
        for scr in self.screens.values_mut() {
            scr.layout.assign_missing_ids(ids);
        }
    }

    /// Locate the unique screen owning persistent split `split_id`.
    pub fn screen_for_split(&self, split_id: u64) -> Option<ScreenId> {
        if split_id == 0 {
            return None;
        }
        self.screens
            .values()
            .find(|scr| scr.layout.contains_split(split_id))
            .map(|scr| scr.id.clone())
    }

    /// Verify all structural and focus invariants across the state graph.
    pub fn check_invariants(&self) -> Result<(), String> {
        if self.workspace_order.len() != self.workspaces.len() {
            return Err("workspace_order length mismatch".into());
        }
        if let Some(active_ws) = &self.active_workspace {
            if !self.workspaces.contains_key(active_ws) {
                return Err(format!("active_workspace {active_ws} missing"));
            }
        } else if !self.workspaces.is_empty() {
            return Err("active_workspace is None while workspaces exist".into());
        }

        let mut seen_screens = BTreeSet::new();
        let mut seen_panes = BTreeSet::new();
        let mut seen_tabs = BTreeSet::new();
        let mut seen_splits = BTreeSet::new();

        for ws_id in &self.workspace_order {
            let ws = self
                .workspaces
                .get(ws_id)
                .ok_or_else(|| format!("workspace {ws_id} in order but missing"))?;
            if !ws.screen_order.contains(&ws.active_screen) {
                return Err(format!(
                    "workspace {ws_id} active_screen missing from order"
                ));
            }
            for scr_id in &ws.screen_order {
                if !seen_screens.insert(scr_id.clone()) {
                    return Err(format!("duplicate screen {scr_id}"));
                }
                let scr = self
                    .screens
                    .get(scr_id)
                    .ok_or_else(|| format!("screen {scr_id} missing"))?;
                if &scr.workspace_id != ws_id {
                    return Err(format!("screen {scr_id} workspace mismatch"));
                }
                let mut split_ids = Vec::new();
                scr.layout.collect_split_ids(&mut split_ids);
                for sid in split_ids {
                    if sid == 0 {
                        return Err(format!("screen {scr_id} has unassigned split_id 0"));
                    }
                    if !seen_splits.insert(sid) {
                        return Err(format!("duplicate split_id {sid} across layouts"));
                    }
                }
                let leaves = scr.layout.leaves();
                if leaves.is_empty() {
                    return Err(format!("screen {scr_id} has empty layout"));
                }
                if !leaves.contains(&scr.active_pane) {
                    return Err(format!("screen {scr_id} active_pane not in layout"));
                }
                for pane_id in leaves {
                    if !seen_panes.insert(pane_id.clone()) {
                        return Err(format!("duplicate pane {pane_id} across layouts"));
                    }
                    let pane = self
                        .panes
                        .get(&pane_id)
                        .ok_or_else(|| format!("layout leaf pane {pane_id} missing"))?;
                    if &pane.screen_id != scr_id || &pane.workspace_id != ws_id {
                        return Err(format!("pane {pane_id} parent mismatch"));
                    }
                    if let Some(active_tab) = &pane.active_tab {
                        if !pane.tab_order.contains(active_tab) {
                            return Err(format!("pane {pane_id} active_tab not in tab_order"));
                        }
                    } else if !pane.tab_order.is_empty() {
                        return Err(format!("pane {pane_id} active_tab None with tabs present"));
                    }
                    for tab_id in &pane.tab_order {
                        if !seen_tabs.insert(tab_id.clone()) {
                            return Err(format!("duplicate tab {tab_id}"));
                        }
                        let tab = self
                            .tabs
                            .get(tab_id)
                            .ok_or_else(|| format!("tab {tab_id} missing"))?;
                        if tab.pane_id != pane_id || &tab.workspace_id != ws_id {
                            return Err(format!("tab {tab_id} parent mismatch"));
                        }
                    }
                }
            }
        }

        if seen_screens.len() != self.screens.len() {
            return Err("orphan screen detected".into());
        }
        if seen_panes.len() != self.panes.len() {
            return Err("orphan pane detected".into());
        }
        if seen_tabs.len() != self.tabs.len() {
            return Err("orphan tab detected".into());
        }
        if self.closed_tabs.len() > MAX_CLOSED_TAB_UNDO {
            return Err("closed_tabs exceeded MAX_CLOSED_TAB_UNDO".into());
        }
        Ok(())
    }

    /// Refresh live terminal runtime fields (`cwd`, `cols`, `rows`, and hosting tab title)
    /// directly in kernel state before durable snapshot compaction.
    pub fn sync_terminal_runtime(
        &mut self,
        terminal_id: &TerminalId,
        cwd: Option<&str>,
        cols: u16,
        rows: u16,
        title: Option<&str>,
    ) {
        let Some(term) = self.terminals.get_mut(terminal_id) else {
            return;
        };
        if let Some(dir) = cwd.filter(|s| !s.is_empty()) {
            term.cwd = dir.to_string();
        }
        if cols > 0 {
            term.cols = cols;
        }
        if rows > 0 {
            term.rows = rows;
        }
        if let (Some(tab_id), Some(new_title)) =
            (term.tab_id.clone(), title.filter(|s| !s.trim().is_empty()))
            && let Some(tab) = self.tabs.get_mut(&tab_id)
        {
            tab.title = new_title.to_string();
        }
    }
}
