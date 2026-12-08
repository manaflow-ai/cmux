//! Centralized v12 daemon command recorder for `Mux::action_journal`.
//!
//! Captures mutating user, agent, Chief, MCP, and CLI commands dispatched through
//! `command_dispatch.rs` that are not already recorded with richer mutation metadata
//! in `cmd_workspaces.rs` or `close_tabs_command.rs`.
//!
//! Privacy invariant: `Send` / `SendKey` record ONLY surface identity + actor +
//! timestamp, never the text or keystroke payload.

use serde_json::Value;

use crate::action_journal::ActionKind;
use crate::{Actor, Mux, PaneId, SurfaceId};

use super::{Command, origin_gate};

pub(super) struct TrackedV12Cmd {
    kind: ActionKind,
    target_kind: &'static str,
    action_id: &'static str,
    actor: Actor,
    origin: String,
    workspace_id: Option<String>,
    workspace_key: Option<String>,
    tab_id: Option<String>,
    pane_id: Option<String>,
    surface_id: Option<String>,
    title: Option<String>,
}

pub(super) fn begin(mux: &Mux, client: u64, cmd: &Command) -> Option<TrackedV12Cmd> {
    let mut origin = String::new();
    let mut workspace_id = None;
    let mut workspace_key = None;
    let mut tab_id = None;
    let mut pane_id = None;
    let mut surface_id = None;
    let mut title = None;

    let (kind, target_kind, action_id): (ActionKind, &'static str, &'static str) = match cmd {
        // Workspaces (CreateWorkspace, MoveWorkspace, SetWorkspaceMetadata, CloseWorkspace, RenameWorkspace
        // are already recorded with full MutationRequest metadata in cmd_workspaces.rs)
        Command::NewWorkspace { name, .. } => {
            title.clone_from(name);
            (ActionKind::Open, "workspace", "new-workspace")
        }
        Command::SelectWorkspace { .. } => (ActionKind::Focus, "workspace", "select-workspace"),
        Command::MoveWorkspaceToGroup { key, mutation, .. } => {
            workspace_key.clone_from(key);
            if let Some(o) = mutation.origin.as_deref() {
                origin = o.to_owned();
            }
            (ActionKind::Move, "workspace", "move-workspace-to-group")
        }
        Command::CreateWorkspaceGroup { name, .. } => {
            title = Some(name.clone());
            (ActionKind::Open, "group", "create-workspace-group")
        }
        Command::UpdateWorkspaceGroup { name, .. } => {
            title.clone_from(name);
            (ActionKind::Rename, "group", "update-workspace-group")
        }
        Command::DeleteWorkspaceGroup { .. } => {
            (ActionKind::Close, "group", "delete-workspace-group")
        }
        Command::MoveWorkspaceGroup { .. } => (ActionKind::Move, "group", "move-workspace-group"),

        // Tabs (CloseTabs is already recorded in close_tabs_command.rs)
        Command::NewTab(_) => (ActionKind::Open, "tab", "new-tab"),
        Command::NewConversationTab(_) => (ActionKind::Open, "tab", "new-conversation-tab"),
        Command::NewBrowserTab { .. } => (ActionKind::Open, "tab", "new-browser-tab"),
        Command::NewFrontendBrowserTab(_) => (ActionKind::Open, "tab", "new-frontend-browser-tab"),
        Command::NewRemoteTerminalTab(_) => (ActionKind::Open, "tab", "new-remote-terminal-tab"),
        Command::CloseSurface { surface, .. } => {
            resolve_surface_ids(
                mux,
                *surface,
                &mut workspace_id,
                &mut workspace_key,
                &mut tab_id,
                &mut pane_id,
                &mut surface_id,
            );
            (ActionKind::Close, "tab", "close-surface")
        }
        Command::RenameSurface { surface, name } => {
            resolve_surface_ids(
                mux,
                *surface,
                &mut workspace_id,
                &mut workspace_key,
                &mut tab_id,
                &mut pane_id,
                &mut surface_id,
            );
            title = Some(name.clone());
            (ActionKind::Rename, "tab", "rename-surface")
        }
        Command::SetTabPinned { surface, pinned } => {
            resolve_surface_ids(
                mux,
                *surface,
                &mut workspace_id,
                &mut workspace_key,
                &mut tab_id,
                &mut pane_id,
                &mut surface_id,
            );
            (
                if *pinned { ActionKind::Pin } else { ActionKind::Unpin },
                "tab",
                if *pinned { "set-tab-pinned" } else { "set-tab-unpinned" },
            )
        }
        Command::SelectTab { pane, .. } => {
            if let Some(p) = pane {
                resolve_pane_ids(mux, *p, &mut workspace_id, &mut workspace_key, &mut pane_id);
            }
            (ActionKind::Focus, "tab", "select-tab")
        }
        Command::MoveTab { surface, .. } => {
            resolve_surface_ids(
                mux,
                *surface,
                &mut workspace_id,
                &mut workspace_key,
                &mut tab_id,
                &mut pane_id,
                &mut surface_id,
            );
            (ActionKind::Move, "tab", "move-tab")
        }
        Command::MoveTabToWorkspace { surface, .. } => {
            resolve_surface_ids(
                mux,
                *surface,
                &mut workspace_id,
                &mut workspace_key,
                &mut tab_id,
                &mut pane_id,
                &mut surface_id,
            );
            (ActionKind::Move, "tab", "move-tab-to-workspace")
        }
        Command::MoveTabToNewWorkspace { surface, name, .. } => {
            resolve_surface_ids(
                mux,
                *surface,
                &mut workspace_id,
                &mut workspace_key,
                &mut tab_id,
                &mut pane_id,
                &mut surface_id,
            );
            title.clone_from(name);
            (ActionKind::Move, "tab", "move-tab-to-new-workspace")
        }
        Command::MoveTabToSplit(_) => (ActionKind::Split, "tab", "move-tab-to-split"),
        Command::MoveTabToColumn(_) => (ActionKind::Move, "tab", "move-tab-to-column"),
        Command::CreateTabGroup { name, .. } => {
            title.clone_from(name);
            (ActionKind::Open, "tabGroup", "create-tab-group")
        }
        Command::CloseTabGroup { .. } => (ActionKind::Close, "tabGroup", "close-tab-group"),
        Command::MoveTabGroup { .. }
        | Command::MoveTabGroupToSplit { .. }
        | Command::MoveTabGroupToColumn { .. }
        | Command::MoveTabGroupToNewWorkspace { .. } => {
            (ActionKind::Move, "tabGroup", "move-tab-group")
        }
        Command::ReopenSavedTabGroup { .. } => {
            (ActionKind::Reopen, "tabGroup", "reopen-saved-tab-group")
        }

        // Panes & layout
        Command::NewPane { pane, .. } => {
            resolve_pane_ids(mux, *pane, &mut workspace_id, &mut workspace_key, &mut pane_id);
            (ActionKind::Split, "pane", "new-pane")
        }
        Command::NewPaneRight(_) => (ActionKind::Split, "pane", "new-pane-right"),
        Command::Split(_) => (ActionKind::Split, "pane", "split"),
        Command::NewRow(_) => (ActionKind::Split, "pane", "new-row"),
        Command::ClosePane { pane, .. } => {
            resolve_pane_ids(mux, *pane, &mut workspace_id, &mut workspace_key, &mut pane_id);
            (ActionKind::Close, "pane", "close-pane")
        }
        Command::RenamePane { pane, name } => {
            resolve_pane_ids(mux, *pane, &mut workspace_id, &mut workspace_key, &mut pane_id);
            title = Some(name.clone());
            (ActionKind::Rename, "pane", "rename-pane")
        }
        Command::FocusPane { pane } => {
            resolve_pane_ids(mux, *pane, &mut workspace_id, &mut workspace_key, &mut pane_id);
            (ActionKind::Focus, "pane", "focus-pane")
        }
        Command::FocusDirection { pane, .. } => {
            if let Some(p) = pane {
                resolve_pane_ids(mux, *p, &mut workspace_id, &mut workspace_key, &mut pane_id);
            }
            (ActionKind::Focus, "pane", "focus-direction")
        }
        Command::SwapPane { pane, .. } => {
            resolve_pane_ids(mux, *pane, &mut workspace_id, &mut workspace_key, &mut pane_id);
            (ActionKind::Move, "pane", "swap-pane")
        }
        Command::ZoomPane { pane, .. } => {
            if let Some(p) = pane {
                resolve_pane_ids(mux, *p, &mut workspace_id, &mut workspace_key, &mut pane_id);
            }
            (ActionKind::Command, "pane", "zoom-pane")
        }
        Command::SetColumnDock { pane, dock, .. } => {
            resolve_pane_ids(mux, *pane, &mut workspace_id, &mut workspace_key, &mut pane_id);
            (if *dock { ActionKind::Pin } else { ActionKind::Unpin }, "pane", "set-column-dock")
        }
        Command::ApplyLayout { .. } => (ActionKind::Command, "layout", "apply-layout"),
        Command::UndoLayout { .. } => (ActionKind::Command, "layout", "undo-layout"),

        // Screens
        Command::NewScreen(_) => (ActionKind::Open, "screen", "new-screen"),
        Command::CloseScreen { .. } => (ActionKind::Close, "screen", "close-screen"),
        Command::RenameScreen { name, .. } => {
            title = Some(name.clone());
            (ActionKind::Rename, "screen", "rename-screen")
        }
        Command::SelectScreen { .. } => (ActionKind::Focus, "screen", "select-screen"),
        Command::MoveScreen { .. } => (ActionKind::Move, "screen", "move-screen"),

        // Terminals & commands (privacy: Send / SendKey never store payload)
        Command::CreateTerminal { .. } => (ActionKind::Open, "terminal", "create-terminal"),
        Command::CloseTerminal { terminal_id, mutation, .. } => {
            surface_id = Some(terminal_id.clone());
            if let Some(o) = mutation.origin.as_deref() {
                origin = o.to_owned();
            }
            (ActionKind::Close, "terminal", "close-terminal")
        }
        Command::Run { key, name, .. } => {
            workspace_key.clone_from(key);
            title.clone_from(name);
            (ActionKind::Command, "terminal", "run")
        }
        Command::Send(params) => {
            // Input-lane contract (server/tests/input_lane.rs): NEVER acquire session
            // state locks (`mux.with_state`) on terminal input commands.
            surface_id = params
                .terminal_id
                .clone()
                .or_else(|| params.surface.map(|s| format!("surface_{s}")));
            (ActionKind::Typing, "surface", "terminal.send")
        }
        Command::SendKey { surface, .. } => {
            // Input-lane contract: zero session state locks on key delivery.
            surface_id = Some(format!("surface_{surface}"));
            (ActionKind::Typing, "surface", "terminal.send_key")
        }

        // Daemon browser commands
        Command::BrowserNavigate { surface, .. } => {
            resolve_surface_ids(
                mux,
                *surface,
                &mut workspace_id,
                &mut workspace_key,
                &mut tab_id,
                &mut pane_id,
                &mut surface_id,
            );
            (ActionKind::Command, "browser", "browser-navigate")
        }
        Command::BrowserBack { surface } => {
            resolve_surface_ids(
                mux,
                *surface,
                &mut workspace_id,
                &mut workspace_key,
                &mut tab_id,
                &mut pane_id,
                &mut surface_id,
            );
            (ActionKind::Command, "browser", "browser-back")
        }
        Command::BrowserForward { surface } => {
            resolve_surface_ids(
                mux,
                *surface,
                &mut workspace_id,
                &mut workspace_key,
                &mut tab_id,
                &mut pane_id,
                &mut surface_id,
            );
            (ActionKind::Command, "browser", "browser-forward")
        }
        Command::BrowserReload { surface } => {
            resolve_surface_ids(
                mux,
                *surface,
                &mut workspace_id,
                &mut workspace_key,
                &mut tab_id,
                &mut pane_id,
                &mut surface_id,
            );
            (ActionKind::Command, "browser", "browser-reload")
        }
        Command::BrowserActivate { surface } => {
            resolve_surface_ids(
                mux,
                *surface,
                &mut workspace_id,
                &mut workspace_key,
                &mut tab_id,
                &mut pane_id,
                &mut surface_id,
            );
            (ActionKind::Focus, "browser", "browser-activate")
        }
        Command::Notify { .. } => (ActionKind::Command, "notification", "notify"),
        _ => return None,
    };

    let actor = origin_gate::connection_actor(mux, client);
    // Avoid misclassifying relayed app commands that lack a MutationRequest as direct user
    // closes when the macOS app already records them in app-actions.jsonl with exact actor.
    if kind == ActionKind::Typing && matches!(actor, Actor::Frontend { .. }) {
        // The macOS app's KeyRouter already records user typing presence with 1s coalescing
        // and secure-input checks; skip duplicate Frontend terminal.send records.
        return None;
    }

    Some(TrackedV12Cmd {
        kind,
        target_kind,
        action_id,
        actor,
        origin,
        workspace_id,
        workspace_key,
        tab_id,
        pane_id,
        surface_id,
        title,
    })
}

pub(super) fn finish(mux: &Mux, mut tracked: TrackedV12Cmd, reply: &Value) {
    if tracked.workspace_key.is_none() {
        tracked.workspace_key = reply.get("key").and_then(Value::as_str).map(str::to_owned);
    }
    if tracked.tab_id.is_none() {
        tracked.tab_id = reply.get("tab_id").and_then(Value::as_str).map(str::to_owned);
    }
    if tracked.pane_id.is_none() {
        tracked.pane_id = reply.get("pane_id").and_then(Value::as_str).map(str::to_owned);
    }
    if tracked.surface_id.is_none() {
        tracked.surface_id =
            reply.get("terminal_id").and_then(Value::as_str).map(str::to_owned).or_else(|| {
                reply.get("surface").and_then(Value::as_u64).map(|id| format!("surface_{id}"))
            });
    }
    mux.action_journal.record_mutation(
        tracked.kind,
        tracked.target_kind,
        tracked.action_id,
        &tracked.actor,
        &tracked.origin,
        tracked.workspace_id,
        tracked.workspace_key,
        tracked.tab_id,
        tracked.pane_id,
        tracked.surface_id,
        tracked.title,
        None,
    );
}

fn resolve_surface_ids(
    mux: &Mux,
    surface: SurfaceId,
    workspace_id: &mut Option<String>,
    workspace_key: &mut Option<String>,
    tab_id: &mut Option<String>,
    pane_id: &mut Option<String>,
    surface_id: &mut Option<String>,
) {
    mux.with_state(|state| {
        *tab_id = state.resource_indexes.tab_ids.get(&surface).map(ToString::to_string);
        *surface_id = state
            .surfaces
            .get(&surface)
            .and_then(|s| s.terminal_public_id())
            .map(|t| t.as_str().to_owned())
            .or_else(|| Some(format!("surface_{surface}")));
        if let Some(pane) = state.pane_of(surface) {
            *pane_id = state.resource_indexes.pane_ids.get(&pane).map(ToString::to_string);
            if let Some((ws_idx, _)) = state.screen_of(pane)
                && let Some(ws) = state.workspaces.get(ws_idx)
            {
                *workspace_id = Some(ws.public_id.to_string());
                *workspace_key = Some(ws.key.clone());
            }
        }
    });
}

fn resolve_pane_ids(
    mux: &Mux,
    pane: PaneId,
    workspace_id: &mut Option<String>,
    workspace_key: &mut Option<String>,
    pane_id: &mut Option<String>,
) {
    mux.with_state(|state| {
        *pane_id = state.resource_indexes.pane_ids.get(&pane).map(ToString::to_string);
        if let Some((ws_idx, _)) = state.screen_of(pane)
            && let Some(ws) = state.workspaces.get(ws_idx)
        {
            *workspace_id = Some(ws.public_id.to_string());
            *workspace_key = Some(ws.key.clone());
        }
    });
}
