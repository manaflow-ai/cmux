//! Projections from `cmuxd-kernel` + `cmuxd-term` + `cmuxd-agent` into `CmuxNextDaemon` v12 wire JSON.

use crate::compat_v12::projections::{ProjectionKey, StoredProjection, load_projections};
use crate::runtime::DaemonRuntime;
use cmuxd_kernel::{
    KernelState, PersistedColumnDock, Tab, build_screen_columns_json, serialize_layout,
};
pub use cmuxd_kernel::{V12_CAPABILITIES, numeric_handle};
use cmuxd_proto::{TabKind, TerminalId};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Mutex;
use tokio::sync::broadcast;

/// Metadata for v12 conversation/page tabs, projections, and client-minted IDs alongside kernel state.
#[derive(Debug)]
pub struct V12Meta {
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
    /// Optional state directory for persisting projections across restarts.
    pub state_dir: Option<PathBuf>,
    /// Broadcast signal emitted AFTER both kernel state AND `V12Meta` are updated.
    pub tree_notify: broadcast::Sender<()>,
}

impl Default for V12Meta {
    fn default() -> Self {
        Self::new(None)
    }
}

impl V12Meta {
    pub fn new(state_dir: Option<PathBuf>) -> Self {
        let projections = load_projections(state_dir.as_deref());
        let persisted = cmuxd_kernel::load_v12_meta(state_dir.as_deref());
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
        let last_working_dir = persisted
            .last_working_dir
            .as_deref()
            .and_then(cmuxd_term::sanitize_cwd_candidate);
        let screen_docks: HashMap<String, Vec<PersistedColumnDock>> =
            persisted.screen_docks.into_iter().collect();
        let conversation_tab_keys: HashMap<String, u64> =
            persisted.conversation_tab_keys.into_iter().collect();
        let (tree_notify, _) = broadcast::channel(256);
        Self {
            conversation_refs,
            terminal_wire_ids,
            wire_to_terminal,
            workspace_keys,
            projections,
            last_working_dir,
            home_workspace_id: persisted.home_workspace_id,
            screen_docks,
            conversation_tab_keys,
            state_dir,
            tree_notify,
        }
    }

    pub fn note_working_dir(&mut self, dir: &str) {
        if let Some(clean) = cmuxd_term::sanitize_cwd_candidate(dir)
            && self.last_working_dir.as_deref() != Some(clean.as_str())
        {
            self.last_working_dir = Some(clean);
            self.persist_meta();
        }
    }

    pub fn persist_meta(&self) {
        let snap = cmuxd_kernel::V12PersistedMeta {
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
        cmuxd_kernel::save_v12_meta(self.state_dir.as_deref(), &snap);
    }

    pub fn flush_all(&self) {
        self.persist_meta();
        cmuxd_kernel::save_projections(self.state_dir.as_deref(), &self.projections);
    }

    pub fn prune_terminal(&mut self, tid: &TerminalId) {
        if let Some(wire) = self.terminal_wire_ids.remove(tid) {
            self.wire_to_terminal.remove(&wire);
        }
    }

    pub fn notify_tree_changed(&self) {
        let _ = self.tree_notify.send(());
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
}

/// Full capability list advertised in `identify`, including conversations and Ghostty snapshots.
pub fn build_v12_capabilities() -> Vec<&'static str> {
    let mut caps = V12_CAPABILITIES.to_vec();
    caps.extend_from_slice(cmuxd_conversations::CONVERSATION_CAPABILITIES);
    if cmuxd_term::host_snapshot_version() > 0 {
        caps.push("terminal-snapshot-v1");
        caps.push("terminal-snapshot-history-v1");
        caps.push("terminal-snapshot-local-history-v1");
    }
    caps
}

/// Deterministic canonical lowercase UUID for a workspace handle.
pub fn workspace_uuid(ws_id: &str, meta: &V12Meta) -> String {
    if let Some(existing) = meta.workspace_keys.get(ws_id) {
        return existing.clone();
    }
    let h = numeric_handle(ws_id);
    format!("00000000-0000-4000-8000-{h:012x}")
}

/// Deterministic 32-hex canonical terminal wire ID.
pub fn terminal_wire_id(tid: &TerminalId, meta: &V12Meta) -> String {
    if let Some(existing) = meta.terminal_wire_ids.get(tid) {
        return existing.clone();
    }
    let h = numeric_handle(tid.as_str());
    format!("{h:032x}")
}

/// Git short SHA build commit stamped at compile time (`DaemonBuildCommit`-compatible).
pub const CMUXD_BUILD_COMMIT: &str = env!("CMUXD_BUILD_COMMIT");
/// Build string formatted `<short-sha> <YYYY-MM-DD>` for `--version` and `_acpmux/status`.
pub const CMUXD_ACPMUX_BUILD: &str = env!("CMUXD_ACPMUX_BUILD");
/// Stable build identity shared between `--version --json` and `identify`.
pub const CMUXD_BUILD_ID: &str = CMUXD_BUILD_COMMIT;

/// Build the `identify` response payload compatible with `cmux-daemon-conn-core::HandshakeVerdict`.
pub fn build_v12_identify(rt: &DaemonRuntime) -> Value {
    let rev = rt.workspace_revision();
    let cli_path = std::env::current_exe()
        .ok()
        .map(|p| p.display().to_string())
        .unwrap_or_default();
    let host_name = std::env::var("HOSTNAME")
        .or_else(|_| std::env::var("COMPUTERNAME"))
        .unwrap_or_else(|_| "localhost".to_string());
    let launch_snapshot_path = rt.state_dir.as_ref().map(|d| {
        d.join(cmuxd_kernel::LAUNCH_SNAPSHOT_FILE)
            .display()
            .to_string()
    });
    json!({
        "app": "cmux-tui",
        "daemon": "cmuxd",
        "daemon_engine": "cmuxd-v2",
        "version": format!("{}-cmuxd-v2", env!("CARGO_PKG_VERSION")),
        "build_commit": CMUXD_BUILD_ID,
        "build_id": CMUXD_BUILD_ID,
        "protocol": 12,
        "min_protocol": 12,
        "capabilities": build_v12_capabilities(),
        "session": rt.session_name,
        "pid": std::process::id(),
        "registry_id": rt.registry_id,
        "session_id": rt.registry_id,
        "machine_name": host_name,
        "generation": rt.generation.to_string(),
        "workspace_revision": rev,
        "lifecycle_ready": true,
        "launch_snapshot_path": launch_snapshot_path,
        "cli_path": cli_path,
    })
}

/// Serialize full `DaemonTree` JSON matching `CmuxNextDaemon/Tree/DaemonTree.swift`.
pub fn build_daemon_tree(rt: &DaemonRuntime, meta_lock: &Mutex<V12Meta>) -> Value {
    let kernel = rt.lock_kernel();
    let state = &kernel.state;
    let meta = meta_lock.lock().unwrap_or_else(|e| e.into_inner());
    let rev = state.head_seq.0;

    let mut workspaces = Vec::with_capacity(state.workspace_order.len());
    for ws_id in &state.workspace_order {
        let Some(ws) = state.workspaces.get(ws_id) else {
            continue;
        };
        let ws_h = numeric_handle(ws.id.as_str());
        let ws_active = state.active_workspace.as_ref() == Some(&ws.id);
        let mut screens = Vec::with_capacity(ws.screen_order.len());

        for scr_id in &ws.screen_order {
            let Some(scr) = state.screens.get(scr_id) else {
                continue;
            };
            let scr_h = numeric_handle(scr.id.as_str());
            let mut panes = Vec::new();
            for pane_id in scr.layout.leaves() {
                let Some(pane) = state.panes.get(&pane_id) else {
                    continue;
                };
                let pane_h = numeric_handle(pane.id.as_str());
                let active_tab_idx = pane
                    .active_tab
                    .as_ref()
                    .and_then(|at| pane.tab_order.iter().position(|t| t == at))
                    .unwrap_or(0);
                let mut tabs = Vec::with_capacity(pane.tab_order.len());
                for tab_id in &pane.tab_order {
                    if let Some(tab) = state.tabs.get(tab_id) {
                        tabs.push(serialize_tab(tab, state, rt, &meta));
                    }
                }
                panes.push(json!({
                    "id": pane_h,
                    "name": null,
                    "resource_id": format!("pane_{pane_h}"),
                    "active_tab": active_tab_idx,
                    "focused_at": rev,
                    "tabs": tabs,
                    "tab_groups": [],
                }));
            }

            let leaf_panes: Vec<(String, u64)> = scr
                .layout
                .leaves()
                .into_iter()
                .map(|pid| {
                    let h = numeric_handle(pid.as_str());
                    (pid.as_str().to_string(), h)
                })
                .collect();
            let docks = meta
                .screen_docks
                .get(scr.id.as_str())
                .map(Vec::as_slice)
                .unwrap_or(&[]);
            let columns = build_screen_columns_json(&leaf_panes, docks);

            screens.push(json!({
                "id": scr_h,
                "resource_id": format!("screen_{scr_h}"),
                "name": scr.title,
                "active": ws.active_screen == scr.id,
                "active_pane": numeric_handle(scr.active_pane.as_str()),
                "zoomed_pane": null,
                "layout": serialize_layout(&scr.layout, 1),
                "layout_revision": rev,
                "viewport_splits": [],
                "columns": columns,
                "panes": panes,
                "pinned": false,
                "hidden_dividers": [],
                "floating": [],
            }));
        }

        let ws_kind = if meta.home_workspace_id.as_deref() == Some(ws.id.as_str()) {
            "home"
        } else {
            "normal"
        };
        workspaces.push(json!({
            "id": ws_h,
            "key": workspace_uuid(ws.id.as_str(), &meta),
            "resource_id": format!("ws_{ws_h}"),
            "name": ws.title,
            "name_source": "user",
            "name_revision": rev.to_string(),
            "active": ws_active,
            "screens": screens,
            "pinned": false,
            "marked_unread": false,
            "unread_count": 0,
            "keep_awake": false,
            "kind": ws_kind,
            "screen_groups": [],
        }));
    }

    json!({
        "generation": rt.generation.to_string(),
        "registry_id": rt.registry_id,
        "workspace_revision": rev,
        "pane_revision": rev,
        "terminal_revision": rev,
        "workspaces": workspaces,
        "groups": [],
        "saved_tab_groups": [],
    })
}

fn serialize_tab(tab: &Tab, state: &KernelState, rt: &DaemonRuntime, meta: &V12Meta) -> Value {
    let surf_h = numeric_handle(tab.id.as_str());
    match tab.kind {
        TabKind::Terminal => {
            let (tid_wire, tid_res, cols, rows, alive, title, cwd) =
                if let Some(ref tid) = tab.terminal_id {
                    let info = rt.terminals.info(tid).ok();
                    let osc = rt.terminals.osc_state(tid).ok();
                    let tid_wire = terminal_wire_id(tid, meta);
                    let meta_rec = state.terminals.get(tid);
                    let disk_meta = if info.is_none() {
                        rt.state_dir
                            .as_deref()
                            .and_then(|d| cmuxd_term::load_persisted_meta(d, tid))
                    } else {
                        None
                    };
                    let live_cwd = info.as_ref().and_then(|_| rt.terminals.live_cwd(tid));
                    let fallback_cwd = disk_meta
                        .as_ref()
                        .and_then(|d| d.cwd.as_deref())
                        .and_then(cmuxd_term::sanitize_cwd_candidate)
                        .or_else(|| {
                            meta_rec
                                .map(|m| m.cwd.as_str())
                                .and_then(cmuxd_term::sanitize_cwd_candidate)
                        });
                    let fallback_cols = disk_meta
                        .as_ref()
                        .map(|d| d.cols.max(1))
                        .or_else(|| meta_rec.map(|m| m.cols.max(1)))
                        .unwrap_or(80);
                    let fallback_rows = disk_meta
                        .as_ref()
                        .map(|d| d.rows.max(1))
                        .or_else(|| meta_rec.map(|m| m.rows.max(1)))
                        .unwrap_or(24);
                    let fallback_alive = meta_rec.is_some_and(|m| m.alive);
                    let fallback_title = disk_meta
                        .and_then(|d| d.title)
                        .unwrap_or_else(|| tab.title.clone());
                    let osc_cwd = osc
                        .as_ref()
                        .and_then(|o| o.cwd.as_deref())
                        .and_then(cmuxd_term::sanitize_cwd_candidate);
                    (
                        Some(tid_wire.clone()),
                        Some(format!("term_{tid_wire}")),
                        info.as_ref().map(|i| i.cols).unwrap_or(fallback_cols),
                        info.as_ref().map(|i| i.rows).unwrap_or(fallback_rows),
                        info.as_ref().map(|i| i.alive).unwrap_or(fallback_alive),
                        osc.as_ref()
                            .and_then(|o| o.title.clone())
                            .unwrap_or(fallback_title),
                        live_cwd.or(osc_cwd).or(fallback_cwd),
                    )
                } else {
                    (None, None, 80, 24, false, tab.title.clone(), None)
                };
            json!({
                "surface": surf_h,
                "tab_resource_id": format!("tab_{surf_h}"),
                "terminal_id": tid_wire,
                "terminal_resource_id": tid_res,
                "terminal_incarnation": "1",
                "kind": "pty",
                "browser_source": null,
                "name": null,
                "title": title,
                "title_text": title,
                "size": { "cols": cols, "rows": rows },
                "dead": !alive,
                "pinned": false,
                "cwd": cwd,
                "terminal_state": if alive { "running" } else { "exited" },
            })
        }
        TabKind::Agent | TabKind::Page => {
            let conv = meta.conversation_refs.get(&surf_h).cloned().or_else(|| {
                tab.agent_session_id.as_ref().map(|sid| {
                    json!({
                        "agent_session": {
                            "host": format!("install:{}", rt.registry_id),
                            "host_name": "local",
                            "session": sid.as_str(),
                            "harness": "claude"
                        }
                    })
                })
            });
            json!({
                "surface": surf_h,
                "tab_resource_id": format!("tab_{surf_h}"),
                "kind": "conversation",
                "browser_source": null,
                "name": null,
                "title": tab.title,
                "title_text": tab.title,
                "size": null,
                "dead": false,
                "pinned": false,
                "conversation": conv,
            })
        }
    }
}

/// Build a spec-compliant `tab-changed` (`TabDelta`) event for the tab hosting `terminal_id`.
pub fn build_tab_changed_event(
    rt: &DaemonRuntime,
    meta_lock: &Mutex<V12Meta>,
    terminal_id: &TerminalId,
) -> Option<Value> {
    let kernel = rt.lock_kernel();
    let state = &kernel.state;
    let tab = state
        .tabs
        .values()
        .find(|t| t.terminal_id.as_ref() == Some(terminal_id))?;
    let pane = state.panes.get(&tab.pane_id)?;
    let index = pane.tab_order.iter().position(|t| t == &tab.id)?;
    let meta = meta_lock.lock().unwrap_or_else(|e| e.into_inner());
    let entity = serialize_tab(tab, state, rt, &meta);
    Some(json!({
        "event": "tab-changed",
        "workspace": numeric_handle(tab.workspace_id.as_str()),
        "screen": numeric_handle(pane.screen_id.as_str()),
        "pane": numeric_handle(pane.id.as_str()),
        "surface": numeric_handle(tab.id.as_str()),
        "index": index,
        "entity": entity,
    }))
}
