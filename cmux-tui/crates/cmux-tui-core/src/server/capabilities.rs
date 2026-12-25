//! The capabilities `identify` advertises: the static set this daemon
//! always serves, plus the ones a binary installs at startup.

use super::*;
#[cfg(unix)]
use crate::server::agent_session_attach::MuxAgentSessionAttachExt;
#[cfg(unix)]
use crate::server::agent_transfer::MuxAgentTransferExt;
#[cfg(unix)]
use crate::server::agent_transfer::agent_update::MuxAgentUpdateExt;
use crate::server::page_listener::MuxPageListenerExt;

/// The name a frontend's sidebar row shows for a workspace (its resolved auto-name: the front
/// tab's chat, page or terminal title while the workspace keeps its default name):
/// `set-workspace-label` and the `label` workspace field (mux/workspace_label.rs). In memory
/// only; other clients (the iPhone app) show it as the workspace's name.
pub const WORKSPACE_LABEL_CAPABILITY: &str = "workspace-label-v1";

/// `tab.create_browser` takes `after`: a tab of the target pane the new tab goes right after
/// (mux/browser_tab_create.rs). The CLI sends it only to a daemon that says so.
pub const TAB_CREATE_BROWSER_AFTER_CAPABILITY: &str = "tab-create-browser-after-v1";

/// `tab.create_terminal` takes `after`, as `tab.create_browser` does: a tab of the target pane
/// the new terminal goes right after (mux/resource_topology/terminal_tab_attach.rs). The CLI
/// and MCP send it only to a daemon that says so.
pub const TAB_CREATE_TERMINAL_AFTER_CAPABILITY: &str = "tab-create-terminal-after-v1";

/// Verified app registrations may include the `agent_cli` family.
#[cfg(unix)]
const AGENT_CLI_APP_PROVIDER_CAPABILITY: &str = "agent-cli-app-provider-v1";

/// A personal workspace's own remote-localhost choice: `remote_localhost`
/// on `set-personal-workspace` and the personal workspace rows.
pub const PERSONAL_REMOTE_LOCALHOST_CAPABILITY: &str = "personal-remote-localhost-v1";

/// A pinned column may be a screen's only column (the Home dock with nothing
/// beside it): `move-tab-to-column` with a pinned `dock` makes it from a
/// screen's only tab without a `respawn`, and closing the last column beside
/// it leaves the pinned column alone instead of being refused.
pub const PINNED_DOCK_ALONE_CAPABILITY: &str = "pinned-dock-alone-v1";

/// Split Down (`split` / `pane.split` toward `down`) of a pane in the agent
/// chat dock adds a pane below it in the dock, as classic cmux's Cmd-Shift-D
/// does (#29848); every other new pane there is still refused with
/// `dock-column-agent-chat`.
pub const DOCK_COLUMN_SPLIT_DOWN_CAPABILITY: &str = "dock-column-split-down-v1";

/// A tab dropped under the chat of the agent chat dock (`move-tab-to-split`
/// toward the bottom of a pane there, or the top of a pane below the chat)
/// adds its pane to the dock, as Split Down does (#78918); the chat stays the
/// dock's top pane, and Home's pinned dock still takes no pane.
pub const DOCK_COLUMN_DROP_SPLIT_CAPABILITY: &str = "dock-column-drop-split-v1";

/// `identify`'s capabilities: [`always_identified`] plus `cloud-conversations-v1`
/// and `cloud-lease-app-only-v1` when the binary installed a cloud transport, `history-search-v1` when it
/// installed the search index,
/// `terminal-reaper-active-v1` while the unplaced-terminal reaper runs, and
/// `daemon-build-v1` when the binary installed its build identity.
pub(super) fn identify_capabilities(mux: &Mux) -> Vec<&'static str> {
    let mut capabilities = always_identified();
    if mux.cloud_conversations().is_some() {
        capabilities.push(cloud_conversations::CAPABILITY);
        capabilities.push(cloud_conversations::APP_ONLY_LEASE_CAPABILITY);
        capabilities.push(cloud_conversations::WS_CLOUD_CAPABILITY);
        capabilities.push(cloud_conversations::CLOUD_RUNS_CAPABILITY);
        capabilities.push(cloud_conversations::CLOUD_LIVE_CAPABILITY);
        capabilities.push(cloud_conversations::CLOUD_TYPING_CAPABILITY);
        capabilities.push(cloud_conversations::CLOUD_PRESENCE_CAPABILITY);
        capabilities.push(cloud_attachments::CAPABILITY);
        capabilities.push(cloud_conversations::SELFHOST_CAPABILITY);
        capabilities.push("cloud-environments-v1");
        capabilities.push("vault-env-v1");
    }
    if mux.host_replica().is_some_and(|replica| replica.running()) {
        capabilities.push(cloud_host_replica::CAPABILITY);
    }
    if mux.serves_ws_listen() {
        capabilities.push(WS_LISTEN_CAPABILITY);
        capabilities.push(WS_LISTEN_ORIGINS_CAPABILITY);
    }
    if mux.history_search().is_some() {
        capabilities.push(history_search::HISTORY_SEARCH_CAPABILITY);
    }
    #[cfg(unix)]
    if mux.serves_agent_session_attach() {
        capabilities.push(AGENT_SESSION_ATTACH_CAPABILITY);
        capabilities.push(agent_session_attach::AGENT_SESSION_CONTENT_CAPABILITY);
        capabilities.push(AGENT_SESSION_FORK_CAPABILITY);
        capabilities.push(agent_session_attach::AGENT_SESSION_FORK_LIVE_CAPABILITY);
        capabilities.push(agent_session_attach::AGENT_SESSION_SIDE_CAPABILITY);
        capabilities.push(agent_session_attach::AGENT_SESSION_PRESENCE_CAPABILITY);
        capabilities.push(agent_session_attach::AGENT_SESSION_ATTENTION_CAPABILITY);
        capabilities.push(agent_session_attach::AGENT_SESSION_SETTINGS_CAPABILITY);
        capabilities.push(agent_session_attach::AGENT_SESSION_LOGIN_CAPABILITY);
        capabilities.push(agent_session_attach::AGENT_SESSION_SHARE_EVENTS_CAPABILITY);
        capabilities.push(agent_session_attach::AGENT_SESSION_LOGIN_MACHINE_CAPABILITY);
        // Advertised like login-machine; the handler refuses anything but the owner's Cloud machine.
        capabilities.push(agent_session_attach::AGENT_SESSION_LOGIN_SETTINGS_CAPABILITY);
        capabilities.push(agent_session_attach::AGENT_SESSION_CONTEXT_CAPABILITY);
        capabilities.push(agent_session_attach::member::AGENT_SESSION_STEER_CAPABILITY);
        capabilities.push(agent_session_attach::member::AGENT_SESSION_QUEUE_DECISION_CAPABILITY);
        capabilities.push(agent_session_attach::member::AGENT_SESSION_MEMBER_CAPABILITY);
        capabilities.push(agent_session_attach::AGENT_SESSION_BTW_CAPABILITY);
        capabilities.push(agent_session_attach::AGENT_SESSION_HOST_CALL_CAPABILITY);
        capabilities.push(agent_session_attach::AGENT_SESSION_PAGE_BYTES_CAPABILITY);
        capabilities.push(agent_inventory::CAPABILITY);
        capabilities.push(agent_inventory::OWNER_CAPABILITY);
        capabilities.push(agent_inventory::REFRESH_CAPABILITY);
        capabilities.push(agent_inventory::watch::CAPABILITY);
        capabilities.push(agent_inventory::watch::FENCED_CAPABILITY);
        capabilities.push(agent_inventory::watch::ADMISSION_CAPABILITY);
        capabilities
            .push(agent_session_attach::agent_session_observe::AGENT_SESSION_OBSERVE_CAPABILITY);
        capabilities
            .push(agent_session_attach::agent_session_children::AGENT_SESSION_CHILDREN_CAPABILITY);
    }
    #[cfg(unix)]
    if mux.serves_agent_session_start() {
        capabilities.push(AGENT_SESSION_START_CAPABILITY);
        capabilities.push(
            agent_session_attach::agent_session_start::AGENT_SESSION_START_APP_TAB_CAPABILITY,
        );
        capabilities.push(AGENT_SESSION_START_NO_CWD_CAPABILITY);
        capabilities.push(AGENT_SESSION_TRUST_CAPABILITY);
        capabilities.push(AGENT_SESSION_TRUST_VM_KIND_CAPABILITY);
        capabilities.push(
            agent_session_attach::agent_session_trust::AGENT_SESSION_TRUST_APP_TAB_CAPABILITY,
        );
        capabilities.push(AGENT_SESSION_FOLDERS_CAPABILITY);
        capabilities.push(AGENT_SESSION_START_KEYED_REASON_CAPABILITY);
        capabilities.push(AGENT_SESSION_START_VM_KIND_CAPABILITY);
        capabilities.push(agent_session_attach::agent_session_start::CLAUDE_TEAM_ROUTE_CAPABILITY);
        capabilities.push(AGENT_SESSION_START_MODEL_CAPABILITY);
        // The start takes `permission_mode` wherever it is served; only a start on the caller's
        // own Cloud VM acts on it (agent_session_start.rs `start_policy`).
        capabilities.push(AGENT_SESSION_START_PERMISSION_MODE_CAPABILITY);
        capabilities.push(AGENT_SESSION_START_MODE_CAPABILITY);
        // A phone's channel (hostd's `cloud-acpmux`) is enforced here: the carrier's signed
        // owner role (carrier_role.rs), the phone floor on its start (agent_session_start.rs)
        // and on every prompt (acpmux, `via: cloud-mobile`), and the adapter's commands only
        // (phone_carrier.rs). cmux-next-ios/SECURITY.md, hq#8003.
        capabilities.push(agent_session_attach::CLOUD_MOBILE_CHAT_CAPABILITY);
    }
    #[cfg(unix)]
    if mux.serves_owner_cloud_start() {
        capabilities.push(AGENT_SESSION_START_OWNER_CLOUD_CAPABILITY);
        // The owner's model credential with the start and its refresh (agent_session_start.rs).
        capabilities.push(AGENT_SESSION_START_CREDENTIALS_CAPABILITY);
        capabilities.push(AGENT_SESSION_START_ENDPOINT_CREDENTIALS_CAPABILITY);
        capabilities
            .push(agent_session_attach::agent_session_start::CLAUDE_MACHINE_LOGIN_CAPABILITY);
        capabilities
            .push(agent_session_attach::agent_session_start::CREDENTIAL_REATTACH_CAPABILITY);
        // The person's hosted MCP pick, applied on their own Cloud VM only (agent_session_start.rs).
        capabilities.push(agent_session_attach::agent_session_start::HOSTED_MCP_CAPABILITY);
        capabilities.push(agent_session_attach::agent_session_start::BOUND_CREDENTIALS_CAPABILITY);
        capabilities.push(agent_session_attach::CREDENTIAL_WITHDRAWAL_CAPABILITY);
        // A Codex credential's provider reaches app-server (acpmux agent_credentials.rs, cmux#45774).
        capabilities.push(AGENT_SESSION_START_CODEX_CREDENTIALS_CAPABILITY);
        capabilities.extend_from_slice(mux.endpoint_start_harnesses());
        // The owner's coming start warmed ahead (agent_session_prewarm.rs, cmux#45953).
        capabilities.push(AGENT_SESSION_PREWARM_CAPABILITY);
        // With the start's Claude auth choice, which keys the warmed agent (agent_session_prewarm.rs).
        capabilities.push(
            agent_session_attach::agent_session_start::AGENT_SESSION_PREWARM_CLAUDE_AUTH_CAPABILITY,
        );
        // With the copied folder's trust recorded on the same call (agent_session_prewarm.rs).
        capabilities.push(
            agent_session_attach::agent_session_start::AGENT_SESSION_PREWARM_TRUST_CAPABILITY,
        );
        // Before the chat tab exists, keyed by workspace_key for an explicit folder (agent_session_prewarm.rs).
        capabilities.push(
            agent_session_attach::agent_session_start::prewarm::AGENT_SESSION_PREWARM_EARLY_CAPABILITY,
        );
        // With no folder, the chat's own `~/chats/<id>` (agent_session_prewarm.rs).
        if agent_session_attach::chat_folder_prewarm_on() {
            capabilities.push(AGENT_SESSION_PREWARM_CHAT_FOLDER_CAPABILITY);
        }
    }
    #[cfg(unix)]
    if mux.serves_agent_update() {
        capabilities.push(agent_transfer::agent_update::AGENT_UPDATE_CAPABILITY);
        capabilities.push(agent_transfer::agent_update::AGENT_UPDATE_OWNER_CAPABILITY);
    }
    #[cfg(unix)]
    if mux.serves_agent_transfer() {
        capabilities.push(agent_transfer::AGENT_TRANSFER_CAPABILITY);
        capabilities.push(agent_transfer::AGENT_TRANSFER_VM_KIND_CAPABILITY);
        capabilities.push(agent_transfer::AGENT_TRANSFER_CONTINUES_CAPABILITY);
        capabilities.push(agent_transfer::AGENT_TRANSFER_CREDENTIALS_CAPABILITY);
        capabilities.push(agent_transfer::AGENT_TRANSFER_BEGIN_TOKEN_CAPABILITY);
        capabilities.push(agent_transfer::AGENT_TRANSFER_TOOL_BOUNDARY_CAPABILITY);
        capabilities.push(agent_transfer::AGENT_TRANSFER_SHARES_CAPABILITY);
        capabilities.extend_from_slice(agent_transfer::AGENT_TRANSFER_BUNDLE_FILE_CAPABILITIES);
        capabilities.push(agent_transfer::AGENT_TRANSFER_HISTORY_LATER_CAPABILITY);
        capabilities.push(agent_transfer::AGENT_TRANSFER_PREFLIGHT_CAPABILITY);
    }
    #[cfg(unix)]
    if mux.on_cloud_host() {
        capabilities.push(agent_transfer::access_requests::ACCESS_REQUEST_CAPABILITY);
        capabilities.push(agent_transfer::chat_folders::CHAT_FOLDER_CAPABILITY);
    }
    if mux.terminal_reaper_advertised() {
        capabilities.push(TERMINAL_REAPER_ACTIVE_CAPABILITY);
    }
    if daemon_build::installed() {
        capabilities.push(DAEMON_BUILD_CAPABILITY);
    }
    if crate::chief_brains::taken().is_some() {
        capabilities.push(chief_control::CAPABILITY);
    }
    #[cfg(unix)]
    if crate::chief_brains::configured_home().is_some() || chief_inspect::tools_socket().is_some() {
        capabilities.push(chief_work::CAPABILITY);
    }
    #[cfg(debug_assertions)]
    capabilities
        .retain(|capability| !test_hidden_capabilities().iter().any(|hidden| hidden == capability));
    capabilities
}

/// What `identify` advertises on every daemon this binary starts here, however
/// it was started: the static set plus the ones it always adds on this
/// platform. The ones that depend on what the daemon installs at startup
/// (cloud transport, WebSocket listener, search index, agent sessions, the
/// reaper, build identity, a Chief) are [`identify_capabilities`]'s alone.
pub(super) fn always_identified() -> Vec<&'static str> {
    let mut capabilities = advertised_capabilities(cfg!(unix));
    capabilities.push("machine-identity-v1");
    capabilities.push(cmd_server::describe_api::API_DESCRIBE_CAPABILITY);
    capabilities.push(cmd_server::api_list::API_LIST_CAPABILITY);
    // Receipts can outlive the acpmux configuration that prepared them.
    #[cfg(unix)]
    capabilities.push(agent_cli_job::CAPABILITY);
    #[cfg(unix)]
    capabilities.push(agent_cli_job::RESOLVE_CAPABILITY);
    #[cfg(unix)]
    capabilities.push(agent_cli_intents::CAPABILITY);
    #[cfg(unix)]
    capabilities.push(mobile_chat::CLOUD_CHAT_RELAY_CAPABILITY);
    capabilities.push(activity::CAPABILITY);
    capabilities.push(activity::ECHO_CAPABILITY);
    capabilities.push(page_credential::PAGE_CREDENTIAL_CAPABILITY);
    capabilities.push(page_credential::SCOPED_PAGE_CREDENTIAL_CAPABILITY);
    #[cfg(unix)]
    capabilities.push(tab_restart::CAPABILITY);
    #[cfg(unix)]
    capabilities.push(tab_restart::KEPT_LAYOUT_CAPABILITY);
    #[cfg(unix)]
    capabilities.push(tab_park::CAPABILITY);
    #[cfg(unix)]
    capabilities.push(AGENT_CLI_APP_PROVIDER_CAPABILITY);
    #[cfg(unix)]
    capabilities.push(crate::apps::AGENT_INVENTORY_INVALIDATION_CAPABILITY);
    #[cfg(unix)]
    capabilities.push(crate::apps::PROVIDER_CHANGED_CAPABILITY);
    #[cfg(unix)]
    capabilities.push(client_registry::machine_catalog::CAPABILITY);
    #[cfg(unix)]
    capabilities.push(cloud_api::CAPABILITY);
    capabilities
}

/// `cmux-tui __daemon-capabilities [--json]`: `always_identified`, sorted, with no
/// daemon running. Every daemon this binary starts beside the same files (the
/// app bundle's `bin/`, where `apps-v1` follows `cmux-app-host`) advertises at
/// least these in `identify`. The app bundle records them in
/// `Contents/Resources/bin/daemon-capabilities.json`
/// (scripts/cmux-next/write-daemon-capabilities.sh) for the web pages, which
/// update apart from the app.
pub fn static_capabilities() -> Vec<&'static str> {
    let mut capabilities = always_identified();
    capabilities.sort_unstable();
    capabilities.dedup();
    capabilities
}

/// Test seam, debug builds only: `CMUX_TEST_DAEMON_HIDE_CAPABILITIES` (a
/// comma list, read once) names capabilities `identify` leaves out, so a
/// journey can stand this daemon in for an older build that lacks them
/// (cmux link's machine gate, cx-rppd.13). Release builds advertise all.
#[cfg(debug_assertions)]
fn test_hidden_capabilities() -> &'static [String] {
    static HIDDEN: std::sync::OnceLock<Vec<String>> = std::sync::OnceLock::new();
    HIDDEN.get_or_init(|| {
        std::env::var("CMUX_TEST_DAEMON_HIDE_CAPABILITIES")
            .unwrap_or_default()
            .split(',')
            .map(str::trim)
            .filter(|name| !name.is_empty())
            .map(str::to_owned)
            .collect()
    })
}

/// cx-3r9mt: the daemon capabilities this build serves on any machine, for
/// the remote update rule (`cmux_remote::update_need`, `remote-probe`'s
/// `daemon_capabilities`). The static set without the ones a host decides
/// (apps, file ops, browser runtime, image paste, the clear-history fallback,
/// and every capability `identify` adds at runtime), so the same source gives
/// the same set on a Mac, a Linux machine and Windows. A capability never
/// leaves this set once shipped (keep a retired name listed): a build without
/// it is not comparable with older ones, which stops their automatic updates.
pub fn build_capabilities() -> Vec<&'static str> {
    let host_dependent = [crate::apps::CAPABILITY, crate::apps::CANCEL_REQUEST_CAPABILITY];
    let mut capabilities = advertised_capabilities(false);
    capabilities.retain(|capability| !host_dependent.contains(capability));
    #[cfg(unix)]
    capabilities.retain(|capability| {
        *capability != crate::fs_ops::FS_CAPABILITY
            && *capability != crate::fs_ops::FS_SYMLINK_CAPABILITY
            && *capability != crate::fs_ops::FS_WRITE_DEFLATE_CAPABILITY
            && *capability != crate::fs_ops::FS_WRITE_ZSTD_CAPABILITY
            && *capability != crate::fs_ops::FS_WRITE_NOFOLLOW_CAPABILITY
            && *capability != crate::fs_ops::FS_READ_NOFOLLOW_CAPABILITY
            && *capability != crate::git_seed::GIT_SEED_CAPABILITY
            && *capability != crate::git_seed::GIT_SEED_EXPORT_CAPABILITY
            && *capability != crate::git_seed::GIT_SEED_HOLD_CAPABILITY
            && *capability != crate::git_seed::GIT_SEED_CARRY_CAPABILITY
            && *capability != crate::git_seed::GIT_SEED_BORROW_CAPABILITY
            && *capability != crate::blob_fetch::BLOB_FETCH_CAPABILITY
            && *capability != crate::projection::PROJECTION_CAPABILITY
            && *capability != crate::projection::PROJECTION_EXTEND_CAPABILITY
            && *capability != crate::projection::PROJECTION_HEAD_ONLY_CAPABILITY
            && *capability != crate::live_sync::CAPABILITY
            && *capability != BROWSER_RUNTIME_CAPABILITY
    });
    #[cfg(any(target_os = "linux", target_os = "android", target_vendor = "apple"))]
    capabilities.retain(|capability| {
        *capability != crate::image_paste::CAPABILITY
            && *capability != crate::image_paste::FILE_CAPABILITY
    });
    capabilities.sort_unstable();
    capabilities.dedup();
    capabilities
}

pub(super) fn advertised_capabilities(
    bounded_clear_history_fallback_writes: bool,
) -> Vec<&'static str> {
    let mut capabilities = vec![
        crate::resource_api::MACHINE_CATALOG_READ_CAPABILITY,
        ATTACH_INITIAL_SIZE_CAPABILITY,
        "attach-identity-v1",
        crate::terminal_activity::CAPABILITY,
        split_kind::SPLIT_CLIENT_KEYS_CAPABILITY,
        split_kind::SPLIT_CLIENT_SPLIT_ID_CAPABILITY,
        split_kind::SPLIT_AROUND_CAPABILITY,
        crate::mux::SPLIT_DIVIDER_VISIBILITY_CAPABILITY,
        split_kind::SPLIT_BEFORE_CAPABILITY,
        crate::SPLIT_SIZING_POLICY_CAPABILITY,
        crate::CLOSE_SIZING_POLICY_CAPABILITY,
        crate::LAYOUT_REVISION_FENCE_CAPABILITY,
        creating_input::TERMINAL_INPUT_WHILE_CREATING_CAPABILITY,
        creating_input::CREATING_INPUT_CANCEL_CAPABILITY,
        cmd_terminal_io::SEND_INPUT_ID_CAPABILITY,
        cmd_terminal_io::SEND_EXPECT_FOREGROUND_CAPABILITY,
        cmd_terminal_io::SEND_EXPECT_AGENT_CAPABILITY,
        cmd_terminal_io::SEND_TYPED_SUBMIT_CAPABILITY,
        send_once::SEND_KEY_CAPABILITY,
        WORKSPACE_REGISTRY_CAPABILITY,
        DAEMON_HANDOFF_FORCE_CAPABILITY,
        #[cfg(unix)]
        DAEMON_TAKEOVER_CAPABILITY,
        GUARDED_BROWSER_POINTER_CAPABILITY,
        VIEWPORT_SPLITS_CAPABILITY,
        VIEWPORT_COLUMN_RESIZE_CAPABILITY,
        LAYOUT_SIZES_BATCH_CAPABILITY,
        DOCK_COLUMNS_CAPABILITY,
        LAYOUT_DELTA_CAPABILITY,
        EDGE_DOCKS_CAPABILITY,
        DOCK_COLUMN_ROLE_CAPABILITY,
        PERMANENT_DOCK_CAPABILITY,
        PINNED_DOCK_CAPABILITY,
        PINNED_DOCK_ALONE_CAPABILITY,
        DOCK_COLUMN_SPLIT_DOWN_CAPABILITY,
        DOCK_COLUMN_DROP_SPLIT_CAPABILITY,
        ROWS_CAPABILITY,
        rows::ROW_CLIENT_KEYS_CAPABILITY,
        floating_panes::FLOATING_PANES_CAPABILITY,
        floating_panes::QUICK_TERMINAL_CAPABILITY,
        COLUMN_MOVE_CAPABILITY,
        split_kind::COLUMN_LEFT_CAPABILITY,
        PANE_BROWSER_KIND_CAPABILITY,
        LAYOUT_UNDO_CAPABILITY,
        TAB_WORKSPACE_MOVE_CAPABILITY,
        CLEAR_HISTORY_CAPABILITY,
        TERMINAL_COMMAND_HISTORY_CAPABILITY,
        SURFACE_SUBSCRIBE_FILTER_CAPABILITY,
        SESSION_JOURNAL_CAPABILITY,
        FRONTEND_JOURNAL_CAPABILITY,
        VIEW_ATTACHMENT_LEASE_CAPABILITY,
        VIEW_ATTACHMENT_DETACH_CAPABILITY,
        SHARED_SIZING_CAPABILITY,
        SIZING_VIEW_DETACH_CAPABILITY,
        SIZE_LEASE_CAPABILITY,
        SIZE_LEASE_V2_CAPABILITY,
        crate::mux::host_policy::HOST_SIZE_POLICY_CAPABILITY,
        HOST_GRID_VIEW_CAPABILITY,
        OPEN_DEVICE_KINDS_CAPABILITY,
        TERMINAL_COLOR_OVERRIDES_CAPABILITY,
        TERMINAL_PENDING_SEQUENCE_CAPABILITY,
        TERMINAL_RESUME_CAPABILITY,
        TERMINAL_RESUME_BOUNDED_CAPABILITY,
        ATTACH_REPLAY_HISTORY_ROWS_CAPABILITY,
        ATTACH_OUTPUT_COALESCE_CAPABILITY,
        ATTACH_FRAMES_CAPABILITY,
        AGENT_CLI_HYBRID_CAPABILITY,
        AGENT_CLI_HYBRID_LEAN_CAPABILITY,
        TERMINAL_SHELL_LINES_CAPABILITY,
        TERMINAL_FULL_SCREEN_FRAMES_CAPABILITY,
        ATTACH_REPLAY_HISTORY_WINDOW_CAPABILITY,
        terminal_snapshot::TERMINAL_SNAPSHOT_CAPABILITY,
        terminal_snapshot::ATTACH_VISIBILITY_CAPABILITY,
        terminal_snapshot::TERMINAL_SNAPSHOT_HISTORY_CAPABILITY,
        terminal_snapshot::TERMINAL_SNAPSHOT_LOCAL_HISTORY_CAPABILITY,
        CREATION_RECEIPTS_CAPABILITY,
        TERMINAL_PUBLIC_IDS_CAPABILITY,
        CREATION_ATTEMPT_KEYS_CAPABILITY,
        CREATION_SELECTOR_FALLBACKS_CAPABILITY,
        PROVIDER_MANAGED_WORKSPACE_GUARD_CAPABILITY,
        BROWSER_PROVIDER_CAPABILITY,
        BROWSER_PROVIDER_NATIVE_HOSTING_CAPABILITY,
        CLIENT_FOCUS_CAPABILITY,
        MACHINE_USAGE_CAPABILITY,
        MACHINE_LISTENING_TCP_CAPABILITY,
        TERMINAL_PORTS_CAPABILITY,
        SERVER_STATS_CAPABILITY,
        PROCESS_CENSUS_CAPABILITY,
        crate::live_auto::LIVE_AUTO_CAPABILITY,
        DAEMON_SHUTDOWN_RESTART_CAPABILITY,
        DAEMON_STOP_IF_IDLE_CAPABILITY,
        TERMINAL_IDLE_CLOSE_CAPABILITY,
        TERMINAL_REAP_CAPABILITY,
        TERMINAL_TAIL_PIN_CAPABILITY,
        TERMINAL_CLOSE_IF_UNPLACED_CAPABILITY,
        RESUME_COMMAND_CAPABILITY,
        TERMINAL_LAST_COMMAND_CAPABILITY,
        TERMINAL_COMMAND_CONTEXT_CAPABILITY,
        END_TERMINALS_KEEP_LAYOUT_CAPABILITY,
        BATCH_CLOSE_CAPABILITY,
        CLOSE_WORKSPACE_IF_EMPTY_CAPABILITY,
        TERMINAL_RESOURCES_CAPABILITY,
        TERMINAL_PLACEMENT_ENV_CAPABILITY,
        WORKSPACE_GROUPS_CAPABILITY,
        WORKSPACE_METADATA_CAPABILITY,
        AGENT_PRESENCE_CAPABILITY,
        WORKSPACE_PIN_CAPABILITY,
        WORKSPACE_KEEP_AWAKE_CAPABILITY,
        WORKSPACE_LABEL_CAPABILITY,
        NOTIFICATION_MARK_UNREAD_CAPABILITY,
        TAB_MARK_UNREAD_CAPABILITY,
        TAB_ATTENTION_CAPABILITY,
        TAB_ATTENTION_REQUEST_ID_CAPABILITY,
        WORKSPACE_DESCRIPTION_CAPABILITY,
        WORKSPACE_STATUS_CAPABILITY,
        WORKSPACE_CREATE_FOCUS_CAPABILITY,
        WORKSPACE_SIDEBAR_PLACEMENT_CAPABILITY,
        WORKSPACE_CREATED_BY_CAPABILITY,
        CREATED_BY_DETAIL_CAPABILITY,
        TERMINAL_READ_UNWRAP_CAPABILITY,
        TERMINAL_WAIT_NEW_CAPABILITY,
        TERMINAL_EXIT_STATUS_CAPABILITY,
        TAB_METADATA_CAPABILITY,
        FRONTEND_BROWSER_TABS_CAPABILITY,
        FRONTEND_BROWSER_HISTORY_CAPABILITY,
        FRONTEND_BROWSER_TAB_PROFILE_CAPABILITY,
        frontend_browser_history::FRONTEND_BROWSER_TAB_ENGINE_CAPABILITY,
        TAB_DRAG_CAPABILITY,
        TAB_WORKSPACE_NAME_CAPABILITY,
        WORKSPACE_NAME_SOURCE_CAPABILITY,
        TAB_SPLIT_RESPAWN_CAPABILITY,
        TAB_SPLIT_KEEP_FOCUS_CAPABILITY,
        TAB_SPLIT_CLIENT_PANE_CAPABILITY,
        TAB_COLUMN_RESPAWN_CAPABILITY,
        TAB_COLUMN_CLIENT_PANE_CAPABILITY,
        NOTIFICATION_ACK_CAPABILITY,
        TAB_GROUPS_CAPABILITY,
        SAVED_TAB_GROUPS_CAPABILITY,
        TERMINAL_ENV_CAPABILITY,
        LOOPBACK_FORWARD_CAPABILITY,
        loopback_forward::REMOTE_EGRESS_CAPABILITY,
        SESSION_IDENTITY_CAPABILITY,
        PROFILES_CAPABILITY,
        personal::SESSION_ICON_CAPABILITY,
        PERSONAL_TERMINALS_CAPABILITY,
        BROWSER_PROFILES_CAPABILITY,
        PERSONAL_REMOTE_LOCALHOST_CAPABILITY,
        BOOKMARKS_CAPABILITY,
        BOOKMARK_ICON_CAPABILITY,
        crate::mux::settings::SETTINGS_CAPABILITY,
        crate::mux::settings::SETTINGS_EDIT_CAPABILITY,
        crate::mux::settings::SETTINGS_HISTORY_CAPABILITY,
        crate::mux::keybindings::KEYBINDINGS_CAPABILITY,
        crate::mux::feed_local::FEED_LOCAL_OWNER_CAPABILITY,
        crate::feed_client::FEED_CLIENT_CAPABILITY,
        icon_assets::ICON_ASSETS_CAPABILITY,
        conversations::LOCAL_CONVERSATIONS_CAPABILITY,
        conversations::CONVERSATION_SEARCH_CAPABILITY,
        conversations::CONVERSATION_DRAFT_CAPABILITY,
        conversations::CONVERSATION_DRAFT_EVENTS_CAPABILITY,
        SUBSCRIBE_SCROLL_ON_ATTACH_CAPABILITY,
        SCREEN_DEVICE_IDENTITY_CAPABILITY,
        AGENT_PRESENCE_REPLAY_CAPABILITY,
        TREE_SELECTION_DELTAS_CAPABILITY,
        cmd_subscribe::SIDEBAR_DOC_DELTAS_CAPABILITY,
        cmd_subscribe::PERSONAL_DELTAS_CAPABILITY,
        personal::LIST_PERSONAL_KNOWN_CAPABILITY,
        conversations::CONVERSATION_THREADS_CAPABILITY,
        conversations::CONVERSATION_THREAD_READ_CAPABILITY,
        conversations::CONVERSATION_TREE_CAPABILITY,
        conversations::CONVERSATION_THREAD_OBJECTS_CAPABILITY,
        conversations::CONVERSATION_INBOX_STATE_CAPABILITY,
        crate::conversation_inbox_once::CAPABILITY,
        conversations::HOME_INBOX_CAPABILITY,
        conversation_scheduled::CONVERSATION_SCHEDULED_CAPABILITY,
        conversations::HOME_INBOX_SINCE_CAPABILITY,
        conversations::HOME_INBOX_WINDOW_CAPABILITY,
        conversation_runs::CONVERSATION_RUNS_CAPABILITY,
        conversation_runs::CONVERSATION_RUN_ANSWERS_CAPABILITY,
        conversation_live::CHIEF_LIVE_CAPABILITY,
        conversations::LINK_PREVIEW_CAPABILITY,
        conversations::CONVERSATION_PERSON_CREDENTIALS_CAPABILITY,
        participant_avatars::PARTICIPANT_AVATARS_CAPABILITY,
        conversations::WS_CONVERSATIONS_CAPABILITY,
        crate::conversation_store::attachments::LOCAL_ATTACHMENTS_CAPABILITY,
        conversation_attachments::WS_ATTACHMENTS_CAPABILITY,
        chief_registry_resource::CHIEF_PROFILE_WS_CAPABILITY,
        chief_registry_resource::CHIEF_EVENTS_CAPABILITY,
        chief_registry_resource::CHIEF_PROFILE_ADOPT_CAPABILITY,
        chief_registry_resource::CHIEF_PROFILE_HISTORY_CAPABILITY,
        SCREEN_METADATA_CAPABILITY,
        SCREEN_GROUPS_CAPABILITY,
        NOTIFICATION_SOURCE_CAPABILITY,
        crate::NOTIFICATION_DESKTOP_CAPABILITY,
        crate::NOTIFICATION_REPLY_CAPABILITY,
        TERMINAL_SHELL_ARGS_CAPABILITY,
        TERMINAL_FRONTEND_SHELL_INTEGRATION_CAPABILITY,
        SCREEN_TERMINAL_ENV_CAPABILITY,
        LAUNCH_SNAPSHOT_CAPABILITY,
        LAUNCH_SNAPSHOT_FLUSH_CAPABILITY,
        LIST_WORKSPACES_KNOWN_CAPABILITY,
        LIST_WORKSPACES_LIMIT_CAPABILITY,
        LIST_WORKSPACES_PAGE_CAPABILITY,
        LIST_WORKSPACES_OMIT_EMPTY_CAPABILITY,
        LIST_WORKSPACES_SLIM_CAPABILITY,
        LIST_WORKSPACES_SLIM_V2_CAPABILITY,
        TERMINAL_BY_TAB_CAPABILITY,
        LIST_WORKSPACES_HAVE_CAPABILITY,
        LIST_WORKSPACES_SNAPSHOT_CAPABILITY,
        WORKSPACE_LIST_DELTA_CAPABILITY,
        STATE_RESOURCES_CAPABILITY,
        WINDOW_RECORDS_CAPABILITY,
        crate::state::window_record_route::WINDOW_RECORD_PATCH_CAPABILITY,
        TERMINAL_STATE_CAPABILITY,
        FRONTEND_BROWSER_OWNER_CAPABILITY,
        crate::state::frontend_browser_keys::FRONTEND_BROWSER_TAB_KEYS_CAPABILITY,
        crate::launch_credential::LAUNCH_CREDENTIAL_CAPABILITY,
        crate::state::home_store::WORKSPACE_KIND_CAPABILITY,
        crate::state::home_store::WORKSPACE_RECOVERED_CAPABILITY,
        crate::state::app_workspaces::APP_SCREENS_CAPABILITY,
        crate::state::agent_folder::CAPABILITY,
        crate::state::agent_start::CAPABILITY,
        crate::resource_router::OPEN_URL_CAPABILITY,
        crate::state::personal_order::PERSONAL_MIXED_ORDER_CAPABILITY,
        crate::state::personal::WORKSPACE_GROUP_ICON_CAPABILITY,
        crate::state::personal::WORKSPACE_GROUP_PIN_CAPABILITY,
        crate::state::screens::SCREEN_GROUP_ICON_CAPABILITY,
        crate::state::tabs::TAB_GROUP_ICON_CAPABILITY,
        crate::state::sidebar_layout_store::CAPABILITY,
        crate::state::sidebar_doc_store::CAPABILITY,
        crate::state::sidebar_doc_store::HOST_GROUP_OPTOUT_CAPABILITY,
        crate::state::placement_shift::CAPABILITY,
        SESSION_LIVE_CURSOR_CAPABILITY,
        crate::state::projects_store::CAPABILITY,
        crate::state::projects_store::SOURCES_CAPABILITY,
        crate::state::palette_usage_store::CAPABILITY,
        crate::state::stash_store::CAPABILITY,
        crate::state::stash_store::WORKSPACES_CAPABILITY,
        crate::state::classic_import_router::CAPABILITY,
        crate::state::classic_import_router::PROBE_CAPABILITY,
        crate::state::conductor_import_router::CAPABILITY,
        crate::resource_router::palette_rank::CAPABILITY,
        crate::resource_router::browser_import::CAPABILITY,
        crate::resource_router::palette_rank::BATCH_CAPABILITY,
        crate::resource_router::theme_scheme::CAPABILITY,
        crate::resource_router::theme_scheme::SLOTS_CAPABILITY,
        crate::state::browser_devices::CAPABILITY,
        crate::state::workspace_checklist::CAPABILITY,
        crate::state::browser_devices::FIT_CAPABILITY,
        crate::state::browser_devices::FIT_WIDTH_CAPABILITY,
        crate::browser_profile_ops::CAPABILITY,
        crate::state::layout_bulk::CAPABILITY,
        crate::state::layout_bulk::BARE_CAPABILITY,
        crate::state::conversation_tabs_store::CONVERSATION_TABS_CAPABILITY,
        crate::state::conversation_tabs_store::CLOSED_CONVERSATION_TABS_CAPABILITY,
        crate::state::conversation_tabs_store::AGENT_SESSION_TABS_CAPABILITY,
        crate::state::conversation_tabs_store::PAGE_TABS_CAPABILITY,
        crate::state::conversation_tabs_store::PAGE_TAB_ROUTE_CAPABILITY,
        crate::state::remote_terminal_tabs_store::REMOTE_TERMINAL_TABS_CAPABILITY,
        detached_terminals::DETACHED_TERMINALS_CAPABILITY,
        cmd_terminals::CREATE_TERMINAL_WORKSPACE_CAPABILITY,
        close_tabs_command::CLOSE_REASON_CAPABILITY,
        conversation_tabs_wire::CONVERSATION_TAB_TRANSACTION_CAPABILITY,
        conversation_tabs_wire::CONVERSATION_TAB_SPLIT_CAPABILITY,
        frontend_browser_history::FRONTEND_BROWSER_TAB_SPLIT_CAPABILITY,
        frontend_browser_history::FRONTEND_BROWSER_TAB_WORKSPACE_CAPABILITY,
        frontend_browser_history::WORKSPACE_FIRST_TAB_CAPABILITY,
        crate::git_ops::CHECKPOINTS_CAPABILITY,
        crate::git_ops::FILES_SEARCH_CAPABILITY,
        crate::history_ops::CAPABILITY,
        crate::history_ops::CLEAR_UNTIL_CAPABILITY,
        crate::git_ops::FILES_LIST_CAPABILITY,
        crate::git_ops::FINGERPRINT_CAPABILITY,
        crate::git_ops::BRANCHES_CAPABILITY,
        crate::git_ops::COMMIT_CAPABILITY,
        crate::git_ops::PUSH_CAPABILITY,
        crate::git_ops::WORKTREE_CAPABILITY,
        crate::git_ops::WORKTREE_APPLY_CAPABILITY,
        crate::git_ops::WORKTREE_REMOVE_CAPABILITY,
        crate::git_ops::DIFF_COMMENTS_CAPABILITY,
        crate::git_ops::REVIEW_CAPABILITY,
        crate::git_ops::DIFF_COMMENTS_SEND_CAPABILITY,
        crate::git_ops::DIFF_COMMENTS_THREADS_CAPABILITY,
        crate::git_ops::WORKTREE_SETUP_CAPABILITY,
        crate::git_ops::WORKTREE_SETUP_RUN_CAPABILITY,
        crate::request_origin::ORIGIN_CLAIM_CAPABILITY,
        crate::request_origin::page_router_table::PAGE_ROUTER_CAPABILITY,
        crate::request_origin::page_router_table::PAGE_EVENTS_CAPABILITY,
        crate::browser_host::BROWSER_HOST_PROVIDER_CAPABILITY,
        crate::remote_host::REMOTE_HOST_CAPABILITY,
        crate::computer_use_host::COMPUTER_USE_CAPABILITY,
        crate::mux::FRONTEND_BROWSER_ACTIVATE_CAPABILITY,
        crate::mux::FRONTEND_BROWSER_INSERT_AFTER_CAPABILITY,
        TAB_CREATE_BROWSER_AFTER_CAPABILITY,
        TAB_CREATE_TERMINAL_AFTER_CAPABILITY,
        crate::mux::tab_strip::tab_place::CAPABILITY,
        clipboard_read::CAPABILITY,
        chief_inspect::CAPABILITY,
    ];
    if bounded_clear_history_fallback_writes {
        capabilities.push(CLEAR_HISTORY_KEY_CAPABILITY);
    }
    #[cfg(any(target_os = "linux", target_os = "android", target_vendor = "apple"))]
    capabilities.extend([crate::image_paste::CAPABILITY, crate::image_paste::FILE_CAPABILITY]);
    capabilities.extend(crate::apps::advertised_capabilities());
    capabilities.extend(crate::device_setup::advertised());
    #[cfg(unix)]
    capabilities.extend(crate::fs_ops::advertised());
    #[cfg(unix)]
    capabilities.extend(crate::git_seed::advertised());
    #[cfg(unix)]
    capabilities.extend(crate::blob_fetch::advertised());
    #[cfg(unix)]
    capabilities.extend(crate::projection::advertised());
    #[cfg(unix)]
    capabilities.extend(crate::live_sync::advertised());
    #[cfg(unix)]
    capabilities.push(BROWSER_RUNTIME_CAPABILITY);
    #[cfg(unix)]
    capabilities.push(crate::shell_runs::CAPABILITY);
    #[cfg(unix)]
    capabilities.push(crate::language_packs::CAPABILITY);
    capabilities
}

#[cfg(test)]
#[path = "capabilities_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "gui_capabilities_tests.rs"]
mod gui_capabilities_tests;
