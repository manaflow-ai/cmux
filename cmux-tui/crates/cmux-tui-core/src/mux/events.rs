//! Events the mux broadcasts to frontends and servers (`MuxEvent`), with the
//! tree delta and machine usage payloads they carry.

use std::sync::Arc;

use serde_json::Value;

use super::NotificationEvent;
use super::personal;
use crate::sizing_policy::TerminalSizingState;
use crate::{PairingChallenge, PaneId, ScreenId, SurfaceId, WorkspaceId};

/// Structured graphics failures localized by the presentation frontend.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GraphicsStatus {
    KittyImageBudgetWorkerStartFailed { error: Arc<str> },
    KittyImageBudgetUpdateFailed { retry_exhausted: bool, summary: Arc<str> },
    CellPixelUpdateRetriesExhausted { attempts: u8, remaining: usize, cell_pixels: (u16, u16) },
}

/// Events pushed to subscribed frontends.
#[derive(Debug, Clone)]
pub enum MuxEvent {
    /// The authenticated cmux Remote worker's screen device identity changed.
    /// Delivered only to trusted local app subscribers.
    ScreenDeviceChanged(Option<String>),
    /// New output arrived in a surface (coalesced; cleared when rendered).
    SurfaceOutput(SurfaceId),
    /// A surface's runtime changed size.
    SurfaceResized {
        surface: SurfaceId,
        cols: u16,
        rows: u16,
        reservation_id: Option<u64>,
    },
    /// An asynchronous browser resize failed after queue acceptance.
    SurfaceResizeFailed {
        surface: SurfaceId,
        cols: u16,
        rows: u16,
        error: Arc<str>,
        retry_after_ms: Option<u64>,
        reservation_id: Option<u64>,
    },
    /// A surface's child exited. Hosted terminal views have been atomically
    /// detached while their durable exit receipt remains queryable; local
    /// terminals have already been reaped when this arrives. The second
    /// field is the tab's typed `end` (R41), when known: the views are gone
    /// by the time a client reads this, so the event carries it (cx-6so.19).
    SurfaceExited(SurfaceId, Option<Arc<Value>>),
    /// The OSC 7501 status a surface's tab shows changed (state or
    /// progress); `None` when it shows none. Raw clients get
    /// `program-status-changed` with the tab's new `program_status`.
    ProgramStatusChanged {
        surface: SurfaceId,
        status: Option<crate::program_status::ShownProgramStatus>,
    },
    /// What a tab shows of a surface's title changed: its text or its
    /// activity (plans/cmux-next/main-thread-scheduling.md, D2). A terminal
    /// spinner frame changes neither and sends nothing. `title` is the raw
    /// title at that moment, for clients that read only it.
    TitleChanged {
        surface: SurfaceId,
        title: Arc<str>,
        shown: crate::TabTitle,
    },
    /// The latest agent state for one surface changed.
    AgentChanged {
        surface: SurfaceId,
        /// The terminal's public id (`term_…`): a client finds every tab that shows the terminal by
        /// it, whatever surface a restore or a reopen gave the tab. `None` from an older daemon.
        terminal_id: Option<Arc<str>>,
        state: Arc<str>,
        source: Arc<str>,
        session: Option<Arc<str>>,
        agent: Option<Arc<str>>,
        /// The harness's own session id a hook reported.
        agent_session_id: Option<Arc<str>>,
        updated_at_ms: u64,
        /// When the agent entered `state` (Unix ms).
        since_ms: u64,
        /// The agent's last prompt (at most 200 characters), memory only.
        last_prompt: Option<Arc<str>>,
    },
    /// What the agent in one surface's terminal is touching now; `None`
    /// clears it (`agent-presence-v1`).
    AgentPresenceChanged {
        surface: SurfaceId,
        presence: Option<Arc<super::AgentPresence>>,
    },
    Bell(SurfaceId),
    Notification(NotificationEvent),
    GraphicsStatus(GraphicsStatus),
    Status(String),
    /// A frontend should reload its local mux configuration and redraw.
    ConfigReloadRequested,
    /// A frontend should set its host terminal window title. Empty clears it.
    WindowTitleRequested(String),
    /// A PTY surface viewport moved within its scrollback.
    ScrollChanged {
        surface: SurfaceId,
        offset: u64,
        at_bottom: bool,
    },
    /// The terminal's foreground program reads a password, or stopped: its PTY is in canonical mode
    /// with echo off (sudo, ssh, passwd; `mux/password_input.rs`). Only that terminal's attach
    /// streams carry it (`password-input`), no `subscribe` line.
    PasswordInputChanged {
        surface: SurfaceId,
        active: bool,
    },
    /// The workspace/screen/pane/tab tree changed (from any frontend or
    /// the control socket).
    TreeChanged,
    /// The selection changed (focused workspace, active screens, panes or tabs). Delta subscribers resync
    /// with a coarse snapshot, unless it names the one workspace whose selection a delta moved and they
    /// read `selection-changed` (`tree-selection-deltas-v1`, #32408): its writer then sends that
    /// workspace's selection as it is when written (`selection_changed_json`).
    TreeSelectionChanged(Option<WorkspaceId>),
    /// A workspace's title, color or icon changed through the state store (`workspace.update`), which
    /// has no workspace revision. Delta subscribers resync with a coarse snapshot, unless they read
    /// `workspace-presentation-changed` (`tree-selection-deltas-v1`): that workspace's entity, read
    /// when written (#32408).
    WorkspacePresentationChanged(WorkspaceId),
    /// One protocol-v7 lifecycle mutation. Coarse subscribers project this
    /// back to the legacy `tree-changed` event.
    TreeDelta(TreeDelta),
    FrontendProjectionChanged {
        frontend: String,
        scope: String,
        subject_key: String,
        projection_revision: u64,
        origin: String,
        mutation_id: String,
    },
    /// The home session's personal state (rooms, sessions, personal groups
    /// and order; `profiles-v1`) changed. Consumers refetch `list-personal`.
    PersonalChanged {
        personal_revision: u64,
    },
    BookmarksChanged(personal::BookmarksChange),
    /// The history module committed a change (`history-v1`): the history
    /// revision and the entry kinds that changed. Consumers re-read
    /// `history.entries.list`.
    HistoryChanged {
        revision: u64,
        kinds: Vec<String>,
    },
    /// The feed client's view changed (`feed-client-v1`, feed_client.rs):
    /// its revision and the items whose value moved. Readers re-read
    /// `feed.view.read` (the page: `cmux.feed.view.changed`).
    FeedViewChanged {
        revision: u64,
        changed: Arc<[String]>,
    },
    /// The Reports basket changed (`cmux.feed.reports.changed`).
    FeedReportsChanged {
        revision: u64,
    },
    /// The Cloud pushed a GitHub change for this person, or whether it can push them moved
    /// (`live`), over the feed socket (feed_client.rs). Apps hear it as `github.changed`.
    GitHubChanged {
        live: Option<bool>,
    },
    /// An app window's record (`window_record.put|delete`, state/window_records.rs) changed: what it
    /// shows, its selected tab per pane, its focused pane, its order. Apps hear it as
    /// `window_record.changed`; no subscribe event carries it (the app wrote it).
    WindowRecordsChanged,
    /// The settings file or a managed layer changed (`settings-v1`;
    /// mux/settings.rs).
    SettingsChanged(cmux_config::Change),
    /// keybindings.json changed (`keybindings-v1`; mux/keybindings.rs).
    KeybindingsChanged(cmux_config::KeybindingsChange),
    /// The link shares of acpmux session `session`'s chat changed
    /// (`agent-session-share-events-v1`; server/agent_session_shares.rs): the
    /// owner's Invite People sheet reads `agent-session-share-list` again.
    AgentSessionShareChanged {
        session: String,
    },
    Conversation(Arc<crate::conversation_store::ConversationEvent>),
    /// An event of the cloud conversations proxy (`cloud-conversations-v1`).
    CloudConversation(Arc<crate::cloud_conversations::CloudEvent>),
    /// A durable terminal-registry mutation committed. Consumers use this as
    /// a barrier, then fetch `terminal-events` or a fresh snapshot.
    TerminalRegistryChanged {
        registry_id: String,
        generation: String,
        terminal_revision: u64,
    },
    /// The owner ended a terminal that had no tab placement for the reap
    /// grace period and was not marked `keep` (`terminal-reap-v1`).
    TerminalReaped {
        /// Stable terminal host id.
        terminal_id: String,
        /// Public `term_` resource id, when the terminal had one.
        terminal: Option<String>,
        grace_ms: u64,
    },
    /// A screen's pane geometry changed. With `layout-delta-v1` it carries
    /// the screen's new layout (`LayoutDelta`), so a client patches that one
    /// screen; without one (a remote session's parsed event) clients
    /// re-fetch the layout.
    LayoutChanged(ScreenId, Option<Arc<LayoutDelta>>),
    /// A control connection attached its first surface.
    ClientAttached {
        client: u64,
        transport: String,
        name: Option<String>,
        kind: Option<String>,
    },
    /// A control connection updated its display metadata.
    ClientChanged {
        client: u64,
        name: Option<String>,
        kind: Option<String>,
    },
    /// A control connection ended.
    ClientDetached(u64),
    /// The shared sizing state of a terminal changed. Emitted once per
    /// placement of the terminal runtime; `generation` orders the states.
    SizeStateChanged {
        surface: SurfaceId,
        runtime: SurfaceId,
        state: Arc<TerminalSizingState>,
    },
    /// A recovered event subscription may have missed client lifecycle
    /// events, so consumers must reload the authoritative client list.
    ClientListInvalidated,
    /// An unauthenticated browser is waiting for a trusted TUI decision.
    PairingRequested(PairingChallenge),
    /// A pairing request was approved, denied, disconnected, or expired.
    PairingResolved {
        request: u64,
    },
    /// The daemon's machine-level model spend readout changed. `None` means
    /// the readout is unavailable and frontends must hide it.
    MachineUsageChanged(Option<MachineUsage>),
    /// The app supervisor committed an install-state change: its
    /// `apps-changed` payload as apps clients get it (apps/supervisor.rs).
    /// `subscribe` sends it only to a page relay whose page hears it
    /// (page-router.json `events`); other connections hear it as apps
    /// clients after their first `apps-*` command.
    AppsChanged(Arc<Value>),
    /// A `stash.*` mutation committed (`stash-v1`): the state revision it
    /// committed at. Consumers re-read `stash.list`. Clients of
    /// `session.events` also see it as a `stash` resource change; this one
    /// is for a page relay (page-router.json `events`: the Stashed Tabs
    /// page).
    StashChanged {
        revision: u64,
    },
    /// The local Tasks owner committed a change, or the daemon's link to it
    /// ended: the `tasks-changed` payload (tasks_link.rs). `subscribe` sends
    /// it only to a page relay whose page hears it (page-router.json `events`).
    TasksChanged(Arc<Value>),
    /// What cmux Remote's Computer Use worker says its agent sessions do now
    /// (`computer-use-activity`, remote_host/unix.rs): the host's
    /// `workers["computer-use"].activity` each time it changes, as
    /// `{event, sessions: [{session, label, app?, last_action_ms}]}`. macOS only;
    /// `subscribe` sends it to the person's own local connections, never a page
    /// relay or a remote device.
    ComputerUseActivity(Arc<Value>),
    /// One change of Computer Use's live preview (`computer-use-preview`,
    /// computer_use_lifecycle.rs): `{event, session, surface: {terminal} |
    /// {chat}, card: {...} | null}`, the card of the window an agent drives
    /// for the surface the agent runs in. Delivered like
    /// [`MuxEvent::ComputerUseActivity`]: the person's own local connections
    /// only.
    ComputerUsePreview(Arc<Value>),
    /// One save `cmux live auto` routed (live_auto.rs): `{event: "swap.done",
    /// worktree, layer, ms, trigger_ms, state_kept, paths, error?, reason?,
    /// daemons?, outcome?}`. Delivered like [`MuxEvent::ComputerUseActivity`]:
    /// the person's own local connections only.
    SwapDone(Arc<Value>),
    /// A known agent CLI without cmux's hooks started in a terminal
    /// (`agent-resume-offer`; mux/agent_resume_offer.rs): the app offers to
    /// turn its hooks on. Local Unix connections only.
    AgentResumeOffer(Arc<Value>),
    /// The chats `chat.list` answers changed (`chat_index.rs`): the index's
    /// new revision. Apps hear it as `chat.changed` (apps/routing.rs); raw
    /// `subscribe` clients do not get it.
    ChatsChanged {
        revision: u64,
    },
    /// Every workspace is gone.
    Empty,
}

impl MuxEvent {
    /// A terminal's new title: the tab shows it without its status glyphs.
    pub fn terminal_title(surface: SurfaceId, title: Arc<str>) -> Self {
        let shown = crate::TabTitle::terminal(&title);
        Self::TitleChanged { surface, title, shown }
    }

    /// A page's new title, shown as is (no glyph split).
    pub fn page_title(surface: SurfaceId, title: Arc<str>) -> Self {
        let shown = crate::TabTitle::page(&title);
        Self::TitleChanged { surface, title, shown }
    }
}

/// Machine-level model spend for the machine hosting this daemon, as
/// reported by coderouter for the trailing `period_days` window. Frontends
/// show it as an informational readout beside the machine identity.
#[derive(Debug, Clone, PartialEq)]
pub struct MachineUsage {
    pub vm_id: String,
    pub period_days: u32,
    pub total_tokens: u64,
    pub api_equivalent_usd: f64,
    /// Server-side timestamp of the snapshot, when known.
    pub as_of: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TreeDeltaKind {
    WorkspaceAdded,
    WorkspaceClosed,
    WorkspaceRenamed,
    WorkspaceMoved,
    /// Workspace presentation (color, icon, title) changed.
    WorkspaceChanged,
    ScreenAdded,
    ScreenClosed,
    ScreenRenamed,
    /// Screen presentation (color, icon, pin, group) or position changed.
    ScreenChanged,
    PaneAdded,
    PaneClosed,
    TabAdded,
    TabClosed,
    TabRenamed,
    /// Tab metadata (pinned flag, directory, git HEAD, unread marker)
    /// changed.
    TabChanged,
}

impl TreeDeltaKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::WorkspaceAdded => "workspace-added",
            Self::WorkspaceClosed => "workspace-closed",
            Self::WorkspaceRenamed => "workspace-renamed",
            Self::WorkspaceMoved => "workspace-moved",
            Self::WorkspaceChanged => "workspace-changed",
            Self::ScreenAdded => "screen-added",
            Self::ScreenClosed => "screen-closed",
            Self::ScreenRenamed => "screen-renamed",
            Self::ScreenChanged => "screen-changed",
            Self::PaneAdded => "pane-added",
            Self::PaneClosed => "pane-closed",
            Self::TabAdded => "tab-added",
            Self::TabClosed => "tab-closed",
            Self::TabRenamed => "tab-renamed",
            Self::TabChanged => "tab-changed",
        }
    }
}

/// The payload of `layout-changed` (`layout-delta-v1`): the screen's layout
/// fields at the commit that changed them, captured under the state lock.
#[derive(Debug, Clone)]
pub struct LayoutDelta {
    pub workspace: WorkspaceId,
    /// `screen_layout_json`: active and zoomed pane, split tree, viewport
    /// splits, base width and columns. No panes or tabs.
    pub layout: Value,
    /// The decimal transaction of the request that caused it (a divider or
    /// column drag), so the frontend that sent it can recognize its echo.
    pub transaction: Option<Arc<str>>,
}

#[derive(Debug, Clone)]
pub struct TreeDelta {
    pub kind: TreeDeltaKind,
    pub workspace: WorkspaceId,
    pub screen: Option<ScreenId>,
    pub pane: Option<PaneId>,
    pub surface: Option<SurfaceId>,
    pub index: Option<usize>,
    pub entity: Value,
    /// Present for ordered workspace-registry mutations. Consumers can apply
    /// only the exact next revision and refetch after a gap.
    pub workspace_revision: Option<u64>,
    /// The client transaction id of the command that caused this delta, so
    /// a frontend can reconcile its optimistic UI.
    pub transaction: Option<Arc<str>>,
    /// The `origin` and `mutation_id` of the registry event at
    /// `workspace_revision`, read once when the delta is published (under the
    /// registry guard), so a subscriber never reads the registry for them.
    pub mutation: Option<Arc<DeltaMutation>>,
}

/// Who made a revisioned workspace delta: its registry event's `origin` and
/// `mutation_id`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeltaMutation {
    pub origin: String,
    pub mutation_id: String,
}
