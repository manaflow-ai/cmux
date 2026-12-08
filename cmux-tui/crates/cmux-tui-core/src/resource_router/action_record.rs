//! Records v2 protocol lifecycle and agent/user mutations into `Mux::action_journal`.
//!
//! Privacy invariant: terminal and browser input operations (`terminal.input.*`,
//! `browser.input.*`) record ONLY who sent input to which surface/tab and when —
//! never typed text, keystrokes, or form payloads.

use serde_json::Value;

use crate::Mux;
use crate::action_journal::ActionKind;
use crate::resource::ResourceOperation;
use crate::workspace_registry::Actor;

use super::ParsedResourceRequest;

pub(super) struct TrackedV2Op {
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
    detail: Option<String>,
}

pub(super) fn begin(mux: &Mux, request: &ParsedResourceRequest) -> Option<TrackedV2Op> {
    let op = request.envelope.operation;
    let (kind, target_kind) = match op {
        // Workspaces
        ResourceOperation::WorkspaceCreate
        | ResourceOperation::WorkspaceEnsureHome
        | ResourceOperation::WorkspaceEnsureApp => (ActionKind::Open, "workspace"),
        ResourceOperation::WorkspaceClose => (ActionKind::Close, "workspace"),
        ResourceOperation::WorkspaceRename => (ActionKind::Rename, "workspace"),
        ResourceOperation::WorkspaceMove => (ActionKind::Move, "workspace"),
        ResourceOperation::WorkspaceFocus => (ActionKind::Focus, "workspace"),
        ResourceOperation::WorkspaceLayoutApply | ResourceOperation::WorkspaceRun => {
            (ActionKind::Command, "workspace")
        }
        // Screens
        ResourceOperation::ScreenCreate => (ActionKind::Open, "screen"),
        ResourceOperation::ScreenClose => (ActionKind::Close, "screen"),
        ResourceOperation::ScreenRename => (ActionKind::Rename, "screen"),
        ResourceOperation::ScreenFocus => (ActionKind::Focus, "screen"),
        ResourceOperation::ScreenLayoutUndo => (ActionKind::Command, "screen"),
        // Tabs
        ResourceOperation::TabCreateTerminal | ResourceOperation::TabCreateBrowser => {
            (ActionKind::Open, "tab")
        }
        ResourceOperation::TabClose => (ActionKind::Close, "tab"),
        ResourceOperation::TabRename => (ActionKind::Rename, "tab"),
        ResourceOperation::TabMove => (ActionKind::Move, "tab"),
        ResourceOperation::TabFocus => (ActionKind::Focus, "tab"),
        ResourceOperation::TabPin => (ActionKind::Pin, "tab"),
        ResourceOperation::TabUnpin => (ActionKind::Unpin, "tab"),
        // Panes
        ResourceOperation::PaneCreate | ResourceOperation::PaneSplit => (ActionKind::Split, "pane"),
        ResourceOperation::PaneClose => (ActionKind::Close, "pane"),
        ResourceOperation::PaneRename => (ActionKind::Rename, "pane"),
        ResourceOperation::PaneFocus | ResourceOperation::PaneFocusDirection => {
            (ActionKind::Focus, "pane")
        }
        ResourceOperation::PaneSwap
        | ResourceOperation::PaneMove
        | ResourceOperation::ColumnUpdate => (ActionKind::Move, "pane"),
        ResourceOperation::PaneZoom | ResourceOperation::PaneRun => (ActionKind::Command, "pane"),
        // Terminals (privacy: input records surface + actor only, never payload)
        ResourceOperation::TerminalClose => (ActionKind::Close, "terminal"),
        ResourceOperation::TerminalMove | ResourceOperation::TerminalProject => {
            (ActionKind::Move, "terminal")
        }
        ResourceOperation::TerminalInputWrite | ResourceOperation::TerminalInputKeys => {
            (ActionKind::Typing, "surface")
        }
        // Daemon-hosted browser (privacy: input records surface + actor only, never payload)
        ResourceOperation::BrowserClose => (ActionKind::Close, "browser"),
        ResourceOperation::BrowserActivate => (ActionKind::Focus, "browser"),
        ResourceOperation::BrowserInputMouse => (ActionKind::Click, "browser"),
        ResourceOperation::BrowserInputKey | ResourceOperation::BrowserInputText => {
            (ActionKind::Typing, "browser")
        }
        ResourceOperation::BrowserNavigate
        | ResourceOperation::BrowserBack
        | ResourceOperation::BrowserForward
        | ResourceOperation::BrowserReload => (ActionKind::Command, "browser"),
        // Sidebar
        ResourceOperation::SidebarMove => (ActionKind::Move, "sidebar"),
        ResourceOperation::SidebarPin => (ActionKind::Pin, "sidebar"),
        ResourceOperation::SidebarUnpin => (ActionKind::Unpin, "sidebar"),
        ResourceOperation::SidebarItemAdd => (ActionKind::Open, "sidebar"),
        ResourceOperation::SidebarItemRemove => (ActionKind::Close, "sidebar"),
        // Settings, keybindings, notifications, chief, agent messaging
        ResourceOperation::SettingsSet
        | ResourceOperation::SettingsReset
        | ResourceOperation::SettingsResetAll
        | ResourceOperation::SettingsEdit
        | ResourceOperation::SettingsUndo
        | ResourceOperation::SettingsRestore
        | ResourceOperation::SettingsResetGroup => (ActionKind::Command, "settings"),
        ResourceOperation::KeybindingsSet
        | ResourceOperation::KeybindingsRemove
        | ResourceOperation::KeybindingsReset => (ActionKind::Command, "keybindings"),
        ResourceOperation::NotificationCreate => (ActionKind::Command, "notification"),
        ResourceOperation::ChiefStop
        | ResourceOperation::ChiefContinue
        | ResourceOperation::ChiefRetry => (ActionKind::Command, "chief"),
        ResourceOperation::AgentMessageSend => (ActionKind::Command, "agent"),
        ResourceOperation::ConversationSend => (ActionKind::Command, "chat"),
        _ => return None,
    };

    let params = &request.envelope.params;
    let workspace_id = params.get("workspace").and_then(Value::as_str).map(str::to_owned);
    let tab_id = params.get("tab").and_then(Value::as_str).map(str::to_owned);
    let pane_id = params.get("pane").and_then(Value::as_str).map(str::to_owned);
    let surface_id = params
        .get("terminal")
        .or_else(|| params.get("browser"))
        .or_else(|| params.get("surface"))
        .and_then(Value::as_str)
        .map(str::to_owned);
    // Privacy: never capture title/name for typing/input ops.
    let title = if kind == ActionKind::Typing {
        None
    } else {
        params
            .get("name")
            .or_else(|| params.get("title"))
            .and_then(Value::as_str)
            .map(str::to_owned)
    };

    let (resolved_ws_id, workspace_key) = if workspace_id.is_some() || tab_id.is_some() {
        mux.with_state(|state| {
            if let Some(ws_str) = workspace_id.as_deref()
                && let Some(ws) = state.workspaces.iter().find(|w| w.public_id.as_str() == ws_str)
            {
                return (Some(ws.public_id.to_string()), Some(ws.key.clone()));
            }
            if let Some(tab_str) = tab_id.as_deref()
                && let Some((sid, _)) =
                    state.resource_indexes.tab_ids.iter().find(|(_, id)| id.as_str() == tab_str)
                && let Some(pane) = state.pane_of(*sid)
                && let Some((ws_idx, _)) = state.screen_of(pane)
                && let Some(ws) = state.workspaces.get(ws_idx)
            {
                return (Some(ws.public_id.to_string()), Some(ws.key.clone()));
            }
            (workspace_id.clone(), None)
        })
    } else {
        (None, None)
    };

    let origin = request
        .envelope
        .origin
        .as_ref()
        .map(|claim| claim.claim.wire_name().to_owned())
        .unwrap_or_default();

    let detail = if op == ResourceOperation::ConversationSend {
        params
            .get("conversation")
            .or_else(|| params.get("conversation_id"))
            .and_then(Value::as_str)
            .map(|id| format!("conversation={id}"))
    } else {
        None
    };

    Some(TrackedV2Op {
        kind,
        target_kind,
        action_id: op.wire_name(),
        actor: request.actor.clone(),
        origin,
        workspace_id: resolved_ws_id,
        workspace_key,
        tab_id,
        pane_id,
        surface_id,
        title,
        detail,
    })
}

pub(super) fn finish(mux: &Mux, mut tracked: TrackedV2Op, outcome: &Value) {
    if tracked.workspace_id.is_none() {
        tracked.workspace_id = outcome
            .pointer("/workspace/id")
            .or_else(|| outcome.get("workspace"))
            .and_then(Value::as_str)
            .map(str::to_owned);
    }
    if tracked.workspace_key.is_none()
        && let Some(ws_id) = tracked.workspace_id.as_deref()
    {
        tracked.workspace_key = mux.with_state(|state| {
            state.workspaces.iter().find(|w| w.public_id.as_str() == ws_id).map(|w| w.key.clone())
        });
    }
    if tracked.tab_id.is_none() {
        tracked.tab_id = outcome
            .pointer("/tab/id")
            .or_else(|| outcome.get("tab"))
            .and_then(Value::as_str)
            .map(str::to_owned);
    }
    if tracked.pane_id.is_none() {
        tracked.pane_id = outcome
            .pointer("/pane/id")
            .or_else(|| outcome.get("pane"))
            .and_then(Value::as_str)
            .map(str::to_owned);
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
        tracked.detail,
    );
}
