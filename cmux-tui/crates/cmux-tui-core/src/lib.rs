//! Terminal multiplexer core.
//!
//! Owns the workspace → screen → pane → tab tree and each tab's runtime
//! (a PTY child whose output feeds a libghostty-vt terminal). A workspace
//! holds screens; each screen is a binary split tree of panes; each pane
//! holds one or more tabs, and each tab is a [`Surface`]. Frontends (the
//! bundled TUI, or the cmux app over the control socket) subscribe to
//! [`MuxEvent`]s and read surface state; they never own terminal state
//! themselves, which is what makes the backend attachable.

// `cmux_tui_core::` paths resolve here too: server/identify_reply.rs compiles a
// file written for the cmux-tui binary crate into this one.
extern crate self as cmux_tui_core;

pub(crate) use cmux_tui_stores::access_request_store;
mod agent_hook_question;
mod agent_hooks;
pub use cmux_tui_hosts::agent_launch;
pub mod agent_message_prompt;
pub use cmux_tui_hosts::agent_start_launch;
mod agent_status;
#[cfg(unix)]
mod agent_transfer_state;
pub mod agent_view;
pub use cmux_tui_hosts::agy_model;
mod apps;
pub use cmux_tui_apps::packed_catalogs;
pub mod route_table;
/// Daemon primitives; the cmux-tui-util crate, re-exported at the old paths.
pub use cmux_tui_util::backoff;
pub use cmux_tui_util::retry;
pub use cmux_tui_util::sort;
mod browser;
pub mod browser_host;
mod browser_host_history;
pub(crate) use cmux_tui_runtime::browser_provider;
/// The Linux and Windows Computer Use worker the daemon supervises.
pub mod computer_use_host;
/// Computer Use sessions whose owner is gone: not listed, ended on the worker.
mod computer_use_reaper;
/// Where the daemon finds the first-party app packages (cx-0uo1, cx-e0cs).
pub use cmux_tui_apps::first_party_dir;
#[cfg(all(test, unix))]
mod fork_tests;
#[cfg(unix)]
mod forum_owner;
pub mod live_auto;
pub(crate) use cmux_tui_hosts::lock_rank;
/// The machine-state sockets: the daemon's for the app, and `cmux vm new --wait`'s (cmux-tui vm_ready.rs).
#[cfg(unix)]
pub mod machine_state_push;
pub mod remote_host;
/// `list-workspaces {since}` state that `Mux` holds; the request side is `server::list_workspaces_delta`.
pub(crate) mod workspace_delta;
/// The cloud conversations proxy; its own crate, re-exported at the old path.
pub use cmux_tui_cloud_conversations as cloud_conversations;
pub(crate) use cmux_tui_hosts::chat_mark_error;
pub mod chief_brains;
pub mod chief_policy;
mod chief_registry;
pub(crate) use cmux_tui_runtime::client_public_id;
mod clients_port;
#[cfg(any(unix, windows))]
mod clipboard_read_signal;
mod command_context;
pub(crate) use cmux_tui_stores::conversation_drafts;
pub(crate) use cmux_tui_stores::conversation_inbox_once;
pub(crate) use cmux_tui_stores::conversation_live;
pub(crate) use cmux_tui_stores::conversation_search;
pub(crate) use cmux_tui_stores::conversation_store;
pub mod daemon_env;
mod server_hooks;
#[cfg(unix)]
pub use cmux_tui_git::blob_fetch;
pub(crate) use cmux_tui_hosts::thread_qos;
use cmux_tui_util::debug_spans;
mod browser_profile_ops;
mod browser_site_engines;
pub use cmux_tui_hosts::device_setup;
pub use cmux_tui_hosts::diagnostics;
mod event_bus;
pub use cmux_tui_apps::feed_client;
#[cfg(unix)]
pub use cmux_tui_git::fs_ops;
mod git_ops;
#[cfg(unix)]
pub use cmux_tui_git::git_seed;
mod history_ops;
pub mod history_search;
/// `language_packs.ensure`: the app's languages, downloaded on first use.
pub(crate) mod language_packs;
#[cfg(unix)]
pub use cmux_tui_git::live_sync;
#[cfg(unix)]
pub mod projection;
#[cfg(unix)]
pub use cmux_tui_git::projection_ns;
/// The image paste spool; the cmux-tui-image-paste crate, re-exported at the old path.
#[cfg(unix)]
use cmux_tui_image_paste::image_paste;
/// Tools few people use (`bin/cmux-mobile-host`), downloaded on first use.
#[cfg(unix)]
pub use cmux_tui_runtime::tool_packs;
mod input_ids;
mod journal_checkpoint;
mod journal_hooks;
mod journal_ingress;
mod journal_kernel;
pub(crate) use cmux_tui_stores::journal_plugin;
mod journal_reducers;
pub use cmux_tui_apps::json_bytes;
pub use cmux_tui_hosts::launch_credential;
mod launch_snapshot_flush;
pub use cmux_tui_util::machine_name;
mod model;
mod mux;
/// Remote access state; the cmux-tui-remote-access crate, re-exported at the old paths.
use cmux_tui_remote_access::pairing;
mod output_store;
pub(crate) use cmux_tui_hosts::paste_pacing;
/// `RecoverPoison` and `JsonFields` (panic-free lane).
pub(crate) use cmux_tui_util::panic_free;
mod program_resume;
mod program_status;
mod prompt_mode_reset;
pub mod provider_management;
pub(crate) use cmux_tui_hosts::pty_input_room;
pub(crate) use cmux_tui_hosts::pty_write_marks;
#[cfg(unix)]
pub(crate) use cmux_tui_stores::page_files;
pub(crate) use cmux_tui_stores::pty_write;
pub mod session_ledger;
/// A mutex-guarded value whose readers load a published projection without the lock (R-DAEMON-STATE).
use cmux_tui_util::published;
mod terminal_title;
use cmux_tui_remote_access::remote_relay_state;
mod login_shell;
/// The R-DAEMON-STATE stage switches (one per stage, deleted when the stage passes).
pub(crate) use cmux_tui_hosts::rds_switch;
pub mod release;
mod request_origin;
pub use cmux_tui_runtime::resource;
mod resource_api;
mod resource_mutation;
pub mod resource_name;
mod resource_router;
mod resource_screen;
mod resource_selector;
mod resource_tab;
pub use cmux_tui_apps::safe_mode_flag;
pub(crate) use cmux_tui_hosts::restore_progress;
mod scripts;
pub mod scrolled_back_anchor;
pub(crate) use cmux_tui_hosts::serial_lanes;
mod session_shutdown;
mod shell_history;
mod shell_integration;
pub use cmux_startup_timings as startup_timings;
pub(crate) use cmux_tui_hosts::shell_state;
#[cfg(unix)]
pub(crate) use cmux_tui_runtime::shell_runs;
use cmux_tui_util::short_id;
mod sidebar_resource;
pub mod sizing_policy;
mod state;
pub use cmux_terminal_find::wait_pattern;
pub use cmux_tui_stores::store_schemas;
use cmux_tui_util::stream_interrupt;
#[cfg(unix)]
mod holder_runtime;
#[cfg(feature = "hotpatch")]
pub mod hotpatch;
mod surface;
mod tab_projection;
mod tasks_link;
mod terminal_activity;
#[cfg(unix)]
pub(crate) use cmux_tui_apps::terminal_backend;
pub(crate) use cmux_tui_apps::terminal_end;
#[cfg(any(unix, windows))]
pub(crate) use cmux_tui_hosts::terminal_loss_cause;
#[cfg(any(unix, windows))]
mod terminal_loss_log;
mod terminal_metadata;
mod terminal_tail;
mod tree_reply_flight;
pub(crate) use cmux_tui_hosts::tree_reply_text;
#[cfg(test)]
pub(crate) use cmux_tui_stores::walk_counters;
pub(crate) use cmux_tui_stores::worker_admission;
pub use cmux_tui_util::terminal_respawn_text;
mod workspace_registry;
/// A synthetic registry of a long-lived owner's shape (startup measurements).
pub use workspace_registry::synth as synth_registry;

/// The executable terminal hosts run from (the cmux-tui-platform crate).
#[cfg(unix)]
pub use cmux_tui_platform::host_exe;
/// OS primitives; the cmux-tui-platform crate, re-exported at the old paths.
pub use cmux_tui_platform::platform;
#[cfg(unix)]
use cmux_tui_platform::process_identity;
pub use cmux_tui_platform::process_resources;
pub use cmux_tui_runtime::layout;
mod protocol_key;
pub mod server;
pub(crate) use cmux_tui_hosts::server_protocol;
pub(crate) use cmux_tui_hosts::socket_path;
pub use cmux_tui_stores::session_state_import;
#[cfg(any(target_vendor = "apple", target_os = "linux"))]
mod starter;
mod tree_wire;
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
    SUPERVISOR_MANAGED, agent_hook_event_starts_session, agent_hook_event_starts_turn,
    agent_hook_journal_ingress, agent_hook_live_fields, agent_hook_live_prompt,
    agent_hook_live_reply, stamp_agent_hook_observed_at, stamp_agent_hook_observed_now,
    stamp_agent_hook_supervisor,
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
pub(crate) use mux::BatchCloseTarget;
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

pub use cmux_tui_runtime::SplitDir;

#[cfg(unix)]
pub mod cloud_repos;
