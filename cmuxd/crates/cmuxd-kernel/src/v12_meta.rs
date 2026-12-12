//! Pure v12 compatibility metadata storage (`V12MetaData`) and `KernelState` numeric-handle
//! lookup queries (eliminating duplicate handle scans across `cmuxd/src/compat_v12/`).

use crate::dock_wire::numeric_handle;
use crate::model::{KernelState, Tab};
use crate::v12_store::{
    PersistedColumnDock, ProjectionKey, StoredProjection, V12PersistedMeta, load_projections,
    load_v12_meta, save_projections, save_v12_meta,
};
use cmuxd_proto::{PaneId, ScreenId, TabId, TerminalId, WorkspaceId};
use serde_json::Value;
use std::collections::HashMap;
use std::path::PathBuf;

/// Pure serializable/in-memory metadata tracked alongside `KernelState` for v12 compatibility.
#[derive(Debug, Default)]
pub struct V12MetaData {
    /// Tab numeric handle -> extra conversation ref (`agent_session`, `page`, or `conversation`).
    pub conversation_refs: HashMap<u64, Value>,
    /// Tab numeric handle -> optional client-requested 32-hex terminal id override.
    pub terminal_wire_ids: HashMap<TerminalId, String>,
    /// Reverse lookup: wire 32-hex terminal id or `term_<n>` -> `TerminalId`.
    pub wire_to_terminal: HashMap<String, TerminalId>,
    /// Client-requested workspace key overrides (`ws-1` -> lowercase UUID).
    pub workspace_keys: HashMap<String, String>,
    /// Durable frontend projections (`get-frontend-projection` / `put-frontend-projection`).
    pub projections: HashMap<ProjectionKey, StoredProjection>,
    /// Most recently observed valid terminal working directory (remembered across relaunches).
    pub last_working_dir: Option<String>,
    /// Store's home workspace ID (`workspace-kind-v1`, created by `workspace.ensure_home`).
    pub home_workspace_id: Option<String>,
    /// Per-screen viewport dock column definitions (`dock-columns-v1`, `pinned-dock-v1`).
    pub screen_docks: HashMap<String, Vec<PersistedColumnDock>>,
    /// Idempotency ledger `(origin|mutation_id) -> surface handle` for `new-conversation-tab`.
    pub conversation_tab_keys: HashMap<String, u64>,
    /// Optional state directory for persisting metadata and projections across restarts.
    pub state_dir: Option<PathBuf>,
}

impl V12MetaData {
    pub fn load(state_dir: Option<PathBuf>) -> Self {
        let projections = load_projections(state_dir.as_deref());
        let persisted = load_v12_meta(state_dir.as_deref());
        let conversation_refs: HashMap<u64, Value> =
            persisted.conversation_refs.into_iter().collect();
        let workspace_keys: HashMap<String, String> =
            persisted.workspace_keys.into_iter().collect();
        let mut terminal_wire_ids = HashMap::with_capacity(persisted.terminal_wire_ids.len());
        let mut wire_to_terminal = HashMap::with_capacity(persisted.terminal_wire_ids.len());
        for (raw_tid, wire) in persisted.terminal_wire_ids {
            let tid = TerminalId::new(raw_tid);
            wire_to_terminal.insert(wire.clone(), tid.clone());
            terminal_wire_ids.insert(tid, wire);
        }
        let screen_docks: HashMap<String, Vec<PersistedColumnDock>> =
            persisted.screen_docks.into_iter().collect();
        let conversation_tab_keys: HashMap<String, u64> =
            persisted.conversation_tab_keys.into_iter().collect();
        Self {
            conversation_refs,
            terminal_wire_ids,
            wire_to_terminal,
            workspace_keys,
            projections,
            last_working_dir: persisted.last_working_dir,
            home_workspace_id: persisted.home_workspace_id,
            screen_docks,
            conversation_tab_keys,
            state_dir,
        }
    }

    pub fn persist_meta(&self) {
        let snap = V12PersistedMeta {
            conversation_refs: self
                .conversation_refs
                .iter()
                .map(|(&k, v)| (k, v.clone()))
                .collect(),
            terminal_wire_ids: self
                .terminal_wire_ids
                .iter()
                .map(|(k, v)| (k.as_str().to_string(), v.clone()))
                .collect(),
            workspace_keys: self
                .workspace_keys
                .iter()
                .map(|(k, v)| (k.clone(), v.clone()))
                .collect(),
            last_working_dir: self.last_working_dir.clone(),
            home_workspace_id: self.home_workspace_id.clone(),
            screen_docks: self
                .screen_docks
                .iter()
                .map(|(k, v)| (k.clone(), v.clone()))
                .collect(),
            conversation_tab_keys: self
                .conversation_tab_keys
                .iter()
                .map(|(k, &v)| (k.clone(), v))
                .collect(),
        };
        save_v12_meta(self.state_dir.as_deref(), &snap);
    }

    pub fn flush_all(&self) {
        self.persist_meta();
        save_projections(self.state_dir.as_deref(), &self.projections);
    }

    pub fn prune_terminal(&mut self, tid: &TerminalId) {
        if let Some(wire) = self.terminal_wire_ids.remove(tid) {
            self.wire_to_terminal.remove(&wire);
        }
    }

    pub fn resolve_terminal(&self, raw: &str) -> Option<TerminalId> {
        if let Some(tid) = self.wire_to_terminal.get(raw) {
            return Some(tid.clone());
        }
        let stripped = raw.strip_prefix("term_").unwrap_or(raw);
        if let Some(tid) = self.wire_to_terminal.get(stripped) {
            return Some(tid.clone());
        }
        if raw.starts_with("term-") {
            return Some(TerminalId::new(raw));
        }
        if let Some(rest) = raw.strip_prefix("term_")
            && rest.chars().all(|c| c.is_ascii_digit())
            && !rest.is_empty()
        {
            return Some(TerminalId::new(format!("term-{rest}")));
        }
        if stripped.len() == 32
            && stripped.bytes().all(|b| b.is_ascii_hexdigit())
            && let Ok(v) = u128::from_str_radix(stripped, 16)
            && v > 0
            && v <= u128::from(u64::MAX)
        {
            return Some(TerminalId::from_counter(v as u64));
        }
        None
    }

    /// Deterministic canonical lowercase UUID for a workspace handle.
    pub fn workspace_uuid(&self, ws_id: &str) -> String {
        if let Some(existing) = self.workspace_keys.get(ws_id) {
            return existing.clone();
        }
        let h = numeric_handle(ws_id);
        format!("00000000-0000-4000-8000-{h:012x}")
    }

    /// Deterministic 32-hex canonical terminal wire ID.
    pub fn terminal_wire_id(&self, tid: &TerminalId) -> String {
        if let Some(existing) = self.terminal_wire_ids.get(tid) {
            return existing.clone();
        }
        let h = numeric_handle(tid.as_str());
        format!("{h:032x}")
    }
}

/// Screen resource lookup result `(screen_id, numeric_handle, ordered leaf panes)`.
pub type ScreenLeaves = (String, u64, Vec<(String, u64)>);

impl KernelState {
    pub fn find_workspace_by_handle(&self, h: u64) -> Option<WorkspaceId> {
        self.workspaces
            .keys()
            .find(|id| numeric_handle(id.as_str()) == h)
            .cloned()
    }

    pub fn resolve_workspace_anchor(
        &self,
        meta: &V12MetaData,
        val: Option<&Value>,
    ) -> Option<WorkspaceId> {
        let v = val?;
        if let Some(h) = v.as_u64() {
            return self.find_workspace_by_handle(h);
        }
        if let Some(key) = v.as_str() {
            return self
                .workspaces
                .keys()
                .find(|id| meta.workspace_uuid(id.as_str()) == key || id.as_str() == key)
                .cloned();
        }
        None
    }

    pub fn collect_tab_terms_and_handles(
        &self,
        pred: impl Fn(&Tab) -> bool,
    ) -> (Vec<TerminalId>, Vec<u64>) {
        let mut terms = Vec::new();
        let mut handles = Vec::new();
        for tab in self.tabs.values().filter(|t| pred(t)) {
            if let Some(ref tid) = tab.terminal_id {
                terms.push(tid.clone());
            }
            handles.push(numeric_handle(tab.id.as_str()));
        }
        (terms, handles)
    }

    pub fn tabs_and_panes_for_terminal(&self, tid: &TerminalId) -> (Vec<TabId>, Vec<PaneId>) {
        let mut tabs = Vec::new();
        let mut panes = Vec::new();
        for tab in self
            .tabs
            .values()
            .filter(|t| t.terminal_id.as_ref() == Some(tid))
        {
            tabs.push(tab.id.clone());
            panes.push(tab.pane_id.clone());
        }
        (tabs, panes)
    }

    pub fn find_screen_by_handle(&self, h: u64) -> Option<ScreenId> {
        self.screens
            .keys()
            .find(|id| numeric_handle(id.as_str()) == h)
            .cloned()
    }

    pub fn find_pane_by_handle(&self, h: u64) -> Option<PaneId> {
        self.panes
            .keys()
            .find(|id| numeric_handle(id.as_str()) == h)
            .cloned()
    }

    pub fn find_tab_by_handle(&self, h: u64) -> Option<TabId> {
        self.tabs
            .keys()
            .find(|id| numeric_handle(id.as_str()) == h)
            .cloned()
    }

    pub fn find_terminal_for_surface(&self, surf_h: u64) -> Option<TerminalId> {
        self.tabs
            .values()
            .find(|t| numeric_handle(t.id.as_str()) == surf_h)
            .and_then(|t| t.terminal_id.clone())
    }

    pub fn find_surface_for_terminal(&self, tid: &TerminalId) -> Option<u64> {
        self.tabs
            .values()
            .find(|t| t.terminal_id.as_ref() == Some(tid))
            .map(|t| numeric_handle(t.id.as_str()))
    }

    pub fn find_screen_leaves_by_resource(&self, raw: &str) -> Option<ScreenLeaves> {
        let target_h = raw
            .strip_prefix("screen_")
            .unwrap_or(raw)
            .parse::<u64>()
            .ok()?;
        let scr_id = self.find_screen_by_handle(target_h)?;
        let scr = self.screens.get(&scr_id)?;
        let leaves = scr
            .layout
            .leaves()
            .into_iter()
            .map(|p| {
                let ph = numeric_handle(p.as_str());
                (p.as_str().to_string(), ph)
            })
            .collect();
        Some((scr.id.as_str().to_string(), target_h, leaves))
    }

    /// Ordered terminal candidates for Ghostty working-directory inheritance.
    pub fn cwd_candidate_terminals(&self, pane_id: Option<&PaneId>) -> Vec<TerminalId> {
        let ws_id = pane_id
            .and_then(|p| self.panes.get(p))
            .map(|p| p.workspace_id.clone())
            .or_else(|| self.active_workspace.clone());
        let mut pane_order: Vec<PaneId> = Vec::new();
        if let Some(pid) = pane_id {
            pane_order.push(pid.clone());
        }
        if let Some(ws) = ws_id.as_ref().and_then(|id| self.workspaces.get(id))
            && let Some(scr) = self.screens.get(&ws.active_screen)
        {
            if !pane_order.contains(&scr.active_pane) {
                pane_order.push(scr.active_pane.clone());
            }
            for leaf in scr.layout.leaves() {
                if !pane_order.contains(&leaf) {
                    pane_order.push(leaf);
                }
            }
        }
        let mut tids = Vec::new();
        for pid in pane_order {
            let Some(pane) = self.panes.get(&pid) else {
                continue;
            };
            if let Some(ref active_tab) = pane.active_tab
                && let Some(tid) = self
                    .tabs
                    .get(active_tab)
                    .and_then(|t| t.terminal_id.clone())
                && !tids.contains(&tid)
            {
                tids.push(tid);
            }
            for tab_id in &pane.tab_order {
                if let Some(tid) = self.tabs.get(tab_id).and_then(|t| t.terminal_id.clone())
                    && !tids.contains(&tid)
                {
                    tids.push(tid);
                }
            }
        }
        tids
    }
}
