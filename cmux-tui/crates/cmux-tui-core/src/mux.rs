//! The multiplexer: owns the session [`State`] and every surface runtime,
//! and broadcasts [`MuxEvent`]s to subscribed frontends.

mod agent_hook_children;
mod agent_hook_errors;
mod agent_hook_projection;
mod agent_hooks_at_rest;
mod agent_plugin_reports_at_rest;
mod agent_reports_at_rest;
mod terminal_size_clamp;
pub use journal_plugin_demand::demand_tapped as journal_plugin_demand_tapped;
pub use terminal_size_clamp::clamp_terminal_size;
mod terminal_exit_snapshot;
use terminal_exit_snapshot::{
    ProjectionTooLarge, render_terminal_output_plain, render_terminal_output_plain_lossy,
    run_placement_for_surface, terminal_exit_snapshot_in_state, terminal_output_read_result,
};
mod terminal_records;
#[cfg(test)]
use terminal_records::commit_terminal_workspace;
use terminal_records::{
    commit_terminal_transition, is_template_terminal, template_terminal_launch_spec,
    terminal_create_fingerprint, terminal_launch_spec, terminal_lifecycle_name,
};
#[cfg(any(unix, windows))]
mod terminal_host_records;
#[cfg(any(unix, windows))]
use terminal_host_records::{
    HostEnd, acknowledge_exact_terminal_host_exit, cleanup_terminal_host_record,
    request_terminal_host_end, schedule_discovered_terminal_host_cleanup,
    terminal_host_record_liveness, terminate_discovered_terminal_host_in,
};
mod detached_terminals;
pub use agent_hooks_at_rest::{JournalFollowerFilter, JournalRowFollower};
pub use agent_hooks_at_rest::{JournalFollowerSnapshot, JournalFollowersSnapshot};
pub use detached_terminals::DetachedTerminalSpawn;
mod terminal_runtime_index;
use terminal_runtime_index::{
    insert_restored_terminal_runtime_checked, insert_surface_checked,
    remove_terminal_content_from_state, remove_terminal_runtime_from_state,
    terminal_placement_for_runtime, unique_surface_runtimes, unique_terminal_match,
    validate_terminal_hex,
};
mod restore;
#[cfg(test)]
use restore::expected_panes_by_screen;
use restore::{restore_layout_node_from_known_splits, restore_resource_state};
pub mod tree_edit;
use tree_edit::{
    active_tree_selection, append_to_auto_layout, clamp_split_ratio, close_pane_delta,
    close_screen_delta, close_surface_delta, close_workspace_delta, collapse_empty_pane,
    current_focus_identity, fence_layout_undo_for_tab_membership, layout_undo_confirmation_details,
    move_tab_in_state, remove_surface, resolve_workspace_index, restore_focus_identity,
    screen_tabs, stamp_changed_active_pane, stamp_pane_focus, surface_screen_id, unique_screen_ids,
    workspace_mutation_result,
};
mod kitty_budget_state;
use kitty_budget_state::KITTY_IMAGE_BUDGET_OWNER_LIMIT;
use kitty_budget_state::KITTY_IMAGE_BUDGET_RETRY_INITIAL;
use kitty_budget_state::KITTY_IMAGE_BUDGET_RETRY_MAX;
use kitty_budget_state::KITTY_IMAGE_BUDGET_RETRY_MAX_ATTEMPTS;
#[cfg(test)]
use kitty_budget_state::KITTY_IMAGE_PERSISTENT_COPIES_PER_SURFACE;
#[cfg(test)]
use kitty_budget_state::KITTY_IMAGE_PROCESS_BUDGET_BYTES;
#[cfg(test)]
use kitty_budget_state::KITTY_IMAGE_PROCESS_BUDGET_COUNT;
#[cfg(test)]
use kitty_budget_state::KITTY_OBJECT_OWNERS_PER_SURFACE;
pub use kitty_budget_state::KittyImageAdoptionExpectation;
use kitty_budget_state::KittyImageBudgetEntry;
pub use kitty_budget_state::KittyImageBudgetReservation;
use kitty_budget_state::KittyImageBudgetState;
pub use kitty_budget_state::KittyImageSurfaceExpectation;
pub use kitty_budget_state::KittyImageWaveExpectation;
use kitty_budget_state::PendingKittyImageBudgetOperation;
pub use kitty_budget_state::RENDER_ATTACHMENT_LIMIT;
pub use kitty_budget_state::RenderAttachmentPermit;
use kitty_budget_state::kitty_image_budget_capacity;
use kitty_budget_state::kitty_image_limits_for_capacity;
#[cfg(test)]
use kitty_budget_state::kitty_surface_byte_reservation;
mod cell_pixel_state;
use cell_pixel_state::CELL_PIXEL_RETRY_MAX_ATTEMPTS;
#[cfg(any(test, feature = "test-support"))]
use cell_pixel_state::CellPixelBeforePublishHook;
use cell_pixel_state::CellPixelCompletionTracker;
#[cfg(any(test, feature = "test-support"))]
use cell_pixel_state::CellPixelOperationHook;
use cell_pixel_state::CellPixelRetryQueue;
use cell_pixel_state::CellPixelRetryTask;
pub use cell_pixel_state::CellPixelUpdate;
pub use cell_pixel_state::CellPixelUpdateFailure;
#[cfg(any(test, feature = "test-support"))]
use cell_pixel_state::KittyImageBudgetOperationHook;
use cell_pixel_state::PendingCellPixelOperation;
use cell_pixel_state::PendingCellPixelUpdate;
#[cfg(any(test, feature = "test-support"))]
use cell_pixel_state::TerminalSpawnAfterCellPixelSnapshotHook;
#[cfg(any(test, feature = "test-support"))]
use cell_pixel_state::TerminalSpawnBeforeCellPixelReconcileHook;
use cell_pixel_state::apply_cell_pixel_size_until;
use cell_pixel_state::cell_pixel_retry_delay;
use cell_pixel_state::validate_cell_pixel_convergence;
mod client_sizing_state;
/// A key's sizing note without the sizing lock (R-DAEMON-STATE stage S1).
pub mod sizing_fast_path;
use client_sizing_state::AppliedClientSize;
use client_sizing_state::ClientResizeRequest;
pub use client_sizing_state::ClientSizeRollback;
pub use client_sizing_state::ClientSizeUpdate;
pub use client_sizing_state::ClientSizingIdentity;
use client_sizing_state::ClientSizingRollbackToken;
use client_sizing_state::ClientSizingState;
pub use client_sizing_state::ControlClientResize;
use client_sizing_state::PreparedControlClientResize;
use client_sizing_state::SizingMember;
use client_sizing_state::SurfaceResizeCompletion;
use client_sizing_state::SurfaceResizeRestore;
use client_sizing_state::TerminalSizingEntry;
use client_sizing_state::entry_owns;
pub use client_sizing_state::sub_view_participant_id;
pub use client_sizing_state::view_participant_id;
mod terminal_exit_waiters;
use terminal_exit_waiters::TerminalExitDetachTracker;
#[cfg(any(test, feature = "test-support"))]
use terminal_exit_waiters::TerminalExitStateQueryGuard;
pub use terminal_exit_waiters::TerminalExitSubscription;
use terminal_exit_waiters::TerminalExitWaiters;
mod results;
use results::BrowserSurfaceAttach;
pub use results::ConfigReloadError;
pub use results::DaemonHandoffRequest;
pub use results::DaemonIdentity;
pub use results::RESERVED_TERMINAL_ID_FIELD;
pub use results::RunCommandOptions;
pub use results::RunCommandResult;
pub use results::RunPlacement;
pub use results::SidebarPluginOptions;
use results::SidebarPluginRuntime;
pub use results::SidebarPluginStatus;
pub use results::TerminalCloseGuard;
pub use results::TerminalCloseGuardFailed;
pub use results::TerminalCloseResult;
pub use results::TerminalMoveResult;
pub use results::TerminalPlacementResult;
use results::TerminalReservationRequest;
pub use results::TerminalResolution;
use results::TreeCloseTarget;
use results::WorkspaceMutationAuthority;
pub use results::WorkspaceMutationResult;
pub use results::WorkspacePlacement;
use results::terminal_env_field;
pub use results::validate_terminal_env;
mod guards;
use guards::CLIENT_FOCUS_MEMORY_LIMIT;
use guards::ClientFocusRecord;
use guards::ConfigReloadState;
#[cfg(any(unix, windows))]
pub use guards::PendingTerminalHostBinding;
#[cfg(any(unix, windows))]
use guards::PendingTerminalHostRelease;
use guards::PendingWorkspaceSurface;
pub use guards::ResourceWaitWake;
mod agent_reports;
mod agent_roster_fold;
pub mod agent_roster_restore;
mod apply_layout;
mod browser_create;
mod browser_providers;
mod browser_tab_create;
mod closed_workspace_replay;
#[cfg(any(test, feature = "test-support"))]
mod legacy_actor_test_wrappers;
mod spawn_options;
#[cfg(any(test, feature = "test-support"))]
mod test_actor_wrappers;
mod test_hooks;
mod topology_edit;
mod topology_ops;
pub use browser_tab_create::{
    FRONTEND_BROWSER_ACTIVATE_CAPABILITY, FRONTEND_BROWSER_INSERT_AFTER_CAPABILITY,
    FrontendTabPlacement, TRANSACTION_FIELD as FRONTEND_BROWSER_TRANSACTION_FIELD,
    effect_transaction as frontend_browser_transaction, frontend_fields as frontend_browser_fields,
};
pub use spawn_options::{
    AROUND_SPLIT_FIELD, CLIENT_PANE_ID_FIELD, CLIENT_SPLIT_ID_FIELD, CLIENT_TAB_ID_FIELD,
    terminal_identity,
};
pub use spawn_options::{PaneSurfaceCreation, TerminalSpawnOptions};
pub use topology_ops::split_direction_field;
mod agent_chat_columns;
#[cfg(unix)]
mod agent_chat_notices;
#[cfg(unix)]
mod agent_failure_code;
pub mod agent_message_pump;
mod agent_notice_stats;
pub mod app_terminals;
mod cell_pixels;
pub mod chat_index;
mod client_resize;
mod cloud_conversations;
mod construct;
mod conversations;
mod deadline_fanout;
mod terminal_warm_compact;
#[cfg(test)]
use deadline_fanout::DeadlineCompletion;
use deadline_fanout::{
    CELL_PIXEL_FANOUT_MAX_WORKERS, DeadlineFanoutPool, DeadlineMapResult, DeadlinePending,
    bounded_deadline_map,
};
mod column_move;
mod dock_columns;
mod event_emit;
mod exit_settle;
pub mod feed_local;
mod focus;
mod frontend_projection;
mod history_search;
mod host_close;
#[cfg(all(test, unix))]
mod host_death_tests;
mod idle_close;
mod idle_freeing;
mod journal;
mod journal_maintenance;
mod journal_plugin_demand;
mod journal_plugin_host;
mod journal_retention;
mod kitty_budget;
mod kitty_reservation;
mod launch_identity;
mod ledger_maintenance;
mod output_cleanup;
mod park_eligibility;
mod pinned_columns;
pub mod program_resume;
#[cfg(unix)]
mod project_chats;
mod pty_reclaim;
mod shell_state_save;
mod tree_revision;
mod viewport_scroll;
mod workspace_name;
use kitty_reservation::kitty_image_limits_exceed;
mod agent_presence;
mod agent_prompts;
pub use agent_presence::{AgentActivity, AgentPresence};
pub use agent_prompts::{
    with_agent_list_replies, with_agent_session, with_kept_session, with_last_reply,
};
mod agent_notification_delivery;
mod agent_types;
pub use agent_types::{AgentRecord, AgentSource, AgentState};
use agent_types::{
    AgentReportOrigin, AgentReportTarget, AgentRosterHost, TerminalAgentRecord,
    agent_hook_notification, agent_provider_identity, legacy_hook_session_id,
    parse_projection_agent_state, published_agent_session_id,
};
mod divider_visibility;
mod events;
pub mod layout_invariants;
mod layout_ratio_error;
mod layout_resize;
mod layout_sizes;
mod layout_types;
mod layout_undo;
mod lifecycle;
pub use layout_types::{
    AppliedLayout, AppliedPane, Direction, FloatPaneError, FloatPaneOutcome, LayoutLeafSpec,
    LayoutSpec, LayoutUndoError, LayoutUndoResult, ViewportWidthError, ZoomMode, ZoomState,
};
mod layout_undo_commit;
pub use events::{
    DeltaMutation, GraphicsStatus, LayoutDelta, MachineUsage, MuxEvent, TreeDelta, TreeDeltaKind,
};
mod notification_types;
mod notifications;
pub use notification_types::{
    DELIVERY_REASONS, NOTIFICATION_DESKTOP_CAPABILITY, NOTIFICATION_REPLY_CAPABILITY,
    NotificationDelivery, NotificationDesktopOutcome, NotificationEvent, NotificationPost,
    NotificationPoster, NotificationSource, ResourceNotification, SurfaceNotification,
};
pub use notifications::NotificationClearScope;
mod notification_level;
pub use notification_level::NotificationLevel;
mod pairing_requests;
mod personal;
mod presentation;
mod provider_authority;
pub use provider_authority::ProviderWorkspaceState;
pub use provider_authority::{
    ProviderWorkspaceAuthority, ProviderWorkspaceAuthorityStatus,
    ProviderWorkspaceAuthorityUpdateError,
};
use provider_authority::{constant_time_eq, validate_mux_generation};
mod public_projections;
mod registry_viewport;
mod resource_content;
mod resource_effects;
mod resource_tab_deltas;
#[cfg(test)]
mod resource_tab_deltas_tests;
mod resource_topology;
pub use resource_topology::with_group_join_notice;
mod resource_workspace;
mod rows;
mod screen_changed;
pub mod screen_groups;
mod signaled_mutex;
#[cfg(any(test, feature = "test-support"))]
pub use signaled_mutex::plain_turns_ahead_on_this_thread;
#[cfg(any(test, feature = "test-support"))]
pub use signaled_mutex::registry_locks_taken_on_this_thread;
#[cfg(any(test, feature = "test-support"))]
pub use signaled_mutex::state_locks_taken_on_this_thread;
pub use signaled_mutex::{SignaledMutex, interactive_scope};
mod command_history;
pub mod keybindings;
mod new_terminal_cwd;
mod session_paths;
pub mod settings;
mod shell_history_feed;
mod sidebar_plugin;
mod startup_restore;
mod surface_spawn;
pub mod tab_drag;
pub mod tab_groups;
pub mod tab_strip;
mod tab_workspace_name;
mod time;
pub use time::now_ms;

pub use crate::state::{PersonalChange, ScreenChange, WorkspaceStatusChange};
pub use tab_strip::StripRequest;
pub mod creating_input;
#[cfg(unix)]
mod holder_late;
mod loss_causes;
mod orphan_hosts;
mod pending_terminals;
#[cfg(any(unix, windows))]
pub mod process_census;
mod startup_adoption_gate;
mod startup_record;
mod terminal_adoption;
pub mod terminal_archive;
mod terminal_catalog_index;
mod terminal_close;
mod terminal_create;
mod terminal_defaults;
mod terminal_directory;
mod terminal_lifecycle_commit;
#[cfg(any(unix, windows))]
mod unowned_hosts;
use terminal_lifecycle_commit::{commit_terminal_lifecycle, commit_terminals_adopting};
mod incognito_terminals;
mod terminal_exit;
mod terminal_exit_wait;
mod terminal_host_link;
mod terminal_live;
pub use terminal_live::TerminalProgressFollower;
mod terminal_move;
mod terminal_move_topology;
mod terminal_port_watch;
mod terminal_progress;
mod terminal_publisher;
mod terminal_reap;
pub use terminal_port_watch::PortMark;
mod terminal_tail_pins;
pub use terminal_tail_pins::RESERVED_TAIL_KEY_PREFIX;
mod hookless_agent;
#[cfg(unix)]
mod terminal_rehost;
mod terminal_relaunch;
pub use hookless_agent::HooklessProbe;
pub mod terminal_respawn;
mod terminal_sizing;
pub use terminal_sizing::host_policy;
mod terminal_work;
mod topology_result;
mod tree_close;
mod workspace_close_guard;
mod workspace_create;
mod workspace_identity;
mod workspace_move;
mod workspace_rename;
use workspace_rename::workspace_resource_upsert;

use agent_hook_errors::{
    AGENT_HOOK_RETRY_ERROR, AgentHookTerminalGone, AgentHookTerminalUnavailable,
    agent_hook_retry_class, agent_hook_terminal_gone,
};

pub use agent_chat_columns::AGENT_CHAT_COLUMN_CODE;
pub use agent_chat_columns::{
    agent_chat_columns, ensure_agent_chat_columns_unsplit, ensure_pane_column_not_agent_chat,
    is_agent_chat_top, pane_is_agent_chat_top, release_agent_chat_role,
};
pub use column_move::{ColumnMoveDirection, ColumnMoveError};
pub use divider_visibility::DIVIDER_HIDDEN_FIELD;
pub use divider_visibility::{DividerVisibilityError, SPLIT_DIVIDER_VISIBILITY_CAPABILITY};
pub use dock_columns::PINNED_COLUMN_CODE;
pub use dock_columns::{
    ColumnDockError, ColumnDockOutcome, PERMANENT_COLUMN_CODE, parse_column_dock,
};
pub use dock_columns::{ensure_permanent_columns_kept, permanent_columns};
pub use idle_close::{IDLE_CLOSE_REAP_INTERVAL, IdleTerminalReaper, start_idle_terminal_reaper};
pub use layout_ratio_error::LayoutRatioError;
pub use layout_sizes::{LayoutSizeValue, LayoutSizesError};
pub use pinned_columns::{
    LONE_DOCK_NEIGHBOR_WIDTH, ensure_pane_takes_tabs, ensure_pinned_columns_kept,
    ensure_pinned_tabs_not_closed, lone_pinned_dock_taking_no_tabs, pane_in_lone_pinned_column,
    pinned_columns, pinned_dock_tabs,
};
pub use presentation::{
    PendingTerminal, TabDirectory, TabNotificationAck, TabPinChange, TreeDecorations,
    WorkspaceGroupChange,
};
pub use resource_content::ResourceEffectProjection;
use resource_content::ensure_screen_split_public_ids;
#[cfg(unix)]
pub use resource_topology::AgentCLIJobBusy;
pub use resource_topology::{
    BatchCloseOutcome, BatchCloseTarget, CloseReason, PANE_BROWSER_URL_FIELD, PANE_SPLIT_FIT_FIELD,
    PANE_SPLIT_FOCUS_FIELD, RoomClose, SCREEN_CREATE_FOCUS_FIELD, TabSplit,
    WORKSPACE_CREATE_FOCUS_FIELD,
};
pub use rows::{RowHeightsOutcome, RowsError};
pub use screen_groups::workspace_screen_groups;
pub use screen_groups::{
    ScreenDestination, ScreenGroupOutcome, ScreenMoveOutcome, ScreenSpec, WorkspaceScreenGroup,
};
use tab_drag::restore_dragged_tab;
pub use tab_drag::{ColumnMove, SplitRespawn, TabDragOutcome, TabDropEdge};
pub use tab_groups::{PaneTabGroup, pane_tab_groups};
pub use tab_groups::{TabGroupDestination, TabGroupOutcome};
pub use terminal_reap::{
    DEFAULT_TERMINAL_REAP_GRACE, MAX_TERMINAL_REAP_GRACE, TerminalReaper, start_terminal_reaper,
    validate_terminal_reap_grace,
};
pub use workspace_close_guard::workspace_not_empty_code;

use public_projections::{RestoredPublicProjections, restore_public_projections};
use registry_viewport::restore_registry_viewport;
use std::collections::{BTreeSet, HashMap, HashSet, VecDeque};
use std::fmt;
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::mpsc::{Receiver, SyncSender};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock, PoisonError, RwLock, Weak};
use std::time::{Duration, Instant};
use topology_result::persist_public_topology_result;

use anyhow::Context;
use ghostty_vt::KittyGraphicsLimits;
use serde_json::{Map, Value};
use sha2::{Digest, Sha256};

use crate::Actor;
use crate::browser::{self, BrowserBootstrap, BrowserRuntime};
use crate::browser_provider::{
    BrowserProviderRegistration, BrowserProviderRegistry, BrowserProviderSnapshot,
    BrowserProviderTargetLease,
};
use crate::event_bus::{MuxEventBroadcaster, MuxEventReceiver};
use crate::journal_reducers::{DirectHookTransition, HookFence, JournalHookTransition};
#[cfg(test)]
use crate::layout::layout_screen_with_viewport;
use crate::layout::{
    LayoutResult, MAX_VIEWPORT_PANE_WIDTH, MIN_VIEWPORT_PANE_WIDTH, Rect, layout_screen,
};
#[cfg(test)]
use crate::model::ViewportColumn;
use crate::model::{
    LayoutColumn, LayoutMutationKey, LayoutResizeOwner, Node, Pane, Screen, State, Workspace,
};
use crate::pairing::PairingBroker;
use crate::resource::{
    AgentPublicId, ContentPublicId, FrontendProjectionPublicId, NotificationPublicId,
    PairingRequestPublicId, PanePublicId, PublicSlotIndexes, ResourceError, ResourceOperation,
    ScreenPublicId, Selector, SessionPublicId, SidebarViewPublicId, SplitPublicId, TabPublicId,
    TabResourceIdentity, TerminalPublicId, WorkspacePublicId,
};
use crate::resource_mutation::{ResourceMutationMetrics, ResourceMutationPlan};
use crate::resource_selector::{
    ResolvedResourceSlots, ResourceSelectorContext, resolve_resource_selectors,
};
use crate::sizing_policy::{
    TerminalDeviceKind, TerminalGridSize, TerminalSizingEngine, TerminalSizingParticipant,
    TerminalSizingPolicy, TerminalSizingReason, TerminalSizingState,
};
use crate::surface::{DefaultColors, Surface, SurfaceOptions};
use crate::terminal_end::TerminalEnd;
use crate::terminal_host::TerminalId;
#[cfg(any(test, feature = "test-support"))]
use crate::terminal_host_protocol::TerminalExit;
use crate::terminal_host_runtime::TerminalHostIdentity;
#[cfg(any(unix, windows))]
use crate::terminal_host_runtime::TerminalHostLiveness;
use crate::workspace_registry::{
    AgentHookPendingFailure, FrontendProjection, ProjectionCommit,
    RESOURCE_API_FRONTEND_PROJECTION_SCHEMA_VERSION, RegistryBrowser, RegistryBrowserReconnect,
    RegistryCommit, RegistryLayoutNode, RegistryPane, RegistrySnapshot, RegistryTab,
    RegistryTerminal, RegistryViewport, RegistryWorkspace, ResourceChange, ResourceEffectOutcome,
    ResourceEffectPreparation, ResourcePatch, ResourcePatchCommit, ResourceTopologySnapshot,
    ResourceWorkspaceLedger, TerminalLifecycle, TerminalOnExit, TerminalRegistrySnapshot,
    WorkspaceMutation, WorkspaceRegistry,
};
use crate::{
    PairingChallenge, PairingDecision, PairingError, PaneId, ScreenId, SplitDir, SplitId,
    SurfaceId, SurfaceKind, WorkspaceId,
};

pub type SurfaceResizeReporter = Arc<dyn Fn(SurfaceId, (u16, u16), Option<u64>) + Send + Sync>;

/// Receives diagnostics that must not be written to a frontend's terminal.
///
/// The core can report from reconnect worker threads while a client owns a
/// raw terminal. The frontend supplies a durable sink, such as its client
/// log, so the core does not need to know how diagnostics are persisted.
pub type DiagnosticReporter = Arc<dyn Fn(&str) + Send + Sync + 'static>;

#[cfg(any(test, feature = "test-support"))]
type WorkspaceRenameHook = Arc<dyn Fn(&WorkspacePublicId) + Send + Sync>;
#[cfg(any(test, feature = "test-support"))]
type WorkspaceDeltaBeforeEmitHook = Arc<dyn Fn(u64) + Send + Sync>;
#[cfg(any(test, feature = "test-support"))]
type TerminalReservationHook = Arc<dyn Fn(&str) + Send + Sync>;
type RestoredViewport = (std::collections::BTreeMap<SplitId, f32>, Option<f32>, Vec<LayoutColumn>);

/// Startup diagnostics kept until the frontend installs its sink.
const MAX_PENDING_DIAGNOSTICS: usize = 8;
const WORKSPACE_KEY_MAX_BYTES: usize = 256;
const WORKSPACE_NAME_MAX_BYTES: usize = 1_024;
/// How long a closed terminal's host gets to end its programs (SIGHUP, grace,
/// SIGTERM, grace, SIGKILL) and publish its exit.
const TERMINAL_HOST_CLOSE_WAIT: Duration = crate::terminal_host_runtime::HOST_TERMINATE_WAIT;
const TERMINAL_READER_SHUTDOWN_TIMEOUT: Duration = Duration::from_secs(1);

/// The index `delta` steps from `active` in a ring of `len` items (`len > 0`,
/// `active < len`). `delta` comes from a client and can be any `isize`: it is
/// reduced into the ring first, so the sum is below `2 * len` and never overflows.
pub fn ring_step(active: usize, delta: isize, len: usize) -> usize {
    let len_signed = isize::try_from(len).unwrap_or(isize::MAX);
    let step = usize::try_from(delta.rem_euclid(len_signed)).unwrap_or(0);
    active.saturating_add(step) % len
}

/// A durable client install identity: non-empty, at most 128 ASCII graphic
/// bytes. Shared by per-client focus memory and per-client notification reads.
pub fn validate_client_id(client_id: &str) -> anyhow::Result<()> {
    if client_id.is_empty()
        || client_id.len() > 128
        || !client_id.bytes().all(|byte| byte.is_ascii_graphic())
    {
        anyhow::bail!("bad request: invalid client_id");
    }
    Ok(())
}

#[cfg(any(test, feature = "test-support"))]
type ScreenCreatedHook = Box<dyn FnOnce(SurfaceId) + Send>;

#[cfg_attr(all(feature = "test-support", not(test)), allow(dead_code))]
pub struct Mux {
    /// The journal writer's only lock; declared first to drop first (see `RegistryConnection`).
    pub registry_connection: Arc<crate::workspace_registry::RegistryConnection>,
    /// The control socket actually bound at startup, including an explicit
    /// --socket path. Internal clients must not reconstruct it from session.
    pub bound_socket_path: OnceLock<std::path::PathBuf>,
    /// Serializes durable commits and their projection; lock order: registry, connection, state.
    pub workspace_registry: SignaledMutex<WorkspaceRegistry>,
    pub session_public_id: SessionPublicId,
    pub machine_public_id: crate::resource::MachinePublicId,
    /// The launch keys (plans/cmux-next/identity.md section 2).
    launch_identity: crate::launch_credential::LaunchIdentity,
    /// Control-socket admission counters, shared with the accept loop.
    connection_stats: Arc<crate::diagnostics::ConnectionStats>,
    /// The registry's id and generation, fixed when it opened: read without
    /// its lock, which durable commits hold.
    registry_identity: (String, String),
    /// The session snapshot's committed rows and their read-only connection
    /// (`resource_api/committed_snapshot.rs`); `None` for an in-memory registry.
    pub committed_snapshots: Option<crate::resource_api::CommittedSnapshots>,
    /// Clone of the registry's projection spans, read without its lock.
    resource_projection_stats: Arc<crate::diagnostics::ResourceProjectionStats>,
    started_at: Instant,
    /// The route generations of `state`'s routing tables, read without the session lock
    /// (`crate::route_table::RouteGenerations`).
    pub route_generations: crate::route_table::RouteGenerations,
    pub state: signaled_mutex::StateMutex,
    subscribers: MuxEventBroadcaster,
    config_reload: Mutex<ConfigReloadState>,
    config_reload_changed: Condvar,
    next_id: AtomicU64,
    next_notification_id: AtomicU64,
    next_active_at: AtomicU64,
    next_in_process_resize_owner: AtomicU64,
    pub surface_options: Mutex<SurfaceOptions>,
    provider_workspace: Mutex<ProviderWorkspaceState>,
    /// `provider_workspace.managed`, readable under the registry and state
    /// locks (the provider lock orders before them; the flag is one-way).
    provider_managed: AtomicBool,
    workspace_lifecycles: Mutex<HashMap<WorkspaceId, Weak<Mutex<()>>>>,
    pending_workspace_surfaces: Mutex<HashMap<SurfaceId, WorkspaceId>>,
    client_sizing_lifecycle: Mutex<()>,
    client_sizing: sizing_fast_path::SizingMutex,
    /// Per-client focus memory (client-focus-v1): the most recent focus each
    /// client id reported, so a reconnecting client restores its own view
    /// instead of the shared session focus. In-memory and bounded; a mux
    /// restart degrades to the tree's own focus markers.
    client_focus_memory: Mutex<Vec<ClientFocusRecord>>,
    /// The session's most recently reported focus from any client
    /// (client-focus-v1): the adoption default for a later attach that has
    /// no per-client memory. Focus reports only write this record and the
    /// per-client memory; they never move the live shared focus, so other
    /// attached clients stay where they are.
    last_reported_focus: Mutex<Option<(PaneId, Option<usize>)>>,
    conversations: crate::conversation_store::ConversationHost,
    /// The Chief registry (chief_registry.rs), opened on first use.
    chiefs: crate::chief_registry::ChiefHost,
    /// The cloud conversations proxy and the host replica publisher, installed
    /// by a binary that has a cloud transport (mux/cloud_conversations.rs).
    cloud: cloud_conversations::CloudServices,
    /// The history search index (`history-search-v1`), installed by the
    /// binary with its feeds; absent otherwise.
    history_search: OnceLock<crate::history_search::HistorySearch>,
    #[cfg(any(test, feature = "test-support"))]
    client_resize_before_apply: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    #[cfg(any(test, feature = "test-support"))]
    terminal_move_before_projection: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    #[cfg(any(test, feature = "test-support"))]
    tab_changed_after_decorations: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    #[cfg(any(test, feature = "test-support"))]
    client_rollback_before_wait: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    #[cfg(any(test, feature = "test-support"))]
    workspace_close_before_empty_check: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    #[cfg(any(test, feature = "test-support"))]
    workspace_close_after_selector_resolution: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    #[cfg(any(test, feature = "test-support"))]
    workspace_delta_before_emit: Mutex<Option<WorkspaceDeltaBeforeEmitHook>>,
    #[cfg(any(test, feature = "test-support"))]
    resource_rename_after_selector_resolution: Mutex<Option<WorkspaceRenameHook>>,
    #[cfg(any(test, feature = "test-support"))]
    layout_apply_after_workspace_reservation: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    #[cfg(any(test, feature = "test-support"))]
    terminal_create_after_empty_check: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    #[cfg(any(test, feature = "test-support"))]
    terminal_create_after_materialization_lock: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    #[cfg(any(test, feature = "test-support"))]
    terminal_create_after_workspace_reservation: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    #[cfg(any(test, feature = "test-support"))]
    terminal_spawn_after_cell_pixel_snapshot:
        Mutex<Option<TerminalSpawnAfterCellPixelSnapshotHook>>,
    #[cfg(any(test, feature = "test-support"))]
    terminal_spawn_before_cell_pixel_reconcile:
        Mutex<Option<TerminalSpawnBeforeCellPixelReconcileHook>>,
    #[cfg(any(test, feature = "test-support"))]
    terminal_create_after_terminal_reservation: Mutex<Option<TerminalReservationHook>>,
    pending_terminal_hosts: Mutex<HashMap<SurfaceId, TerminalHostIdentity>>,
    program_resume: Mutex<program_resume::ProgramResumeState>, // OSC 7577 (program_resume.rs)
    reserved_in_process_terminals: Mutex<HashMap<SurfaceId, TerminalHostIdentity>>,
    #[cfg(any(test, feature = "test-support"))]
    viewport_split_after_spawn: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    /// Runs in an effectful topology operation after its intent is marked
    /// executing and before the effect runs (tests).
    #[cfg(any(test, feature = "test-support"))]
    topology_effect_before_execute: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    #[cfg(any(test, feature = "test-support"))]
    resource_mutation_metrics: Mutex<Option<ResourceMutationMetrics>>,
    #[cfg(any(test, feature = "test-support"))]
    resource_projection_before_commit: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    #[cfg(any(test, feature = "test-support"))]
    resource_close_before_commit: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    /// Runs in a browser target adoption after its commit failed and before
    /// its rollback closes the adopted tab (tests).
    #[cfg(any(test, feature = "test-support"))]
    browser_adopt_before_rollback: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    #[cfg(any(test, feature = "test-support"))]
    resource_close_after_commit: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    /// Runs in a state mutation after its apply step (inside its open
    /// registry transaction) and in a terminal progress publish after its
    /// session read: a test stands in for a slow write there.
    #[cfg(any(test, feature = "test-support"))]
    state_commit_after_apply: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    #[cfg(any(test, feature = "test-support"))]
    layout_undo_before_commit: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    #[cfg(any(test, feature = "test-support"))]
    resource_close_cleanup: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    /// Runs in a session journal stream that caught up on its database
    /// reader, just before it moves to the shared ring (tests).
    #[cfg(any(test, feature = "test-support"))]
    pub journal_stream_before_ring_switch: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    browser_providers: Arc<BrowserProviderRegistry>,
    browser_runtime: Mutex<Option<Arc<BrowserRuntime>>>,
    active_render_attachments: Arc<AtomicUsize>,
    deadline_fanout_pool: DeadlineFanoutPool,
    kitty_image_budget: Mutex<KittyImageBudgetState>,
    kitty_image_budget_changed: Condvar,
    /// App byte-backend terminals (`app_terminals.rs`), by catalog surface.
    app_terminals: Mutex<HashSet<SurfaceId>>,
    #[cfg(debug_assertions)]
    terminal_host_reconnect_completion_failures: AtomicU64,
    #[cfg(debug_assertions)]
    terminal_host_test_disconnect_after_spawn_ms: AtomicU64,
    /// Tests: how many hosted readers' frame demultiplexers fail to start.
    #[cfg(any(test, feature = "test-support"))]
    host_frames_spawn_failures: AtomicU64,
    #[cfg(any(test, feature = "test-support"))]
    kitty_image_budget_operation: Mutex<Option<KittyImageBudgetOperationHook>>,
    cell_pixel_lifecycle: Mutex<()>,
    next_cell_pixel_generation: AtomicU64,
    cell_pixels: Mutex<(u16, u16)>,
    pending_cell_pixels: Mutex<Option<PendingCellPixelUpdate>>,
    cell_pixel_retries: Mutex<CellPixelRetryQueue>,
    #[cfg(any(test, feature = "test-support"))]
    cell_pixel_before_publish: Mutex<Option<CellPixelBeforePublishHook>>,
    #[cfg(any(test, feature = "test-support"))]
    cell_pixel_operation: Mutex<Option<CellPixelOperationHook>>,
    #[cfg(any(test, feature = "test-support"))]
    cell_pixel_fanout_timeout: Mutex<Option<Duration>>,
    default_colors: crate::lock_rank::RankedMutex<DefaultColors>,
    durable_terminal_defaults: AtomicBool,
    sidebar_plugin: Mutex<SidebarPluginRuntime>,
    journal_plugin: crate::journal_plugin::JournalPluginRuntime,
    /// Terminal output and agent events for the held journal plugin's watch
    /// (`mux/journal_plugin_demand.rs`).
    journal_plugin_demand: journal_plugin_demand::DemandTap,
    machine_usage: Mutex<Option<MachineUsage>>,
    agent_records: Mutex<HashMap<TerminalPublicId, TerminalAgentRecord>>,
    /// Each terminal agent's last prompt and reply, memory only (`agent_prompts.rs`).
    agent_prompts: Mutex<agent_prompts::AgentTexts>,
    agent_hook_fences: Mutex<HashMap<TerminalPublicId, HookFence>>,
    /// Orders durable hook catch-up and live projection as one operation.
    agent_hook_projection: Mutex<()>,
    /// Which hook reports change nothing the journal holds (`agent_hooks_at_rest.rs`).
    agent_hooks_at_rest: agent_hooks_at_rest::AgentHooksAtRest,
    /// Which plugin reports repeat the roster (`agent_plugin_reports_at_rest.rs`).
    agent_plugin_reports_at_rest: agent_plugin_reports_at_rest::AgentPluginReportsAtRest,
    /// Live, never-persisted presence per terminal (`agent_presence.rs`).
    agent_presence: Mutex<HashMap<TerminalPublicId, agent_presence::PresenceSlot>>,
    /// Child agents each terminal agent runs past its turn, memory only (`agent_hook_children.rs`).
    agent_hook_children: Mutex<HashMap<TerminalPublicId, agent_hook_children::HookChildren>>,
    agent_roster: Mutex<AgentRosterHost>,
    agent_roster_worker: agent_roster_fold::AgentRosterWorker,
    agent_message_pump: agent_message_pump::AgentMessagePump,
    /// Terminal agents' warm compaction timer (`terminal_warm_compact.rs`).
    terminal_warm_compact: terminal_warm_compact::TerminalWarmCompact,
    #[cfg(unix)]
    agent_chat_notices: agent_chat_notices::AgentChatNoticesWake,
    /// The chat-index project import's wake (`project_chats.rs`).
    #[cfg(unix)]
    project_chats: project_chats::ProjectChatsWake,
    /// Every ACP chat acpmux knows, for `chat.list` (`chat_index.rs`).
    chat_index: chat_index::ChatIndex,
    /// The editor and app project sources' file watch (`state/project_watch.rs`).
    pub project_watch: crate::state::project_watch::ProjectWatch,
    /// Nonterminal notifications remain placement-local. Terminal unread state is keyed by
    /// stable content identity so every view of one terminal shares the same attention marker.
    placement_notifications: Mutex<HashMap<SurfaceId, SurfaceNotification>>,
    terminal_notifications: Mutex<HashMap<TerminalPublicId, SurfaceNotification>>,
    /// Records finished shell commands (`terminal-command-history-v1`). Off
    /// until a trusted client turns it on (`set-terminal-command-history`);
    /// never persisted, so a restarted daemon records nothing until asked
    /// again. The rows live in the workspace registry (`terminal_commands`).
    terminal_command_history: AtomicBool,
    /// Keeps each terminal's newest finished command in memory for a parked
    /// tab's record: follows `workspaces.freeing.enabled` (`mux/settings.rs`).
    terminal_last_command: AtomicBool,
    /// The command history worker's bounded queue (`mux/command_history.rs`).
    command_history_worker: Mutex<Option<SyncSender<command_history::CommandHistoryMessage>>>,
    /// Makes the durable commits terminal output asks for, off the output readers.
    terminal_publisher: terminal_publisher::TerminalPublisher,
    /// The terminals whose live facts changed (`mux/terminal_live.rs`).
    terminal_live: terminal_live::TerminalLiveLog,
    /// Pinned terminals' last lines and their publisher (`terminal-tail-pin-v1`).
    terminal_tail_pins: Arc<terminal_tail_pins::TerminalTailPins>,
    /// The terminals that printed, for their workspaces' `ports` entries.
    terminal_port_watch: Arc<terminal_port_watch::TerminalPortWatch>,
    notification_ledger: Mutex<VecDeque<ResourceNotification>>,
    /// Per-client read marks. The shared unread marker above answers "does this terminal need
    /// attention on the shared console"; this map answers "has this client install seen this
    /// notification", so several remote clients of one session keep independent unread state.
    notification_reads: Mutex<HashMap<NotificationPublicId, BTreeSet<String>>>,
    /// Notification ids the in-memory ledger evicted whose durable read marks are still to be
    /// pruned: only after a create commits, and only for ids the committed receipts no longer
    /// retain, so a failed create cannot orphan marks the next restart would rebuild.
    notification_read_prunes: Mutex<Vec<NotificationPublicId>>,
    /// The event number and poster of each ledger row this run posted
    /// (`notification_post`), dropped with the row.
    notification_posts: Mutex<HashMap<NotificationPublicId, NotificationPost>>,
    /// The local feed owner's items (mux/feed_local.rs). Lock order: this, then
    /// `workspace_registry`, then `state`; never take it while holding either.
    feed_local: Mutex<cmux_feed_core::Feed>,
    /// Shared presentation metadata (workspace groups and workspace
    /// presentation fields), replaced after each registry commit.
    presentation: Mutex<Arc<crate::workspace_registry::PresentationSnapshot>>,
    /// Git HEAD lookups keyed by directory, with their background refresh.
    git_heads: Arc<presentation::GitHeadCache>,
    /// One revision of everything `list-workspaces` shows (mux/tree_revision.rs).
    tree_revision: tree_revision::TreeRevision,
    resource_machine_service: OnceLock<Arc<dyn crate::ResourceMachineService>>,
    journal_kernel: Arc<crate::journal_kernel::JournalKernel>,
    journal_ingress: crate::journal_ingress::JournalIngressSender,
    /// Terminal output, outside the journal (output_store.rs).
    pub output_store: crate::output_store::OutputStore,
    /// Keys of the incognito (ephemeral) workspaces this run created
    /// (incognito_terminals.rs): a terminal created with its workspace
    /// spawns before the workspace's row is published.
    incognito_workspace_keys: Mutex<HashSet<String>>,
    /// Periodic checkpoint, segment sealing and incremental vacuum worker
    /// (mux/journal_maintenance.rs); `None` for an in-memory session.
    journal_maintenance: Mutex<Option<journal_maintenance::JournalMaintenance>>,
    /// Sealed segment sums `server-stats` `disk` keeps between requests.
    disk_usage: Mutex<crate::diagnostics::DiskUsageCache>,
    /// The one-time stored-output cleanup worker (mux/output_cleanup.rs).
    output_cleanup: output_cleanup::OutputCleanupState,
    /// The maintenance worker's stop and journal-change wake; every
    /// published journal event marks it.
    journal_maintenance_control: Arc<journal_maintenance::JournalMaintenanceControl>,
    journal_hook_dispatcher_started: AtomicBool,
    journal_hook_runtime: Arc<crate::journal_hooks::JournalHookRuntime>,
    /// Wake-only signal for durable journal subscribers. Consumers always
    /// reread SQLite by cursor, so missed or coalesced notifications are safe.
    journal_event_epoch: Mutex<u64>,
    journal_event_changed: Condvar,
    /// True once a skipped terminal-host reconnect checkpoint has been logged.
    /// A machine resume reconnects every hosted terminal at once, so
    /// per-terminal reporting would emit N warnings for one underlying
    /// condition. Cleared when a reconnect checkpoint succeeds again.
    reconnect_checkpoint_skip_reported: AtomicBool,
    journal_retention: journal_retention::JournalRetention,
    /// Frontend-owned sink for diagnostics emitted by background core work.
    /// `OnceLock` keeps the callback immutable after startup and avoids a
    /// mutex on the reconnect hot path. Startup can adopt a hosted surface
    /// before the frontend installs the sink, so the first diagnostics are
    /// retained per mux until the first reporter arrives.
    diagnostic_reporter: OnceLock<DiagnosticReporter>,
    pending_diagnostics: Mutex<Vec<String>>,
    /// Held across one call of `seal_journal_segments`: the owner's sealers
    /// (the maintenance worker, a client's seal, the registry generator)
    /// take turns, so none commits a segment another is preparing.
    journal_seal: Mutex<()>,
    #[cfg(any(test, feature = "test-support"))]
    journal_segment_prepare_hook: Mutex<Option<Box<dyn FnOnce() + Send>>>,
    /// Runs right after a new screen's creation handoff is released, where a
    /// terminal that exits at once can already close its screen.
    #[cfg(any(test, feature = "test-support"))]
    screen_created_hook: Mutex<Option<ScreenCreatedHook>>,
    terminal_exit_waiters: TerminalExitWaiters,
    #[cfg(any(test, feature = "test-support"))]
    terminal_exit_state_queries: AtomicU64,
    /// Keeps a close from removing a just-created surface before legacy
    /// callers have resolved the committed public result back to its runtime.
    /// Creations share it (read) and closes take it alone (write): it orders
    /// a close against creations, never one creation against another, so a
    /// burst of splits does not wait here for each other (SPLIT BURST).
    resource_creation_handoff: RwLock<()>,
    /// Serializes the check-and-create sequence used when an attached local
    /// frontend bootstraps an otherwise empty session.
    initial_bootstrap: Mutex<()>,
    /// The creation fence: held from a creation's prepare through its
    /// projection commit, so a close never sees half a creation. The
    /// creations that wait for it at the same time share one hold
    /// ([`resource_topology::CreationGroups`]).
    resource_creation_execution: Mutex<()>,
    creation_groups: resource_topology::CreationGroups,
    /// Test seams of a burst of creations (`CreationBurstSeams`).
    #[cfg(any(test, feature = "test-support"))]
    creation_burst_seams: resource_topology::CreationBurstSeams,
    #[cfg(unix)]
    agent_cli_job_execution: Mutex<()>,
    resource_creation_active: AtomicBool,
    terminal_adoptions: Mutex<HashSet<String>>,
    /// Turns of a start's first adoption attempts (mux/startup_adoption_gate.rs).
    startup_adoption_gate: Arc<startup_adoption_gate::StartupAdoptionGate>,
    /// Turns of first respawn attempts (mux/terminal_respawn.rs): after a
    /// kill of everything the visible workspace's terminals go first, and at
    /// most `available_parallelism` replay their seeds at once.
    respawn_gate: Arc<startup_adoption_gate::StartupAdoptionGate>,
    /// Notified when an id leaves `terminal_adoptions` (its adoption ended).
    terminal_adoption_ended: Condvar,
    /// Terminals a request waits on (`wait_for_terminal_adoption`): their
    /// adoption starts without waiting for the owner to say ready.
    terminal_adoptions_now: Mutex<HashSet<String>>,
    /// Restored tab names, by tab slot, for terminals that adopt after the
    /// start: the surface takes its tab's name when it arrives. A leaf lock.
    restored_tab_names: Mutex<HashMap<SurfaceId, String>>,
    /// Lets a start's adoption threads go before the owner says ready: a
    /// creation the crash interrupted waits on its host's adoption.
    startup_adoptions_released: AtomicBool,
    /// Terminals the start kept, by host id: for a terminal holder that was
    /// late (mux/holder_late.rs), until the late thread re-attached or ended
    /// them, or for the next start (the holder runs the shell and the
    /// re-attach failed), for the life of this owner. A creation that waits
    /// on one of them does not hold the start back. A leaf lock.
    late_holder_terminals: Mutex<HashSet<String>>,
    /// The laps of this owner's open (registry, restore, adoption), until the owner's start
    /// takes them, and the start line with the laps after ready (mux/startup_record.rs).
    startup_timings: startup_record::StartupLaps,
    /// Terminals with a possibly live host and no runtime surface (R41),
    /// keyed by public terminal id (`term_…`, what the tab JSON reads), with
    /// the host terminal id. A leaf lock: nothing else is locked under it.
    pending_terminals: Mutex<HashMap<String, (String, PendingTerminal)>>,
    /// Typed ends (`TerminalEnd::wire_json`) of ended terminals that have no
    /// runtime surface, keyed by public terminal id. A leaf lock.
    terminal_ends: Mutex<HashMap<String, Value>>,
    /// Cause of each terminal's last host loss, by public id (cx-0tgl).
    terminal_loss_causes: Mutex<loss_causes::LossCauses>,
    terminal_exit_detaches: Arc<TerminalExitDetachTracker>,
    terminal_adoption_insert_failures: AtomicU64,
    template_completion_failures: AtomicU64,
    server_lifecycle_ready: AtomicBool,
    shutting_down: AtomicBool,
    /// When this owner's session (and the previous owner's) was shutting
    /// down: signal exits then are host losses (`session-shutdown`).
    session_shutdown: crate::session_shutdown::SessionShutdownClock,
    /// Detaches of live signal exits that wait out the session shutdown
    /// lead (`session-shutdown`, logout race).
    exit_settles: Arc<exit_settle::ExitSettleTimer>,
    terminal_respawns: terminal_respawn::TerminalRespawns,
    /// Called after `request_daemon_shutdown`, so the owner loop that waits
    /// for it blocks instead of polling the flag.
    daemon_shutdown_waker: Mutex<Option<Box<dyn Fn() + Send + Sync>>>,
    /// The daemon's connection table behind its port (clients_port.rs). `server` reads the table itself
    /// with `Mux::control_clients()`.
    pub clients: crate::clients_port::ClientsSlot,
    /// The daemon's app supervisor slot (`app-screens-v1` checks installs). The connection table holds a
    /// clone: a connection that leaves ends its app calls.
    pub apps: Arc<crate::apps::AppsSlot>,
    /// The local Tasks owner link of the routed `tasks` namespace (tasks_link.rs).
    pub tasks: crate::tasks_link::TasksLink,
    /// Script sessions by connection (`script-*`, crate::scripts). The connection table holds a clone.
    pub scripts: Arc<crate::scripts::ScriptsSlot>,
    pub browser_host: crate::browser_host::BrowserHostSupervisor,
    pub remote_host: crate::remote_host::RemoteHostSupervisor,
    /// Agent tickets and the agent share's auto-off (remote_host/agent_share.rs).
    pub remote_agents: Arc<crate::remote_host::agent_share::AgentShare>,
    /// The Linux and Windows Computer Use worker (computer_use_host.rs).
    pub computer_use: crate::computer_use_host::ComputerUseHost,
    /// What the app's menu bar may list of the workers' Computer Use sessions (computer_use_reaper.rs).
    pub computer_use_reaper: crate::computer_use_reaper::Reaper,
    /// R-DAEMON-STATE stage S1 (`CMUX_TUI_RDS_INPUT`), shared with the connection table: the line and key
    /// paths read published facts and routes instead of taking the registry and session locks.
    pub input_lane: Arc<crate::rds_switch::InputLaneSwitch>,
    /// One whole-tree `list-workspaces` build for concurrent readers.
    pub tree_reply_flight: crate::tree_reply_flight::TreeReplyFlight,
    /// The ring of changed workspace ids for `list-workspaces {since}`
    /// (workspace_delta.rs; the request side is server/list_workspaces_delta.rs).
    pub workspace_delta: crate::workspace_delta::WorkspaceDelta,
    /// Guarded chat moves (`agent-transfer-v1`, server/agent_transfer.rs).
    #[cfg(unix)]
    pub agent_transfers: crate::agent_transfer_state::AgentTransfers,
    /// A Cloud machine's agents' requests for files of the person's Mac
    /// (`access-request-v1`, server/agent_transfer/access_requests.rs).
    #[cfg(unix)]
    pub access_requests: crate::access_request_store::AccessRequests,
    /// VM activity facts for `subscribe-activity` (server/activity.rs).
    pub activity: crate::activity_stream::ActivityStream,
    idle_close: Mutex<idle_close::IdleCloseTracker>,
    /// Wakes the idle-close reaper when a policy changes.
    idle_close_waker: Mutex<Option<std::sync::mpsc::Sender<idle_close::ReaperMessage>>>,
    /// A launch failed for lack of PTYs: the next reclaim pass runs at once (`pty_reclaim.rs`).
    pty_reclaim_forced: AtomicBool,
    /// The idle freeing timer (`workspaces.freeing.*`, `idle_freeing.rs`).
    idle_freeing: idle_freeing::IdleFreeing,
    /// Hosts of closed terminals that were asked to exit.
    terminal_host_closes: Arc<host_close::TerminalHostCloses>,
    /// Reap grace period for unplaced terminals, in milliseconds.
    terminal_reap_grace_ms: AtomicU64,
    creating_inputs: creating_input::CreatingInputs,
    /// The reaper's event receiver while it runs, and its announcement.
    terminal_reaper: Mutex<terminal_reap::TerminalReaperSlot>,
    /// The launch snapshot file while its writer runs (`launch-snapshot-v1`).
    launch_snapshot_path: Mutex<Option<std::path::PathBuf>>,
    /// Immediate-write requests to that writer (`flush-launch-snapshot`).
    launch_snapshot_flush: Mutex<Option<Arc<crate::launch_snapshot_flush::LaunchSnapshotFlush>>>,
    /// The settings owner (the settings file), started on first use or at
    /// daemon start (mux/settings.rs).
    settings: settings::SettingsSlot,
    /// The keybindings.json owner, beside the settings file (mux/keybindings.rs).
    keybindings: keybindings::KeybindingsSlot,
    /// Parallel terminal host launches and reaps (`terminal_work`).
    terminal_work: terminal_work::TerminalWorkPool,
    /// Hosts launched ahead of their creation, by reserved terminal id.
    #[cfg(any(unix, windows))]
    prelaunched_terminals: Mutex<HashMap<String, terminal_work::PrelaunchedTerminal>>,
    #[cfg(unix)]
    pub image_pastes: crate::image_paste::ImagePasteStore,
    /// Shell mode's commands on this machine (`shell-runs-v1`, `server/shell_wire.rs`).
    #[cfg(unix)]
    pub shell_runs: crate::shell_runs::ShellRuns,
    /// The history module's session state: journal folds and revision.
    pub history: crate::history_ops::HistoryHost,
    pub surface_operation_admission:
        Arc<crate::worker_admission::ServerSurfaceOperationAdmission>,
    pairing: PairingBroker,
    #[cfg(any(test, feature = "test-support"))]
    test_surface_runtime: bool,
    pub session: String,
}

#[derive(Clone)]
struct RestoredResourceContent {
    slot: SurfaceId,
    identity: TabResourceIdentity,
    name: Option<String>,
    browser: Option<RegistryBrowser>,
}

struct RestoredResourceState {
    state: State,
    next_id: u64,
    contents: Vec<RestoredResourceContent>,
}

#[cfg(any(unix, windows))]
struct RestoredTerminalBinding {
    public_id: TerminalPublicId,
    placements: Vec<(SurfaceId, TabResourceIdentity)>,
}

impl Mux {
    /// Resolve one public resource path from a single live-state snapshot.
    /// Direct content IDs use the reverse resource indexes and never trigger
    /// a registry snapshot or process query.
    #[track_caller]
    pub fn resolve_resource_path(
        &self,
        target: crate::ResourceTarget,
        selectors: &crate::ResourceSelectors,
    ) -> Result<crate::ResolvedResourcePath, ResourceError> {
        // Session and machine identity never change for the life of a mux, so
        // selector resolution must not queue behind the registry mutex, which
        // the journal writer holds across every fsync.
        let state = self.state.lock().unwrap();
        resolve_resource_selectors(
            &state,
            ResourceSelectorContext {
                machine_id: &self.machine_public_id,
                machine_name: None,
                session_id: &self.session_public_id,
                session_name: &self.session,
                in_process_host: Some(&|host: &str| self.in_process_terminal_by_host(host)),
            },
            target,
            selectors,
        )
        .map(|resolved| resolved.path)
    }

    fn resolve_resource_path_in_state(
        &self,
        state: &State,
        registry: &WorkspaceRegistry,
        target: crate::ResourceTarget,
        selectors: &crate::ResourceSelectors,
    ) -> Result<ResolvedResourceSlots, ResourceError> {
        resolve_resource_selectors(
            state,
            ResourceSelectorContext {
                machine_id: registry.machine_id(),
                machine_name: None,
                session_id: registry.session_id(),
                session_name: &self.session,
                in_process_host: Some(&|host: &str| self.in_process_terminal_by_host(host)),
            },
            target,
            selectors,
        )
    }

    /// A fresh single-tab pane wrapping `surface`.
    fn make_pane(&self, surface: SurfaceId) -> anyhow::Result<(PaneId, Pane)> {
        let id = self.next_id();
        let active_at = self.next_active_at();
        Ok((
            id,
            Pane {
                id,
                public_id: PanePublicId::random()?,
                name: None,
                tabs: vec![surface],
                active_tab: 0,
                active_at,
                focused_at: 0,
            },
        ))
    }

    /// The routing tables as of the last finished change of the session state, for a read that walks them with no
    /// lock (the session snapshot). With stage S1 off they are not published: one short state lock hold copies
    /// the tables' `Arc`s, never a walk.
    #[track_caller]
    pub fn published_routes(
        &self,
    ) -> anyhow::Result<Arc<crate::route_table::RouteSnapshot>> {
        if self.input_lane.on() {
            let routes = self.state.routes();
            if !self.state.is_poisoned() {
                return Ok(arc_swap::Guard::into_inner(routes));
            }
        }
        let state =
            self.state.lock().map_err(|_| anyhow::anyhow!("the session state is poisoned"))?;
        Ok(Arc::new(crate::route_table::RouteSnapshot::of(&state)))
    }

    #[track_caller]
    pub fn surface(&self, id: SurfaceId) -> Option<Arc<Surface>> {
        // The last finished change's routes, no lock (R-DAEMON-STATE S1); loaded before the poison check (poison
        // never clears), and a poisoned state takes the old read, which fails as it does.
        if self.input_lane.on() {
            let routes = self.state.routes();
            if !self.state.is_poisoned() {
                return routes.surface(id);
            }
        }
        let state = self.state.lock().unwrap();
        state.surfaces.get(&id).or_else(|| state.terminal_runtime_by_id(id)).cloned()
    }

    /// The catalog owner of `terminal_id`; recovers a poisoned state, as the shutdown that calls it does (the output
    /// store's last write looks terminals up here, inside `Mux::drop`).
    #[track_caller]
    pub fn terminal_resource_surface(
        &self,
        terminal_id: &TerminalPublicId,
    ) -> Option<Arc<Surface>> {
        self.state
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .terminal_catalog
            .get(terminal_id)
            .cloned()
    }

    #[cfg(any(test, feature = "test-support"))]
    pub fn remove_surface_runtime_for_test(&self, id: SurfaceId) -> Option<Arc<Surface>> {
        self.state.lock().unwrap().surfaces.remove(&id)
    }

    /// Turns R-DAEMON-STATE stage S1 (the input lane) on or off for this mux (tests).
    #[cfg(any(test, feature = "test-support"))]
    pub fn set_input_lane_for_test(&self, on: bool) {
        self.state.set_route_publishing_for_test(on);
        self.clients.set_input_lane_for_test(on);
        self.remote_relay().peers.set_publishing_for_test(on);
        self.surface_operation_admission.set_lock_free_for_test(on);
        self.client_sizing.set_publishing_for_test(on);
        self.activity.set_lock_free_for_test(on);
    }

    #[cfg(any(test, feature = "test-support"))]
    pub fn insert_surface_runtime_for_test(&self, surface: Arc<Surface>) {
        let previous = self.state.lock().unwrap().surfaces.insert(surface.id, surface);
        assert!(previous.is_none(), "test surface id already exists");
    }

    #[cfg(any(test, feature = "test-support"))]
    pub fn remove_terminal_catalog_for_test(
        &self,
        terminal_id: &TerminalPublicId,
    ) -> Option<Arc<Surface>> {
        let mut state = self.state.lock().unwrap();
        state.remove_catalog_terminal(terminal_id)
    }

    /// Run `f` with the session state.
    ///
    /// The state lock is held for the duration of `f`; do not call back
    /// into `Mux` methods that take it (`surface()`, `close_pane()`, ...).
    #[track_caller]
    pub fn with_state<R>(&self, f: impl FnOnce(&State) -> R) -> R {
        f(&self.state.lock().unwrap())
    }

    pub fn surface_count(&self) -> usize {
        self.state.lock().unwrap().surfaces.len()
    }

    fn active_surface_in_state(state: &State) -> Option<SurfaceId> {
        let pane = state.active_pane()?;
        state.panes.get(&pane)?.active_surface()
    }

    pub fn active_surface(&self) -> Option<SurfaceId> {
        self.with_state(Self::active_surface_in_state)
    }

    #[track_caller]
    fn workspace_key_for_pane(&self, pane: PaneId) -> Option<String> {
        let state = self.state.lock().unwrap();
        let (workspace, _) = state.screen_of(pane)?;
        Some(state.workspaces[workspace].key.clone())
    }

    /// Reconcile a surface whose child exited before its tree insert
    /// completed. Hosted terminals commit their exit and detach every view;
    /// local terminals are reaped after the creator closes the insert race.
    fn reap_if_dead(self: &Arc<Self>, surface: &Arc<Surface>) {
        if surface.is_dead() {
            // A never-started lazy tab is parked, not reaped
            // (mux/terminal_respawn/lazy.rs). Its park waits for the end of
            // its creating request: a park inside the creation is overwritten
            // when the creation commits the tab and its terminal.
            #[cfg(unix)]
            if surface
                .terminal_host_identity()
                .is_some_and(|host| self.lazy_never_started(&host.terminal_id))
            {
                return;
            }
            if self.resource_creation_active.load(Ordering::Acquire) {
                // The reader's exit callback is fenced by the creation
                // execution lock. It will reap this surface after the public
                // creation batch and any legacy runtime handoff complete.
                return;
            }
            if let Some(identity) = self.resource_terminal_host_identity(surface) {
                if let Err(error) =
                    self.mark_hosted_surface_exited(surface, "host-exited-before-attach")
                {
                    self.emit(MuxEvent::Status(format!(
                        "could not persist terminal {} exit: {error}",
                        surface.id
                    )));
                    self.schedule_exited_terminal_detach(
                        identity.terminal_id,
                        surface,
                        "host-exited-before-attach",
                    );
                    return;
                }
                return;
            }
            self.remove_surface_after_registry(surface.id);
            return;
        }
        // The surface's workspace comes from the placement indexes: no walk of the workspace list.
        // The scan stays for the transient state where the indexes lack the placement.
        let workspace_key = {
            let state = self.state.lock().unwrap();
            let indexed = state
                .pane_of(surface.id)
                .and_then(|pane| state.screen_of(pane))
                .and_then(|(workspace, _)| state.workspaces.get(workspace))
                .map(|workspace| workspace.key.clone());
            indexed.or_else(|| {
                #[cfg(test)]
                crate::walk_counters::workspace_list_walked(state.workspaces.len());
                state.workspaces.iter().find_map(|workspace| {
                    workspace
                        .screens
                        .iter()
                        .any(|screen| screen_tabs(&state, screen).contains(&surface.id))
                        .then(|| workspace.key.clone())
                })
            })
        };
        if let Some(workspace_key) = workspace_key {
            let _ = surface.persist_host_workspace(&workspace_key);
        }
    }
}

impl Drop for Mux {
    fn drop(&mut self) {
        if let Some(maintenance) =
            self.journal_maintenance.get_mut().unwrap_or_else(PoisonError::into_inner).take()
        {
            maintenance.stop();
        }
        self.stop_output_cleanup();
        self.journal_plugin.shutdown();
        self.finalize_terminal_journal("mux drop", false);
        self.journal_kernel.shutdown();
        if let Ok(runtime) = self.browser_runtime.get_mut()
            && let Some(runtime) = runtime.take()
        {
            runtime.shutdown();
        }
    }
}

#[cfg(any(test, feature = "test-support"))]
#[doc(hidden)]
#[path = "mux/test_fixtures_tests.rs"]
pub mod test_fixtures;

#[cfg(test)]
pub mod tests;
