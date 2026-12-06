use crate::ids::{AgentSessionId, EventSeq, PaneId, ScreenId, TabId, TerminalId, WorkspaceId};
use crate::wire::{AgentKind, SplitDirection, TabKind};
use serde::{Deserialize, Serialize};

/// Canonical state-change events emitted by `cmuxd-kernel`.
///
/// Kept compact (<= 24 variants) to preserve minimal serde codegen and fast builds.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum KernelEvent {
    WorkspaceCreated {
        workspace_id: WorkspaceId,
        screen_id: ScreenId,
        pane_id: PaneId,
        title: String,
        cwd: String,
    },
    WorkspaceFocused {
        workspace_id: WorkspaceId,
    },
    WorkspaceClosed {
        workspace_id: WorkspaceId,
    },
    ScreenCreated {
        workspace_id: WorkspaceId,
        screen_id: ScreenId,
        pane_id: PaneId,
        title: String,
    },
    ScreenFocused {
        workspace_id: WorkspaceId,
        screen_id: ScreenId,
    },
    PaneSplit {
        workspace_id: WorkspaceId,
        screen_id: ScreenId,
        source_pane_id: PaneId,
        new_pane_id: PaneId,
        direction: SplitDirection,
        ratio_bps: u16,
    },
    PaneFocused {
        workspace_id: WorkspaceId,
        screen_id: ScreenId,
        pane_id: PaneId,
    },
    PaneClosed {
        workspace_id: WorkspaceId,
        screen_id: ScreenId,
        pane_id: PaneId,
    },
    TabCreated {
        workspace_id: WorkspaceId,
        pane_id: PaneId,
        tab_id: TabId,
        kind: TabKind,
        title: String,
        terminal_id: Option<TerminalId>,
        agent_session_id: Option<AgentSessionId>,
    },
    TabFocused {
        pane_id: PaneId,
        tab_id: TabId,
    },
    TabClosed {
        workspace_id: WorkspaceId,
        pane_id: PaneId,
        tab_id: TabId,
    },
    TabReopened {
        workspace_id: WorkspaceId,
        pane_id: PaneId,
        tab_id: TabId,
    },
    TerminalBound {
        terminal_id: TerminalId,
        tab_id: Option<TabId>,
        cwd: String,
        cols: u16,
        rows: u16,
    },
    TerminalClosed {
        terminal_id: TerminalId,
        exit_code: Option<i32>,
    },
    AgentRegistered {
        session_id: AgentSessionId,
        kind: AgentKind,
        tab_id: Option<TabId>,
        title: String,
        cwd: String,
    },
    AgentStatusChanged {
        session_id: AgentSessionId,
        status: String,
    },
    RoomUpdated {
        room_id: String,
        workspace_id: WorkspaceId,
        members: Vec<String>,
    },
}

/// Sequenced, timestamped event record stored in the append-only journal.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EventRecord {
    pub seq: EventSeq,
    pub ts_ms: u64,
    pub event: KernelEvent,
}
