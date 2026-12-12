use cmuxd_proto::{
    AgentKind, AgentSessionId, PaneId, ScreenId, SplitDirection, SplitPlacement, TabId, TabKind,
    TerminalId, WorkspaceId,
};
use std::fmt;

/// Deterministic commands processed by `KernelState::apply`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum KernelCommand {
    CreateWorkspace {
        title: String,
        cwd: String,
    },
    FocusWorkspace {
        workspace_id: WorkspaceId,
    },
    RenameWorkspace {
        workspace_id: WorkspaceId,
        title: String,
    },
    CloseWorkspace {
        workspace_id: WorkspaceId,
    },
    MoveWorkspace {
        workspace_id: WorkspaceId,
        target_index: usize,
    },
    CreateScreen {
        workspace_id: WorkspaceId,
        title: String,
    },
    FocusScreen {
        workspace_id: WorkspaceId,
        screen_id: ScreenId,
    },
    SplitPane {
        pane_id: PaneId,
        direction: SplitDirection,
        placement: SplitPlacement,
        ratio_bps: u16,
    },
    ResizeSplit {
        screen_id: ScreenId,
        split_id: u64,
        ratio_bps: u16,
    },
    FocusPane {
        pane_id: PaneId,
    },
    ClosePane {
        pane_id: PaneId,
    },
    CreateTab {
        pane_id: PaneId,
        kind: TabKind,
        title: String,
        terminal_id: Option<TerminalId>,
        agent_session_id: Option<AgentSessionId>,
    },
    FocusTab {
        tab_id: TabId,
    },
    RenameTab {
        tab_id: TabId,
        title: String,
    },
    CloseTab {
        tab_id: TabId,
    },
    UndoCloseTab {
        pane_id: Option<PaneId>,
    },
    MoveTab {
        tab_id: TabId,
        target_pane_id: PaneId,
        index: Option<usize>,
    },
    BindTerminal {
        terminal_id: Option<TerminalId>,
        tab_id: Option<TabId>,
        cwd: String,
        cols: u16,
        rows: u16,
    },
    CloseTerminal {
        terminal_id: TerminalId,
        exit_code: Option<i32>,
    },
    RegisterAgent {
        session_id: Option<AgentSessionId>,
        kind: AgentKind,
        tab_id: Option<TabId>,
        title: String,
        cwd: String,
    },
    UpdateAgentStatus {
        session_id: AgentSessionId,
        status: String,
    },
    RenameAgent {
        session_id: AgentSessionId,
        title: String,
    },
    UpdateRoom {
        room_id: String,
        workspace_id: WorkspaceId,
        members: Vec<String>,
    },
}

/// Errors produced by invalid kernel transitions or replay sequence mismatches.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum KernelError {
    NotFound(String),
    InvalidState(String),
    SequenceMismatch { expected: u64, got: u64 },
}

impl fmt::Display for KernelError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NotFound(m) => write!(f, "not found: {m}"),
            Self::InvalidState(m) => write!(f, "invalid state: {m}"),
            Self::SequenceMismatch { expected, got } => {
                write!(f, "event seq mismatch: expected {expected}, got {got}")
            }
        }
    }
}

impl std::error::Error for KernelError {}
