//! Shared state, outcome types, handle lookups, and PTY tab spawning for `compat_v12`.

use crate::compat_v12::attach_stream::ActiveAttach;
use crate::compat_v12::ordered_tx::{
    Mutating, OrderedLock, ReadOnly, TreeCommitToken, TreeSubscription, publish_tree_commit,
};
use crate::compat_v12::tree::{V12Meta, numeric_handle, terminal_wire_id, workspace_uuid};
use crate::runtime::DaemonRuntime;
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as B64;
use cmuxd_conversations::{ClientHelloState, LOCAL_USER};
use cmuxd_kernel::KernelCommand;
use cmuxd_proto::{KernelEvent, PaneId, TabId, TabKind, TerminalId, WorkspaceId};
use cmuxd_term::{
    PtySpawnSpec, SizingClientIdentity, SpawnCwdKind, TerminalDeviceKind, default_home_cwd,
    read_ghostty_working_dir_config, sanitize_cwd_candidate,
};
use serde_json::{Value, json};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

static NEXT_CLIENT_ID: AtomicU64 = AtomicU64::new(1);

/// Per-connection mutable state tracked for a v12 client (control or per-surface attach socket).
pub struct V12ConnState {
    pub client_id: u64,
    pub tree_sub: TreeSubscription,
    pub attach_frames_v1: bool,
    pub shared_sizing: bool,
    pub open_device_kinds: bool,
    pub color_overrides: bool,
    pub pending_sequence: bool,
    pub device_kind: TerminalDeviceKind,
    pub device_name: Option<String>,
    pub device_id: Option<String>,
    pub user_id: Option<String>,
    pub display_name: Option<String>,
    pub active_attach: Option<ActiveAttach>,
    pub visible: bool,
    pub principal: String,
    pub conversation_draft_events: bool,
    pub hello: ClientHelloState,
    pub registered_client_id: u64,
}

impl Default for V12ConnState {
    fn default() -> Self {
        Self {
            client_id: NEXT_CLIENT_ID.fetch_add(1, Ordering::Relaxed),
            tree_sub: TreeSubscription::Unsubscribed,
            attach_frames_v1: false,
            shared_sizing: false,
            open_device_kinds: false,
            color_overrides: false,
            pending_sequence: false,
            device_kind: TerminalDeviceKind::Mac,
            device_name: None,
            device_id: None,
            user_id: None,
            display_name: None,
            active_attach: None,
            visible: true,
            principal: LOCAL_USER.to_string(),
            conversation_draft_events: false,
            hello: ClientHelloState::default(),
            registered_client_id: 0,
        }
    }
}

impl V12ConnState {
    pub fn attached_terminal(&self) -> Option<TerminalId> {
        self.active_attach.as_ref().map(|a| a.terminal_id().clone())
    }

    pub fn attached_surface(&self) -> Option<u64> {
        self.active_attach.as_ref().map(|a| a.surface())
    }

    pub fn sizing_identity(&self) -> SizingClientIdentity {
        SizingClientIdentity {
            client_id: self.client_id,
            user_id: self.user_id.clone(),
            display_name: self.display_name.clone(),
            device_kind: self.device_kind,
            device_name: self.device_name.clone(),
            device_id: self.device_id.clone(),
            open_device_kinds: self.open_device_kinds,
        }
    }
}

/// Result of handling one v12 command line.
pub struct V12CommandOutcome {
    pub reply: Option<Value>,
    pub before_reply_events: Vec<Value>,
    pub initial_events: Vec<Value>,
    pub tree_commit: Option<TreeCommitToken>,
    pub shutdown_requested: bool,
}

impl V12CommandOutcome {
    pub fn ok(data: Value) -> Self {
        Self {
            reply: Some(json!({ "ok": true, "data": data })),
            before_reply_events: Vec::new(),
            initial_events: Vec::new(),
            tree_commit: None,
            shutdown_requested: false,
        }
    }

    pub fn ok_committed(data: Value, token: TreeCommitToken) -> Self {
        Self {
            reply: Some(json!({ "ok": true, "data": data })),
            before_reply_events: Vec::new(),
            initial_events: Vec::new(),
            tree_commit: Some(token),
            shutdown_requested: false,
        }
    }

    pub fn ok_mutating(rt: &DaemonRuntime, meta: &Mutex<V12Meta>, data: Value) -> Self {
        Self::ok_committed(data, publish_tree_commit(rt, meta))
    }

    pub fn raw(reply: Value) -> Self {
        Self {
            reply: Some(reply),
            before_reply_events: Vec::new(),
            initial_events: Vec::new(),
            tree_commit: None,
            shutdown_requested: false,
        }
    }

    pub fn silent() -> Self {
        Self {
            reply: None,
            before_reply_events: Vec::new(),
            initial_events: Vec::new(),
            tree_commit: None,
            shutdown_requested: false,
        }
    }

    pub fn err(code: &str, message: impl Into<String>) -> Self {
        Self {
            reply: Some(json!({
                "ok": false,
                "error": message.into(),
                "error_code": code,
            })),
            before_reply_events: Vec::new(),
            initial_events: Vec::new(),
            tree_commit: None,
            shutdown_requested: false,
        }
    }
}

/// Shared `cmux.protocol/2` error response envelope (eliminates inline duplicates).
pub(crate) fn v2_err(id: Value, code: &str, msg: &str) -> Value {
    json!({
        "id": id,
        "ok": false,
        "error": { "code": code, "message": msg, "retryable": false }
    })
}

pub(crate) fn spawn_terminal_tab_in_pane(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    pane_id: &PaneId,
    msg: &Value,
    cwd_override: Option<&str>,
    kind: SpawnCwdKind,
) -> Result<(u64, String, TreeCommitToken), String> {
    let cwd = resolve_new_terminal_cwd(rt, meta, Some(pane_id), msg, cwd_override, kind);
    V12Meta::lock(meta).note_working_dir(&cwd);
    let cols = msg.get("cols").and_then(Value::as_u64).unwrap_or(80) as u16;
    let rows = msg.get("rows").and_then(Value::as_u64).unwrap_or(24) as u16;

    let mut spec = PtySpawnSpec::default();
    if let Some(argv) = msg.get("argv").and_then(Value::as_array)
        && let Some(first) = argv.first().and_then(Value::as_str)
    {
        spec.program = first.to_string();
        spec.args = argv
            .iter()
            .skip(1)
            .filter_map(Value::as_str)
            .map(ToOwned::to_owned)
            .collect();
    } else if let Some(cmd) = msg.get("command").and_then(Value::as_str) {
        spec.args = vec!["-c".to_string(), cmd.to_string()];
    } else if let Some(shell_args) = msg.get("shell_args").and_then(Value::as_array) {
        spec.args = shell_args
            .iter()
            .filter_map(Value::as_str)
            .map(ToOwned::to_owned)
            .collect();
    }
    if let Some(env_map) = msg.get("env").and_then(Value::as_object) {
        for (k, v) in env_map {
            if let Some(val) = v.as_str() {
                spec.env.push((k.clone(), val.to_string()));
            }
        }
    }
    spec.cwd = Some(cwd.clone());
    spec.cols = cols.max(1);
    spec.rows = rows.max(1);

    let info = rt.terminals.spawn(None, spec).map_err(|e| e.to_string())?;
    let title = msg
        .get("name")
        .and_then(Value::as_str)
        .map(ToOwned::to_owned)
        .unwrap_or_else(|| {
            std::path::Path::new(&cwd)
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("shell")
                .to_string()
        });

    let mut tx = OrderedLock::<Mutating>::begin(rt, meta);
    let evs = tx
        .apply_kernel(KernelCommand::CreateTab {
            pane_id: pane_id.clone(),
            kind: TabKind::Terminal,
            title,
            terminal_id: Some(info.terminal_id.clone()),
            agent_session_id: None,
        })
        .map_err(|e| e.message)?;
    let Some(KernelEvent::TabCreated { tab_id, .. }) = evs.first().map(|r| &r.event) else {
        return Err("CreateTab produced no TabCreated event".into());
    };
    let tab_id = tab_id.clone();
    let _ = tx.apply_kernel(KernelCommand::BindTerminal {
        terminal_id: Some(info.terminal_id.clone()),
        tab_id: Some(tab_id.clone()),
        cwd,
        cols: info.cols,
        rows: info.rows,
    });
    let tid_wire = msg
        .get("terminal_id")
        .and_then(Value::as_str)
        .map(ToOwned::to_owned)
        .unwrap_or_else(|| terminal_wire_id(&info.terminal_id, tx.meta()));
    tx.meta_mut()
        .terminal_wire_ids
        .insert(info.terminal_id.clone(), tid_wire.clone());
    tx.meta_mut()
        .wire_to_terminal
        .insert(tid_wire.clone(), info.terminal_id);
    let token = tx.commit(rt, true);
    Ok((numeric_handle(tab_id.as_str()), tid_wire, token))
}

pub(crate) fn resolve_or_create_target_pane(
    rt: &Arc<DaemonRuntime>,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> Result<PaneId, String> {
    if let Some(p_h) = msg.get("pane").and_then(Value::as_u64)
        && let Some(pid) = find_pane_by_handle(rt, p_h)
    {
        return Ok(pid);
    }
    if let Some(s_h) = msg.get("surface").and_then(Value::as_u64) {
        let store = rt.lock_kernel();
        if let Some(tab_id) = store.state.find_tab_by_handle(s_h)
            && let Some(tab) = store.state.tabs.get(&tab_id)
        {
            return Ok(tab.pane_id.clone());
        }
    }
    let has_explicit_ws = msg.get("workspace").and_then(Value::as_u64).is_some()
        || msg.get("key").and_then(Value::as_str).is_some();
    if has_explicit_ws && let Some(ws_id) = find_workspace_by_param(rt, meta, msg) {
        let store = rt.lock_kernel();
        if let Some(ws) = store.state.workspaces.get(&ws_id)
            && let Some(scr) = store.state.screens.get(&ws.active_screen)
        {
            return Ok(scr.active_pane.clone());
        }
    }
    let wants_new_ws = msg
        .get("create_workspace")
        .and_then(Value::as_bool)
        .unwrap_or(false)
        || msg.get("key").and_then(Value::as_str).is_some();
    if !wants_new_ws && let Some(active) = rt.lock_kernel().state.active_pane_id() {
        return Ok(active);
    }
    let title = msg
        .get("workspace_name")
        .or_else(|| msg.get("name"))
        .and_then(Value::as_str)
        .unwrap_or("Workspace 1")
        .to_string();
    let cwd = resolve_new_terminal_cwd(rt, meta, None, msg, None, SpawnCwdKind::Window);
    let mut tx = OrderedLock::<Mutating>::begin(rt, meta);
    let evs = tx
        .apply_kernel(KernelCommand::CreateWorkspace { title, cwd })
        .map_err(|e| e.message)?;
    if let Some(KernelEvent::WorkspaceCreated {
        workspace_id,
        pane_id,
        ..
    }) = evs.first().map(|r| &r.event)
    {
        let ws_str = workspace_id.as_str().to_string();
        let pane_id = pane_id.clone();
        let persist = if let Some(key) = msg.get("key").and_then(Value::as_str) {
            tx.meta_mut().workspace_keys.insert(ws_str, key.to_string());
            true
        } else {
            false
        };
        let _ = tx.commit(rt, persist);
        return Ok(pane_id);
    }
    Err("unable to create default workspace".into())
}

pub(crate) fn find_workspace_by_param(
    rt: &DaemonRuntime,
    meta: &Arc<Mutex<V12Meta>>,
    msg: &Value,
) -> Option<WorkspaceId> {
    let lock = OrderedLock::<ReadOnly>::read(rt, meta);
    if let Some(key) = msg.get("key").and_then(Value::as_str) {
        return lock
            .state()
            .workspaces
            .keys()
            .find(|id| workspace_uuid(id.as_str(), lock.meta()) == key)
            .cloned();
    }
    if let Some(h) = msg.get("workspace").and_then(Value::as_u64) {
        return lock.state().find_workspace_by_handle(h);
    }
    lock.state().active_workspace.clone()
}

pub(crate) fn find_pane_by_handle(rt: &DaemonRuntime, h: u64) -> Option<PaneId> {
    rt.lock_kernel().state.find_pane_by_handle(h)
}

pub(crate) fn find_tab_by_handle(rt: &DaemonRuntime, h: u64) -> Option<TabId> {
    rt.lock_kernel().state.find_tab_by_handle(h)
}

pub(crate) fn find_terminal_for_surface(rt: &DaemonRuntime, surf_h: u64) -> Option<TerminalId> {
    rt.lock_kernel().state.find_terminal_for_surface(surf_h)
}

pub(crate) fn find_surface_for_terminal(rt: &DaemonRuntime, tid: &TerminalId) -> Option<u64> {
    rt.lock_kernel().state.find_surface_for_terminal(tid)
}

pub(crate) fn resolve_surface_terminal(
    rt: &DaemonRuntime,
    meta: &Arc<Mutex<V12Meta>>,
    surf_opt: Option<u64>,
    expected_tid: Option<&str>,
) -> Option<(u64, TerminalId)> {
    if let Some(s) = surf_opt
        && let Some(t) = find_terminal_for_surface(rt, s)
    {
        return Some((s, t));
    }
    if let Some(raw) = expected_tid
        && let Some(t) = V12Meta::lock(meta).resolve_terminal(raw)
    {
        let s = find_surface_for_terminal(rt, &t).unwrap_or_else(|| numeric_handle(t.as_str()));
        return Some((s, t));
    }
    None
}

pub(crate) fn pane_ancestors(
    rt: &DaemonRuntime,
    meta: &Arc<Mutex<V12Meta>>,
    pane_id: &PaneId,
) -> (u64, u64, String) {
    let lock = OrderedLock::<ReadOnly>::read(rt, meta);
    if let Some(pane) = lock.state().panes.get(pane_id) {
        let ws_h = numeric_handle(pane.workspace_id.as_str());
        let scr_h = numeric_handle(pane.screen_id.as_str());
        let key = workspace_uuid(pane.workspace_id.as_str(), lock.meta());
        return (ws_h, scr_h, key);
    }
    (1, 1, "00000000-0000-4000-8000-000000000001".into())
}

pub(crate) fn extract_input_bytes(msg: &Value) -> Option<Vec<u8>> {
    let text = msg.get("text").and_then(Value::as_str);
    let b64 = msg.get("bytes").and_then(Value::as_str);
    match (text, b64) {
        (Some(t), Some(b)) => {
            let mut out = t.as_bytes().to_vec();
            if let Ok(decoded) = B64.decode(b) {
                out.extend_from_slice(&decoded);
            }
            Some(out)
        }
        (None, Some(b)) => B64.decode(b).ok(),
        (Some(t), None) => Some(t.as_bytes().to_vec()),
        (None, None) => None,
    }
}

pub(crate) fn default_user_cwd() -> String {
    let home = default_home_cwd();
    read_ghostty_working_dir_config()
        .configured_start_dir(&home)
        .unwrap_or(home)
}

/// Resolve the starting directory for a new terminal, matching `cmux-tui` & Ghostty rules:
/// 1. Explicit caller `cwd` (sanitizing `kitty-shell-cwd://`, `file://`, `~`, and verifying `is_dir`).
/// 2. If Ghostty `*-inherit-working-directory` allows inheritance: live CWD of the target pane's
///    active/other terminals -> workspace's other panes -> session's remembered `last_working_dir`.
/// 3. Ghostty's `working-directory` setting (`~/.config/ghostty/config`, macOS Application Support).
/// 4. User `$HOME` (never macOS LaunchServices `/`).
pub(crate) fn resolve_new_terminal_cwd(
    rt: &DaemonRuntime,
    meta: &Arc<Mutex<V12Meta>>,
    pane_id: Option<&PaneId>,
    msg: &Value,
    cwd_override: Option<&str>,
    kind: SpawnCwdKind,
) -> String {
    if let Some(dir) = cwd_override.and_then(sanitize_cwd_candidate).or_else(|| {
        msg.get("cwd")
            .and_then(Value::as_str)
            .and_then(sanitize_cwd_candidate)
    }) {
        return dir;
    }

    let ghostty_cfg = read_ghostty_working_dir_config();
    if ghostty_cfg.inherits(kind) {
        let candidate_tids = rt.lock_kernel().state.cwd_candidate_terminals(pane_id);
        for tid in candidate_tids {
            if let Some(dir) = rt.terminals.live_cwd(&tid) {
                return dir;
            }
            if let Some(dir) = rt
                .lock_kernel()
                .state
                .terminals
                .get(&tid)
                .and_then(|m| sanitize_cwd_candidate(&m.cwd))
            {
                return dir;
            }
        }
        if let Some(last) = V12Meta::lock(meta)
            .last_working_dir
            .as_deref()
            .and_then(sanitize_cwd_candidate)
        {
            return last;
        }
    }

    let home = default_home_cwd();
    if let Some(configured) = ghostty_cfg.configured_start_dir(&home) {
        return configured;
    }
    home
}
