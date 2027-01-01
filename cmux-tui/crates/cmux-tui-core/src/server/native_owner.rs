//! A signed Native owner may use the agent carrier without becoming a local
//! connection. Every other command retains the remote entry's original policy.
use super::*;
use crate::server::agent_session_attach::MuxAgentSessionAttachExt;
use crate::server::agent_session_attach::agent_session_start::MuxAgentSessionStartExt;
use crate::server::remote_relay::MuxRemoteRelayExt;
use cmux_link::token::VmKind;
use serde::Deserialize;

#[path = "native_owner_terminal.rs"]
mod terminal;

// Exact names: adding a new local command never makes it remotely callable.
const COMMANDS: &[&str] = &[
    "attach-surface",
    "send",
    "resize-surface",
    "resize-attached-view",
    "set-client-sizing",
    "set-size-policy",
    "set-size-counts",
    "release-attached-view-size",
    "detach-attached-view",
    "snapshot-request",
    "identify",
    "describe-api",
    "api-describe",
    "api-list",
    "api-llms",
    "subscribe",
    "list-workspaces",
    "create-workspace",
    "create-terminal",
    "new-conversation-tab",
    "set-client-info",
    "agent-session-start",
    // The owner's refreshed model credential: owner-Cloud only in its handler.
    "agent-session-credentials",
    "agent-session-trust",
    "agent-session-login",
    "agent-session-login-settings",
    "agent-session-attach",
    "agent-session-events",
    "agent-session-prompt",
    "agent-session-cancel",
    "agent-session-permission",
    "agent-session-detach",
    "agent-session-children",
    "agent-session-fork",
    "agent-session-side",
    "agent-session-media",
    "agent-session-typing",
    "agent-session-view",
    "agent-session-context",
    // A Cloud chat's held guest prompts and its share links: the owner decides and shares on
    // their own machine (cloud multiplayer lane C). `-share-redeem` stays the room bridge's.
    "agent-session-queue-approve",
    "agent-session-queue-decline",
    "agent-session-team-list",
    "agent-session-of",
    "agent-session-share-create",
    "agent-session-share-list",
    "agent-session-share-revoke",
    "agent-session-share-kick",
    "agent-session-share-room",
    "agent-session-share-invite",
    "agent-session-share-invite-chat",
    "agent-session-share-uninvite",
    "agent-session-share-request-approve",
    "agent-session-share-request-decline",
    // The owner's `/btw` on its Cloud chat (`agent-session-btw-v1`): owner-only in its handler.
    "agent-session-btw",
    // The owner's app answers a call an agent in its Cloud chat made (`agent-session-host-call-v1`,
    // cmux#66086). The call itself (`agent-session-host-call`) is this machine's processes' only.
    "agent-session-host-reply",
    "agent-transfer-receive",
    "agent-transfer-write",
    "agent-transfer-finish",
    "agent-transfer-receive-abort",
    "agent-transfer-begin",
    "agent-transfer-read",
    "agent-transfer-commit",
    "agent-transfer-abort",
    "agent-transfer-source",
    "agent-transfer-info",
    "agent-transfer-preflight",
    "agent-transfer-history-ready",
    "agent-transfer-prepare",
    "agent-transfer-stage",
    "agent-transfer-stage-finish",
    "agent-transfer-history-have",
    "agent-transfer-history-export",
    "agent-transfer-history",
    "agent-inventory",
    "agent-inventory-refresh",
    "agent-inventory-watch",
    // The app's terminal theme on connect (`set-default-colors`): the owner's own machine.
    "set-default-colors",
    // The owner's own terminals and layout (`cmux cloud ssh` opens a tab with new-tab, then types into
    // it): the commands the app's terminal panes send. Host administration (shutdown-daemon,
    // apps-*, remote-host-*, pairing, credentials) stays local only.
    "new-tab",
    "new-pane",
    "new-pane-right",
    "new-row",
    "split",
    "close-pane",
    "close-surface",
    "close-tabs",
    "close-terminal",
    "rename-surface",
    "rename-workspace",
    // How the owner's app draws this machine's rows, nothing else: a workspace's sidebar name and
    // a terminal's last line under it.
    "set-workspace-label",
    "set-terminal-tail-pin",
    "rename-pane",
    "set-split-ratio",
    "set-divider-visible",
    "set-viewport-pane-width",
    // The values of `set-split-ratio` and `set-viewport-pane-width` as one change.
    "set-layout-sizes",
    "set-row-heights",
    "undo-layout",
    "zoom-pane",
    "swap-pane",
    "move-tab",
    "set-tab-pinned",
    "read-screen",
    "read-scrollback",
    "terminal-find",
    "send-key",
    "list-terminals",
    "set-attach-visibility",
    "restart-tab",
    "clear-history",
    "terminal-clipboard-reply",
    "terminal-clipboard-subscribe",
    // Shell mode of a chat on this machine (`shell_wire.rs`): the owner's `!` commands run here.
    "shell-run",
    "shell-read",
    "shell-stop",
];

const CAPABILITIES: &[&str] = &[
    VIEW_ATTACHMENT_LEASE_CAPABILITY,
    VIEW_ATTACHMENT_DETACH_CAPABILITY,
    ATTACH_INITIAL_SIZE_CAPABILITY,
    SHARED_SIZING_CAPABILITY,
    "attach-identity-v1",
    terminal_snapshot::TERMINAL_SNAPSHOT_CAPABILITY,
    terminal_snapshot::TERMINAL_SNAPSHOT_HISTORY_CAPABILITY,
    terminal_snapshot::TERMINAL_SNAPSHOT_LOCAL_HISTORY_CAPABILITY,
    WORKSPACE_REGISTRY_CAPABILITY,
    // The app sends `set-workspace-label` and `set-terminal-tail-pin` only where identify lists them.
    capabilities::WORKSPACE_LABEL_CAPABILITY,
    TERMINAL_TAIL_PIN_CAPABILITY,
    // The rest of what the app requires (`DaemonCapability.required`): the commands behind them
    // (`split`, `set-viewport-pane-width`, `undo-layout`) are in COMMANDS. A link that left them out
    // read as a refused daemon, and the app updated the machine on every reconnect, also one already
    // on its own build (2026-11-07: "started but its agent didn't (cmux-tui connection closed: EOF)").
    VIEWPORT_SPLITS_CAPABILITY,
    VIEWPORT_COLUMN_RESIZE_CAPABILITY,
    LAYOUT_UNDO_CAPABILITY,
    LAYOUT_DELTA_CAPABILITY,
    // `set-layout-sizes` is in COMMANDS. The app sends it only where identify lists this name;
    // without it here a resize gesture's values go as single commands, each its own commit.
    LAYOUT_SIZES_BATCH_CAPABILITY,
    // Both ride commands this carrier already admits (`set-divider-visible`, `split`).
    crate::mux::SPLIT_DIVIDER_VISIBILITY_CAPABILITY,
    split_kind::SPLIT_AROUND_CAPABILITY,
    crate::SPLIT_SIZING_POLICY_CAPABILITY,
    crate::CLOSE_SIZING_POLICY_CAPABILITY,
    crate::LAYOUT_REVISION_FENCE_CAPABILITY,
    SESSION_IDENTITY_CAPABILITY,
    TERMINAL_ENV_CAPABILITY,
    TERMINAL_PLACEMENT_ENV_CAPABILITY,
    crate::state::conversation_tabs_store::CONVERSATION_TABS_CAPABILITY,
    crate::state::conversation_tabs_store::AGENT_SESSION_TABS_CAPABILITY,
    conversation_tabs_wire::CONVERSATION_TAB_TRANSACTION_CAPABILITY,
    "machine-identity-v1",
    SCREEN_DEVICE_IDENTITY_CAPABILITY,
    AGENT_PRESENCE_REPLAY_CAPABILITY,
    AGENT_SESSION_ATTACH_CAPABILITY,
    agent_session_attach::AGENT_SESSION_LOGIN_CAPABILITY,
    agent_session_attach::AGENT_SESSION_LOGIN_MACHINE_CAPABILITY,
    agent_session_attach::AGENT_SESSION_LOGIN_SETTINGS_CAPABILITY,
    agent_session_attach::AGENT_SESSION_CONTENT_CAPABILITY,
    AGENT_SESSION_START_CAPABILITY,
    AGENT_SESSION_START_OWNER_CLOUD_CAPABILITY,
    AGENT_SESSION_START_CREDENTIALS_CAPABILITY,
    AGENT_SESSION_START_CODEX_CREDENTIALS_CAPABILITY,
    agent_session_attach::agent_session_start::AGENT_SESSION_START_SUBSCRIPTION_CREDENTIALS_CAPABILITY,
    agent_session_attach::agent_session_start::CREDENTIAL_REATTACH_CAPABILITY,
    agent_session_attach::agent_session_start::BOUND_CREDENTIALS_CAPABILITY,
    agent_session_attach::CREDENTIAL_WITHDRAWAL_CAPABILITY,
    agent_session_attach::agent_session_start::CLAUDE_MACHINE_LOGIN_CAPABILITY,
    agent_session_attach::agent_session_start::CLAUDE_TEAM_ROUTE_CAPABILITY,
    agent_session_attach::agent_session_start::HOSTED_MCP_CAPABILITY,
    // A start with no folder (`agent-session-start`, already admitted): the machine makes
    // `~/chats/<id>`. Without it here the app refuses a no-folder start before sending it.
    AGENT_SESSION_START_NO_CWD_CAPABILITY,
    AGENT_SESSION_TRUST_CAPABILITY,
    AGENT_SESSION_TRUST_VM_KIND_CAPABILITY,
    AGENT_SESSION_START_KEYED_REASON_CAPABILITY,
    AGENT_SESSION_START_VM_KIND_CAPABILITY,
    AGENT_SESSION_START_MODEL_CAPABILITY,
    AGENT_SESSION_START_MODE_CAPABILITY,
    agent_session_attach::AGENT_SESSION_PRESENCE_CAPABILITY,
    agent_session_attach::AGENT_SESSION_ATTENTION_CAPABILITY,
    agent_session_attach::AGENT_SESSION_CONTEXT_CAPABILITY,
    agent_session_attach::AGENT_SESSION_BTW_CAPABILITY,
    agent_session_attach::AGENT_SESSION_HOST_CALL_CAPABILITY,
    agent_session_attach::AGENT_SESSION_PAGE_BYTES_CAPABILITY,
    agent_session_attach::agent_session_children::AGENT_SESSION_CHILDREN_CAPABILITY,
    agent_session_attach::member::AGENT_SESSION_MEMBER_CAPABILITY,
    agent_session_attach::member::AGENT_SESSION_STEER_CAPABILITY,
    agent_session_attach::member::AGENT_SESSION_QUEUE_DECISION_CAPABILITY,
    AGENT_SESSION_FORK_CAPABILITY,
    agent_session_attach::AGENT_SESSION_FORK_LIVE_CAPABILITY,
    agent_session_attach::AGENT_SESSION_SIDE_CAPABILITY,
    agent_transfer::AGENT_TRANSFER_CAPABILITY,
    agent_transfer::AGENT_TRANSFER_VM_KIND_CAPABILITY,
    agent_transfer::AGENT_TRANSFER_CREDENTIALS_CAPABILITY,
    agent_transfer::AGENT_TRANSFER_BUNDLE_FILE_CAPABILITIES[0],
    agent_transfer::AGENT_TRANSFER_BUNDLE_FILE_CAPABILITIES[1],
    agent_transfer::AGENT_TRANSFER_UPLOADS_CAPABILITY,
    agent_transfer::AGENT_TRANSFER_HISTORY_LATER_CAPABILITY,
    agent_transfer::AGENT_TRANSFER_PREFLIGHT_CAPABILITY,
    agent_inventory::CAPABILITY,
    agent_inventory::OWNER_CAPABILITY,
    agent_inventory::REFRESH_CAPABILITY,
    agent_inventory::watch::CAPABILITY,
    agent_inventory::watch::FENCED_CAPABILITY,
    agent_inventory::watch::ADMISSION_CAPABILITY,
    // A Cloud chat's folder copy (`cmux link start-chat copy`, `seed push`, `sync push`) reaches
    // the owner's own machine over this carrier. Its frames pass the entry's `FsGate` and the
    // fs_wire principal check as on the classic entry; only the owner's Native dial may send them
    // (`fs_wire::native_dial_admits`). Listed only while the host serves them (identify's own
    // advertised set is filtered through this list), so a host without the file owner says so.
    crate::fs_ops::FS_CAPABILITY,
    crate::fs_ops::FS_SYMLINK_CAPABILITY,
    crate::fs_ops::FS_WRITE_DEFLATE_CAPABILITY,
    crate::fs_ops::FS_WRITE_ZSTD_CAPABILITY,
    crate::fs_ops::FS_WRITE_NOFOLLOW_CAPABILITY,
    crate::fs_ops::FS_READ_NOFOLLOW_CAPABILITY,
    crate::fs_ops::FS_WATCH_CAPABILITY,
    crate::git_seed::GIT_SEED_CAPABILITY,
    crate::git_seed::GIT_SEED_EXPORT_CAPABILITY,
    crate::git_seed::GIT_SEED_HOLD_CAPABILITY,
    crate::git_seed::GIT_SEED_CARRY_CAPABILITY,
    crate::git_seed::GIT_SEED_BORROW_CAPABILITY,
    crate::blob_fetch::BLOB_FETCH_CAPABILITY,
    // A projected folder on the owner's own machine: its stream dial passes
    // `fs_wire::remote_dial_admits` for the owner's Native dial only.
    crate::projection::PROJECTION_CAPABILITY,
    // An AutoCloud chat's live folder sync (`sync.live`): a data frame, owner's dial only.
    crate::live_sync::CAPABILITY,
    crate::shell_runs::CAPABILITY,
];

/// Whether identify on this carrier lists `capability` (tests read the policy through this).
#[cfg(test)]
pub(super) fn commands() -> &'static [&'static str] {
    COMMANDS
}

#[cfg(test)]
pub(super) fn carries(capability: &str) -> bool {
    CAPABILITIES.contains(&capability)
}

pub(super) fn admits(frame: &str) -> bool {
    let Ok(Value::Object(fields)) = serde_json::from_str::<Value>(frame) else { return false };
    !fields.contains_key("protocol")
        && fields.get("cmd").and_then(Value::as_str).is_some_and(|cmd| {
            COMMANDS.contains(&cmd)
                && (cmd != "set-size-policy" || terminal::latest_policy_frame(&fields))
        })
}

/// A trait, not `impl Mux`, so it can leave `Mux`'s crate (RFD 0174 step 5c).
pub(crate) trait MuxNativeOwnerExt {
    /// Signed connection metadata only; no request or local guest marker can
    /// manufacture this authority. Revocation and host policy are read again
    /// on every request, including read/attach/transfer continuation requests.
    fn is_native_agent_owner(&self, client: u64) -> bool;
    fn agent_carrier_allowed(&self, client: u64) -> bool;
}

impl MuxNativeOwnerExt for Mux {
    fn is_native_agent_owner(&self, client: u64) -> bool {
        let signed_owner = self.control_clients().state.lock().ok().is_some_and(|state| {
            state.clients.get(&client).is_some_and(|record| {
                matches!(record.transport, ClientTransport::Remote)
                    && record.native_vm_kind == Some(Some(VmKind::Owner))
            })
        });
        signed_owner
            && matches!(self.frame_principal(client), Some(remote_relay::Principal::Remote(_)))
            && self.agent_host_gate(client, None).is_ok()
    }

    fn agent_carrier_allowed(&self, client: u64) -> bool {
        (self.control_clients().is_unix(client) && !self.is_remote_client(client))
            || self.is_native_agent_owner(client)
    }
}

/// Called only on the remote dispatch path. A denied Native owner request
/// falls back to the original remote policy, never to unrestricted local dispatch.
pub(super) fn try_handle(
    mux: &Arc<Mux>,
    client: u64,
    message: &str,
    writer: &MessageWriter,
) -> Option<bool> {
    if !admits(message) || !mux.is_native_agent_owner(client) {
        return None;
    }
    let mut fields = serde_json::from_str::<serde_json::Map<String, Value>>(message).ok()?;
    let command = fields.remove("cmd")?.as_str()?.to_owned();
    let id = fields.remove("id");
    if command == "identify" || command == "set-client-info" {
        let result = handshake(mux, client, &command, Value::Object(fields));
        let response = match result {
            Ok(data) => json!({"id": id, "ok": true, "data": data}),
            Err(_) => remote_relay::refusal(message, "remote_denied"),
        };
        return Some(writer.send_control(&response).is_ok());
    }
    if let Ok(request) = serde_json::from_str::<Request>(message)
        && raw_command(mux, client, &request.cmd)
    {
        return Some(handle_request(mux, client, request, writer));
    }
    if command == "agent-session-team-list" {
        let data = agent_session_attach::member::team_list(mux, client);
        return Some(writer.send_control(&json!({"id": id, "ok": true, "data": data})).is_ok());
    }
    agent_session_attach::try_handle(mux, client, message, writer)
        .or_else(|| agent_transfer::try_handle(mux, client, message, writer))
        .or_else(|| agent_inventory::try_handle(mux, client, message, writer))
        .or_else(|| agent_inventory::watch::try_handle(mux, client, message, writer))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Identify {
    #[serde(default)]
    machine_metadata: bool,
    #[serde(default)]
    revisions: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ClientInfo {
    name: Option<String>,
    kind: Option<String>,
    capabilities: Option<Vec<String>>,
    // The app sends these display hints; neither changes the stamped identity.
    #[serde(rename = "device_kind")]
    _device_kind: Option<String>,
    #[serde(rename = "device_name")]
    _device_name: Option<String>,
}

fn handshake(mux: &Arc<Mux>, client: u64, command: &str, fields: Value) -> anyhow::Result<Value> {
    if command == "identify" {
        let params: Identify = serde_json::from_value(fields)?;
        let mut identity =
            identify_reply::identify(mux, params.machine_metadata, params.revisions)?;
        let capabilities = json!(
            identify_capabilities(mux)
                .into_iter()
                .filter(|cap| CAPABILITIES.contains(cap)
                    || mux.endpoint_start_harnesses().contains(cap))
                .collect::<Vec<_>>()
        );
        if let Some(fields) = identity.as_object_mut() {
            fields.insert("capabilities".into(), capabilities);
        }
        return Ok(identity);
    }
    let params: ClientInfo = serde_json::from_value(fields)?;
    // Frontends advertise their full vocabulary. Retain only this carrier
    // vocabulary: a capability declaration never grants another command.
    let capabilities = params
        .capabilities
        .map(|caps| caps.into_iter().filter(|cap| CAPABILITIES.contains(&cap.as_str())).collect());
    mux.control_clients().set_info(client, params.name, params.kind, capabilities)?;
    Ok(json!({}))
}

/// The only raw commands that may reach existing generic command handlers.
/// This is checked both before routing and again by the remote interceptor.
pub(super) fn raw_command(mux: &Mux, client: u64, command: &Command) -> bool {
    match command {
        Command::Subscribe { surface: None, .. }
        | Command::ListWorkspaces { .. }
        | Command::CreateWorkspace { .. }
        | Command::CreateTerminal { .. }
        | Command::SetDefaultColors { .. }
        | Command::NewTab { .. }
        | Command::NewPane { .. }
        | Command::NewPaneRight { .. }
        | Command::NewRow { .. }
        | Command::Split { .. }
        | Command::ClosePane { .. }
        | Command::CloseSurface { .. }
        | Command::CloseTabs { .. }
        | Command::CloseTerminal { .. }
        | Command::RenameSurface { .. }
        | Command::RenameWorkspace { .. }
        | Command::SetWorkspaceLabel { .. }
        | Command::SetTerminalTailPin { .. }
        | Command::RenamePane { .. }
        | Command::SetSplitRatio { .. }
        | Command::SetDividerVisible { .. }
        | Command::SetViewportPaneWidth { .. }
        | Command::SetLayoutSizes { .. }
        | Command::SetRowHeights { .. }
        | Command::UndoLayout { .. }
        | Command::ZoomPane { .. }
        | Command::SwapPane { .. }
        | Command::MoveTab { .. }
        | Command::SetTabPinned { .. }
        | Command::ReadScreen { .. }
        | Command::ReadScrollback { .. }
        | Command::TerminalFind { .. }
        | Command::SendKey { .. }
        | Command::ListTerminals
        | Command::SetAttachVisibility { .. }
        | Command::RestartTab { .. }
        | Command::ClearHistory { .. }
        | Command::TerminalClipboardReply { .. }
        | Command::TerminalClipboardSubscribe { .. }
        | Command::ShellRun(_)
        | Command::ShellRead(_)
        | Command::ShellStop(_) => true,
        Command::NewConversationTab(params) => params.native_agent_tab(mux),
        _ => terminal::allows(mux, client, command),
    }
}

#[cfg(test)]
#[path = "native_owner_fork_admission_tests.rs"]
mod fork_admission_tests;
