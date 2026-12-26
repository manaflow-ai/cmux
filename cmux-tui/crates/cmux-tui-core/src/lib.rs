//! Terminal multiplexer core.
//!
//! Owns the workspace → screen → pane → tab tree and each tab's runtime
//! (a PTY child whose output feeds a libghostty-vt terminal). A workspace
//! holds screens; each screen is a binary split tree of panes; each pane
//! holds one or more tabs, and each tab is a [`Surface`]. Frontends (the
//! bundled TUI, or the cmux app over the control socket) subscribe to
//! [`MuxEvent`]s and read surface state; they never own terminal state
//! themselves, which is what makes the backend attachable.

mod agent_hooks;
mod agent_status;
pub mod backoff;
mod browser;
mod browser_provider;
pub mod diagnostics;
pub mod event_pattern;
mod event_bus;
#[cfg(unix)]
mod image_paste;
#[cfg(unix)]
mod image_paste_file;
#[cfg(unix)]
mod image_paste_ownership;
#[cfg(unix)]
mod image_paste_recovery;
#[cfg(unix)]
mod image_paste_storage;
mod journal_checkpoint;
mod journal_hooks;
mod journal_ingress;
mod journal_kernel;
mod journal_plugin;
mod journal_reducers;
mod model;
mod mux;
mod output_store;
mod pairing;
pub mod provider_management;
#[cfg(unix)]
mod pty_write;
pub mod resource;
mod resource_api;
mod resource_mutation;
pub mod resource_name;
mod resource_router;
mod resource_screen;
mod resource_selector;
mod resource_tab;
mod shell_integration;
mod short_id;
mod sidebar_resource;
pub mod sizing_policy;
mod stream_interrupt;
mod surface;
mod terminal_command;
mod terminal_metadata;
mod workspace_registry;

pub mod layout;
pub mod platform;
pub mod server;
pub mod terminal_host;
pub mod terminal_host_protocol;
pub mod terminal_host_runtime;
#[cfg(unix)]
pub mod unix_process_scope;
pub mod wait_pattern;

pub use agent_hooks::{
    AGENT_HOOK_MANIFEST_VERSION, AGENT_HOOK_PRODUCER_ID, agent_hook_journal_ingress,
    hook_monotonic_now, stamp_agent_hook_monotonic, stamp_agent_hook_observed_at,
};
pub use agent_status::AgentStatus;
pub use browser::{BrowserFailure, TRANSPORT_SAFE_CAPTURE_MEGAPIXELS, normalize_url};
pub use event_bus::{MuxEventBroadcaster, MuxEventReceiver};
pub use journal_ingress::{FrontendFocusTarget, FrontendJournalEvent};
pub use journal_plugin::{JournalPluginOptions, JournalPluginRuntime};
pub use layout::{
    DEFAULT_VIEWPORT_PANE_WIDTH, ExactSplitResize, ExactViewportSplitResize, LayoutResult,
    MAX_VIEWPORT_PANE_WIDTH, MIN_VIEWPORT_PANE_WIDTH, Rect, SplitEdge, SplitResize,
    ViewportColumnRect, ViewportLayoutResult, VirtualRect, directional_neighbor,
    exact_split_for_pane_edge, exact_split_for_pane_edge_with_viewport, layout_screen,
    layout_screen_with_viewport, split_for_pane_edge, split_sides, zellij_default_pane_layout,
};
pub use model::{Node, Pane, Screen, State, ViewportColumn, Workspace};
pub use mux::{
    AgentRecord, AgentSource, AgentState, AppliedLayout, AppliedPane, CellPixelUpdate,
    CellPixelUpdateFailure, ConfigReloadError, DiagnosticReporter, Direction, GraphicsStatus,
    LayoutLeafSpec, LayoutRatioError, LayoutSpec, LayoutUndoError, LayoutUndoResult, MachineUsage,
    Mux, MuxEvent, NotificationEvent, NotificationLevel, ProviderWorkspaceAuthority,
    ProviderWorkspaceAuthorityStatus, ProviderWorkspaceAuthorityUpdateError, ResourceNotification,
    RunPlacement, SidebarPluginOptions, SidebarPluginStatus, SurfaceNotification,
    SurfaceResizeReporter, TreeDelta, TreeDeltaKind, ViewportWidthError, WorkspaceMutationResult,
    WorkspacePlacement, ZoomMode, ZoomState,
};
pub use mux::{
    DEFAULT_TERMINAL_REAP_GRACE, HeldTerminalReaper, MAX_TERMINAL_REAP_GRACE, TerminalReaper,
    prepare_terminal_reaper, start_terminal_reaper, validate_terminal_reap_grace,
};
pub use mux::{IDLE_CLOSE_REAP_INTERVAL, IdleTerminalReaper, start_idle_terminal_reaper};
pub use pairing::{PairingChallenge, PairingDecision, PairingError};
pub use resource_api::{ResourceMachineRequest, ResourceMachineService};
pub use resource_selector::{ResolvedResourcePath, ResourceSelectors, ResourceTarget};
pub use shell_integration::AGENT_SHIMS_ENV;
pub use short_id::assign_short_ids;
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
pub use workspace_registry::{
    FrontendProjection, JournalAppendCommit, JournalAuthority, JournalCheckpoint, JournalClass,
    JournalContentRef, JournalEventSchema, JournalHookDeliveryPolicy, JournalHookExec,
    JournalHookFilter, JournalHookManifest, JournalHookRegex, JournalHookRetry, JournalIngress,
    JournalProducer, JournalProducerManifest, JournalReplayPolicy, JournalSegment,
    JournalSensitivity, JournalSubject, PersistentSessionStateReset,
    PersistentSessionStateResetPreview, PersistentSessionStateResetter, ProjectionCommit,
    RegistryCommit, RegistryEvent, RegistryIntegrityFailure, RegistryRecovery, RegistrySnapshot,
    RegistryStartupDamage, RegistryWorkspace, SessionJournalPage, SessionJournalRecord,
    UnrecoverableInterruptedCreations, UnsupportedWorkspaceRegistrySchema, WorkspaceMutation,
    WorkspaceRegistry, quarantine_session_registry, recover_registry_after_failed_open,
    registry_startup_damage,
};

pub use cmux_remote_protocol::{REMOTE_CLIENT_MESSAGE_MAX_BYTES, REMOTE_SESSION_MESSAGE_MAX_BYTES};
pub use cmux_tui_cdp::BrowserMode;
pub use ghostty_vt::{CursorShape, Rgb};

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
