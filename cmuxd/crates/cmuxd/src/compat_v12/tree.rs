//! Projections from `cmuxd-kernel` + `cmuxd-term` + `cmuxd-agent` into `CmuxNextDaemon` v12 wire JSON.

use crate::compat_v12::ordered_tx::{OrderedLock, ReadOnly};
use crate::runtime::DaemonRuntime;
use cmuxd_kernel::{KernelState, Tab, V12MetaData, build_screen_columns_json, serialize_layout};
pub use cmuxd_kernel::{V12_CAPABILITIES, numeric_handle};
use cmuxd_proto::{TabKind, TerminalId};
use serde_json::{Value, json};
use std::ops::{Deref, DerefMut};
use std::path::PathBuf;
use std::sync::{Mutex, MutexGuard};
use tokio::sync::watch;

/// Metadata for v12 conversation/page tabs, projections, and client-minted IDs alongside
/// a loss-free monotonic tree revision watch channel.
#[derive(Debug)]
pub struct V12Meta {
    data: V12MetaData,
    /// Monotonic floor revision covering both kernel mutations and meta-only tree changes.
    meta_rev: u64,
    /// Loss-free monotonic tree revision watch channel (replaces lossy `broadcast::Sender<()>`).
    tree_rev_tx: watch::Sender<u64>,
}

impl Deref for V12Meta {
    type Target = V12MetaData;

    fn deref(&self) -> &Self::Target {
        &self.data
    }
}

impl DerefMut for V12Meta {
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.data
    }
}

impl Default for V12Meta {
    fn default() -> Self {
        Self::new(None)
    }
}

impl V12Meta {
    pub fn new(state_dir: Option<PathBuf>) -> Self {
        Self::with_initial_rev(state_dir, 0)
    }

    pub fn with_initial_rev(state_dir: Option<PathBuf>, initial_rev: u64) -> Self {
        let mut data = V12MetaData::load(state_dir);
        data.last_working_dir = data
            .last_working_dir
            .as_deref()
            .and_then(cmuxd_term::sanitize_cwd_candidate);
        let (tree_rev_tx, _) = watch::channel(initial_rev);
        Self {
            data,
            meta_rev: initial_rev,
            tree_rev_tx,
        }
    }

    /// Single poison-tolerant lock helper for `V12Meta` (eliminates ad-hoc `.unwrap_or_else`).
    pub fn lock(meta: &Mutex<Self>) -> MutexGuard<'_, Self> {
        meta.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub fn subscribe_tree(&self) -> watch::Receiver<u64> {
        self.tree_rev_tx.subscribe()
    }

    pub fn effective_tree_rev(&self, kernel_head_seq: u64) -> u64 {
        kernel_head_seq.max(self.meta_rev)
    }

    pub fn publish_tree_rev(&mut self, kernel_head_seq: u64) -> u64 {
        let floor = self.meta_rev.max(*self.tree_rev_tx.borrow());
        let next = if kernel_head_seq > floor {
            kernel_head_seq
        } else {
            floor.saturating_add(1)
        };
        self.meta_rev = next;
        let _ = self.tree_rev_tx.send(next);
        next
    }

    pub fn note_working_dir(&mut self, dir: &str) {
        if let Some(clean) = cmuxd_term::sanitize_cwd_candidate(dir)
            && self.data.last_working_dir.as_deref() != Some(clean.as_str())
        {
            self.data.last_working_dir = Some(clean);
            self.data.persist_meta();
        }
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
    meta.data.workspace_uuid(ws_id)
}

/// Deterministic 32-hex canonical terminal wire ID.
pub fn terminal_wire_id(tid: &TerminalId, meta: &V12Meta) -> String {
    meta.data.terminal_wire_id(tid)
}

/// Git short SHA build commit stamped at compile time (`DaemonBuildCommit`-compatible).
pub const CMUXD_BUILD_COMMIT: &str = env!("CMUXD_BUILD_COMMIT");
/// Build string formatted `<short-sha> <YYYY-MM-DD>` for `--version` and `_acpmux/status`.
pub const CMUXD_ACPMUX_BUILD: &str = env!("CMUXD_ACPMUX_BUILD");
/// Stable build identity shared between `--version --json` and `identify`.
pub const CMUXD_BUILD_ID: &str = CMUXD_BUILD_COMMIT;

/// Build the `identify` response payload compatible with `cmux-daemon-conn-core::HandshakeVerdict`.
pub fn build_v12_identify(rt: &DaemonRuntime) -> Value {
    build_v12_identify_with_rev(rt, rt.workspace_revision())
}

pub(crate) fn build_v12_identify_with_rev(rt: &DaemonRuntime, rev: u64) -> Value {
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
    let lock = OrderedLock::<ReadOnly>::read(rt, meta_lock);
    build_daemon_tree_locked(rt, &lock)
}

pub(crate) fn build_daemon_tree_locked(
    rt: &DaemonRuntime,
    lock: &OrderedLock<'_, ReadOnly>,
) -> Value {
    let state = lock.state();
    let meta = lock.meta();
    let rev = lock.tree_rev();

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
                        tabs.push(serialize_tab(tab, state, rt, meta));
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
                "layout": serialize_layout(&scr.layout),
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
            "key": workspace_uuid(ws.id.as_str(), meta),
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
    let lock = OrderedLock::<ReadOnly>::read(rt, meta_lock);
    let state = lock.state();
    let tab = state
        .tabs
        .values()
        .find(|t| t.terminal_id.as_ref() == Some(terminal_id))?;
    let pane = state.panes.get(&tab.pane_id)?;
    let index = pane.tab_order.iter().position(|t| t == &tab.id)?;
    let entity = serialize_tab(tab, state, rt, lock.meta());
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
