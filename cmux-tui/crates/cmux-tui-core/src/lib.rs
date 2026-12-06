//! Terminal multiplexer core.
//!
//! Owns the workspace → screen → pane → tab tree and each tab's runtime
//! (a PTY child whose output feeds a libghostty-vt terminal). A workspace
//! holds screens; each screen is a binary split tree of panes; each pane
//! holds one or more tabs, and each tab is a [`Surface`]. Frontends (the
//! bundled TUI, or the cmux app over the control socket) subscribe to
//! [`MuxEvent`]s and read surface state; they never own terminal state
//! themselves, which is what makes the backend attachable.

#[doc(hidden)]
pub mod access_request_store;
#[doc(hidden)]
pub mod activity_stream;
mod agent_hook_question;
#[doc(hidden)]
pub mod agent_hooks;
pub mod agent_launch;
pub mod agent_message_prompt;
pub mod agent_start_launch;
mod agent_status;
#[cfg(unix)]
#[doc(hidden)]
pub mod agent_transfer_state;
pub mod agent_view;
pub mod agy_model;
#[doc(hidden)]
pub mod apps;
pub mod packed_catalogs;
pub mod route_table;
/// Daemon primitives; the cmux-tui-util crate, re-exported at the old paths.
pub use cmux_tui_util::backoff;
pub use cmux_tui_util::retry;
#[doc(hidden)]
pub mod browser;
pub mod browser_host;
mod browser_host_history;
#[doc(hidden)]
pub mod browser_provider;
/// The Linux and Windows Computer Use worker the daemon supervises.
pub mod computer_use_host;
/// Computer Use sessions whose owner is gone: not listed, ended on the worker.
mod computer_use_reaper;
/// Where the daemon finds the first-party app packages (cx-0uo1, cx-e0cs).
pub mod first_party_dir;
#[cfg(all(any(test, feature = "test-support"), unix))]
#[doc(hidden)]
pub mod fork_tests;
#[cfg(unix)]
#[doc(hidden)]
pub mod forum_owner;
pub mod live_auto;
mod lock_rank;
/// The machine-state sockets: the daemon's for the app, and `cmux vm new --wait`'s (cmux-tui vm_ready.rs).
#[cfg(unix)]
pub mod machine_state_push;
pub mod remote_host;
/// `list-workspaces {since}` state that `Mux` holds; the request side is `server::list_workspaces_delta`.
#[doc(hidden)]
pub mod workspace_delta;
/// The cloud conversations proxy; its own crate, re-exported at the old path.
pub use cmux_tui_cloud_conversations as cloud_conversations;
#[doc(hidden)]
pub mod chat_mark_error;
pub mod chief_brains;
#[doc(hidden)]
pub mod chief_registry;
#[doc(hidden)]
pub mod client_public_id;
#[doc(hidden)]
pub mod clients_port;
#[cfg(any(unix, windows))]
#[doc(hidden)]
pub mod clipboard_read_signal;
#[doc(hidden)]
pub mod command_context;
#[doc(hidden)]
pub mod conversation_drafts;
#[doc(hidden)]
pub mod conversation_inbox_once;
#[doc(hidden)]
pub mod conversation_live;
#[doc(hidden)]
pub mod conversation_search;
#[doc(hidden)]
pub mod conversation_store;
pub mod daemon_env;
#[doc(hidden)]
pub mod server_hooks;
#[doc(hidden)]
pub mod thread_qos;
#[doc(hidden)]
pub use cmux_tui_util::debug_spans;
#[cfg(unix)]
pub mod blob_fetch;
#[doc(hidden)]
pub mod browser_profile_ops;
mod browser_site_engines;
pub mod device_setup;
pub mod diagnostics;
#[doc(hidden)]
pub mod event_bus;
pub mod feed_client;
#[cfg(unix)]
pub use cmux_tui_fs_ops as fs_ops;
#[doc(hidden)]
pub mod git_ops;
#[cfg(unix)]
pub use cmux_git_seed as git_seed;
#[doc(hidden)]
pub mod history_ops;
pub mod history_search;
/// `language_packs.ensure`: the app's languages, downloaded on first use.
#[doc(hidden)]
pub mod language_packs;
#[cfg(unix)]
pub mod live_sync;
#[cfg(unix)]
pub mod projection;
#[cfg(unix)]
pub mod projection_ns;
/// Tools few people use (`bin/cmux-mobile-host`), downloaded on first use.
#[cfg(unix)]
pub mod tool_packs;
/// The image paste spool; the cmux-tui-image-paste crate, re-exported at the old path.
#[cfg(unix)]
#[doc(hidden)]
pub use cmux_tui_image_paste::image_paste;
mod journal_checkpoint;
mod journal_hooks;
#[doc(hidden)]
pub mod journal_ingress;
#[doc(hidden)]
pub mod journal_kernel;
#[doc(hidden)]
pub mod journal_plugin;
mod journal_reducers;
pub mod launch_credential;
#[doc(hidden)]
pub mod launch_snapshot_flush;
pub use cmux_tui_util::machine_name;
#[doc(hidden)]
pub mod model;
#[doc(hidden)]
pub mod mux;
/// Remote access state; the cmux-tui-remote-access crate, re-exported at the old paths.
#[doc(hidden)]
pub use cmux_tui_remote_access::pairing;
mod output_store;
/// `RecoverPoison` and `JsonFields` (panic-free lane).
#[doc(hidden)]
pub mod panic_free;
mod paste_pacing;
mod program_resume;
mod program_status;
mod prompt_mode_reset;
pub mod provider_management;
mod pty_input_room;
#[cfg(unix)]
mod pty_write;
mod pty_write_marks;
pub mod session_ledger;
/// A mutex-guarded value whose readers load a published projection without the lock (R-DAEMON-STATE).
#[doc(hidden)]
pub use cmux_tui_util::published;
mod terminal_title;
#[doc(hidden)]
pub use cmux_tui_remote_access::remote_relay_state;
#[doc(hidden)]
pub mod login_shell;
/// The R-DAEMON-STATE stage switches (one per stage, deleted when the stage passes).
#[doc(hidden)]
pub mod rds_switch;
pub mod release;
#[doc(hidden)]
pub mod request_origin;
pub mod resource;
#[doc(hidden)]
pub mod resource_api;
mod resource_mutation;
pub mod resource_name;
#[doc(hidden)]
pub mod resource_router;
mod resource_screen;
mod resource_selector;
mod resource_tab;
#[doc(hidden)]
pub mod restore_progress;
pub mod safe_mode_flag;
#[doc(hidden)]
pub mod scripts;
pub mod scrolled_back_anchor;
mod serial_lanes;
mod session_shutdown;
#[doc(hidden)]
pub mod shell_history;
mod shell_integration;
#[cfg(unix)]
#[doc(hidden)]
pub mod shell_runs;
mod shell_state;
pub mod startup_timings;
use cmux_tui_util::short_id;
#[doc(hidden)]
pub mod sidebar_resource;
pub mod sizing_policy;
#[doc(hidden)]
pub mod state;
pub mod store_schemas;
pub mod wait_pattern;
#[doc(hidden)]
pub use cmux_tui_util::stream_interrupt;
#[cfg(unix)]
mod holder_runtime;
#[cfg(feature = "hotpatch")]
pub mod hotpatch;
#[doc(hidden)]
pub mod surface;
#[doc(hidden)]
pub mod tab_projection;
#[doc(hidden)]
pub mod tasks_link;
#[doc(hidden)]
pub mod terminal_activity;
#[cfg(unix)]
mod terminal_backend;
mod terminal_end;
#[cfg(any(unix, windows))]
mod terminal_loss_cause;
#[cfg(any(unix, windows))]
mod terminal_loss_log;
mod terminal_metadata;
mod terminal_tail;
#[doc(hidden)]
pub mod tree_reply_flight;
#[doc(hidden)]
pub mod tree_reply_text;
pub use cmux_tui_util::terminal_respawn_text;
#[cfg(test)]
mod walk_counters;
#[doc(hidden)]
pub mod worker_admission;
#[doc(hidden)]
pub mod workspace_registry;
/// A synthetic registry of a long-lived owner's shape (startup measurements).
pub use workspace_registry::synth as synth_registry;

/// The executable terminal hosts run from (the cmux-tui-platform crate).
#[cfg(unix)]
pub use cmux_tui_platform::host_exe;
pub mod layout;
/// OS primitives; the cmux-tui-platform crate, re-exported at the old paths.
pub use cmux_tui_platform::platform;
#[cfg(unix)]
use cmux_tui_platform::process_identity;
pub use cmux_tui_platform::process_resources;
#[doc(hidden)]
pub mod protocol_key;
#[doc(hidden)]
pub mod server_protocol;
pub mod session_state_import;
#[doc(hidden)]
pub mod socket_path;
#[cfg(any(target_vendor = "apple", target_os = "linux"))]
#[doc(hidden)]
pub mod starter;
#[doc(hidden)]
pub mod tree_wire;
// The terminal host's wire is its own crate (cmux-remote and acpmux build without this one).
pub use cmux_terminal_host_protocol::{net_keepalive, terminal_host, terminal_host_protocol};
pub mod terminal_host_runtime;
#[cfg(any(target_vendor = "apple", target_os = "linux"))]
pub mod test_owner;
#[cfg(unix)]
pub use cmux_tui_platform::unix_process_scope;
pub use cmux_tui_util::user_settings;

pub use agent_hook_question::agent_hook_live_question;
pub use agent_hooks::{
    AGENT_HOOK_MANIFEST_VERSION, AGENT_HOOK_PRODUCER_ID, LIVE_MESSAGE_CHARS, LIVE_PROMPT_CHARS,
    agent_hook_event_starts_session, agent_hook_event_starts_turn, agent_hook_journal_ingress,
    agent_hook_live_fields, agent_hook_live_prompt, agent_hook_live_reply,
    stamp_agent_hook_observed_at, stamp_agent_hook_observed_now,
};
pub use agent_status::AgentStatus;
pub use browser::{BrowserFailure, TRANSPORT_SAFE_CAPTURE_MEGAPIXELS, normalize_url};
/// The owner raises its open-file soft limit at start; terminal hosts and
/// PTY children get the original back (`cmux_pty::open_files`).
#[cfg(unix)]
pub use cmux_pty::{OPEN_FILE_LIMIT_CEILING, OpenFileLimit, raise_open_file_limit};
pub use event_bus::{MuxEventBroadcaster, MuxEventReceiver};
pub(crate) use journal_ingress::contention::JournalContention;
pub use journal_ingress::{FrontendFocusTarget, FrontendJournalEvent};
pub use journal_plugin::{JournalPluginOptions, JournalPluginRuntime};
pub use layout::{
    DEFAULT_VIEWPORT_PANE_WIDTH, ExactSplitResize, ExactViewportSplitResize, LayoutResult,
    MAX_VIEWPORT_PANE_WIDTH, MIN_VIEWPORT_PANE_WIDTH, Rect, SplitEdge, SplitResize,
    ViewportColumnRect, ViewportLayoutResult, VirtualRect, directional_neighbor,
    exact_split_for_pane_edge, exact_split_for_pane_edge_with_viewport, layout_screen,
    layout_screen_with_viewport, split_for_pane_edge, split_sides, zellij_default_pane_layout,
};
pub use model::{
    ColumnDock, DockEdge, DockMode, DockRole, Node, Pane, Screen, State, ViewportColumn, Workspace,
};
#[doc(hidden)]
pub use mux::BatchCloseTarget;
#[cfg(any(unix, windows))]
pub use mux::process_census;
pub use mux::program_resume::AgentResumeMatcher;
pub use mux::{
    AgentActivity, AgentPresence, AgentRecord, AgentSource, AgentState, AppliedLayout, AppliedPane,
    CellPixelUpdate, CellPixelUpdateFailure, ColumnDockError, ColumnDockOutcome, ConfigReloadError,
    DiagnosticReporter, Direction, FloatPaneError, FloatPaneOutcome, GraphicsStatus,
    LayoutLeafSpec, LayoutRatioError, LayoutSpec, LayoutUndoError, LayoutUndoResult, MachineUsage,
    Mux, MuxEvent, NOTIFICATION_DESKTOP_CAPABILITY, NOTIFICATION_REPLY_CAPABILITY,
    NotificationEvent, NotificationLevel, NotificationSource, ProviderWorkspaceAuthority,
    ProviderWorkspaceAuthorityStatus, ProviderWorkspaceAuthorityUpdateError, ResourceNotification,
    RowHeightsOutcome, RowsError, RunPlacement, ScreenDestination, ScreenGroupOutcome,
    ScreenMoveOutcome, ScreenSpec, SidebarPluginOptions, SidebarPluginStatus, SurfaceNotification,
    SurfaceResizeReporter, TabDirectory, TabDragOutcome, TabDropEdge, TabGroupDestination,
    TabGroupOutcome, TabNotificationAck, TabPinChange, TerminalSpawnOptions, TreeDecorations,
    TreeDelta, TreeDeltaKind, ViewportWidthError, WorkspaceGroupChange, WorkspaceMutationResult,
    WorkspacePlacement, ZoomMode, ZoomState,
};
pub use mux::{
    DEFAULT_TERMINAL_REAP_GRACE, IDLE_CLOSE_REAP_INTERVAL, IdleTerminalReaper,
    MAX_TERMINAL_REAP_GRACE, TerminalReaper, start_idle_terminal_reaper, start_terminal_reaper,
    validate_terminal_reap_grace,
};
pub use mux::{JournalFollowerSnapshot, JournalFollowersSnapshot};
pub use pairing::{PairingChallenge, PairingDecision, PairingError};
pub use program_status::ShownProgramStatus;
pub use remote_relay_state::{
    BindRefused, CLOSE_STREAMS_AFTER, PairingRecords, RECHECK_INTERVAL, REFUSE_NEW_STREAMS_AFTER,
    RelayLock, RelayStateError, RevocationClock,
};
pub use resource_api::{ResourceMachineRequest, ResourceMachineService};
pub use resource_selector::{ResolvedResourcePath, ResourceSelectors, ResourceTarget};
pub use shell_integration::AGENT_SHIMS_ENV;
pub use short_id::assign_short_ids;
pub use state::layout_sizing::{
    CLOSE_SIZING_POLICY_CAPABILITY, CloseSizingPolicy, LAYOUT_REVISION_FENCE_CAPABILITY,
    SPLIT_SIZING_POLICY_CAPABILITY, STALE_LAYOUT_REVISION_CODE, SplitSizingPolicy,
};
pub use surface::{
    AttachFrame, AttachFrameReceiver, AttachStream, BrowserAttachState, BrowserFrame,
    BrowserFrameStream, BrowserFrameUpdate, BrowserSource, BrowserStatus,
    CLEAR_HISTORY_FALLBACK_UNREPRESENTABLE_ERROR, CLEAR_HISTORY_FALLBACK_WRITE_TIMEOUT_ERROR,
    CLEAR_HISTORY_PRESERVATION_ERROR, CLEAR_HISTORY_STREAM_TIMEOUT_ERROR, ClearHistoryDelivery,
    ClearHistoryFailure, DEFAULT_SCROLLBACK_LIMIT_BYTES, DefaultColors, GuardedMouseEncode,
    PointerSemanticProbe, PointerSnapshotProbe, RenderAttachFrame, RenderAttachStream, Surface,
    SurfaceKind, SurfaceOptions, SurfaceRenderFrame, TerminalColors, TerminalHostConnectionState,
    TerminalPointerSnapshot,
};
pub use surface::{apply_terminal_color_overrides, default_child_term};
pub use terminal_title::{TabTitle, TitleActivity};
pub use workspace_registry::{
    Actor, EndedTerminalState, FrontendProjection, JournalAppendCommit, JournalAuthority,
    JournalCheckpoint, JournalClass, JournalContentRef, JournalEventSchema,
    JournalHookDeliveryPolicy, JournalHookExec, JournalHookFilter, JournalHookManifest,
    JournalHookRegex, JournalHookRetry, JournalIngress, JournalProducer, JournalProducerManifest,
    JournalReplayPolicy, JournalSegment, JournalSensitivity, JournalSubject,
    PersistentSessionStateReset, PersistentSessionStateResetPreview,
    PersistentSessionStateResetter, PresentationSnapshot, ProjectionCommit, RegistryCommit,
    RegistryCompactError, RegistryCompaction, RegistryEvent, RegistryQuarantined, RegistrySnapshot,
    RegistryWorkspace, SessionJournalPage, SessionJournalRecord, TabAttentionRecord,
    UnsupportedWorkspaceRegistrySchema, WorkspaceMutation, WorkspaceRegistry, compact_registry,
};

pub use cmux_remote_protocol::{REMOTE_CLIENT_MESSAGE_MAX_BYTES, REMOTE_SESSION_MESSAGE_MAX_BYTES};
pub use ghostty_vt::{CursorShape, Rgb};
pub use workspace_registry::premigrate::{
    PremigrateControl, PremigrateOutcome, RosterPremigration, premigrate_registry,
};

pub type SurfaceId = u64;
pub type PaneId = u64;
pub type SplitId = u64;
pub type ScreenId = u64;
pub type WorkspaceId = u64;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SplitDir {
    /// Split into left/right columns.
    Right,
    /// Split into top/bottom rows.
    Down,
}

#[cfg(unix)]
pub mod cloud_repos;
