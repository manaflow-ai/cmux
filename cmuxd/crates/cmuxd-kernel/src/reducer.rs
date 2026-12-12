use crate::clock::{Clock, IdGenerator};
use crate::command::{KernelCommand, KernelError};
use crate::model::KernelState;
use cmuxd_proto::{EventRecord, KernelEvent};

impl KernelState {
    /// Validate `cmd`, emit sequenced `EventRecord`s, and apply them through `replay`.
    pub fn apply(
        &mut self,
        cmd: KernelCommand,
        ids: &mut dyn IdGenerator,
        clock: &dyn Clock,
    ) -> Result<Vec<EventRecord>, KernelError> {
        let events = self.plan(cmd, ids)?;
        let ts_ms = clock.now_ms();
        let mut records = Vec::with_capacity(events.len());

        for event in events {
            let seq = self.head_seq.next();
            let rec = EventRecord { seq, ts_ms, event };
            self.replay(&rec)?;
            records.push(rec);
        }
        Ok(records)
    }

    fn plan(
        &self,
        cmd: KernelCommand,
        ids: &mut dyn IdGenerator,
    ) -> Result<Vec<KernelEvent>, KernelError> {
        match cmd {
            KernelCommand::CreateWorkspace { title, cwd } => {
                let workspace_id = ids.next_workspace();
                let screen_id = ids.next_screen();
                let pane_id = ids.next_pane();
                Ok(vec![KernelEvent::WorkspaceCreated {
                    workspace_id,
                    screen_id,
                    pane_id,
                    title,
                    cwd,
                }])
            }
            KernelCommand::FocusWorkspace { workspace_id } => {
                if !self.workspaces.contains_key(&workspace_id) {
                    return Err(KernelError::NotFound(format!("workspace {workspace_id}")));
                }
                Ok(vec![KernelEvent::WorkspaceFocused { workspace_id }])
            }
            KernelCommand::RenameWorkspace {
                workspace_id,
                title,
            } => {
                if !self.workspaces.contains_key(&workspace_id) {
                    return Err(KernelError::NotFound(format!("workspace {workspace_id}")));
                }
                Ok(vec![KernelEvent::WorkspaceRenamed {
                    workspace_id,
                    title,
                }])
            }
            KernelCommand::CloseWorkspace { workspace_id } => {
                if !self.workspaces.contains_key(&workspace_id) {
                    return Err(KernelError::NotFound(format!("workspace {workspace_id}")));
                }
                Ok(vec![KernelEvent::WorkspaceClosed { workspace_id }])
            }
            KernelCommand::MoveWorkspace {
                workspace_id,
                target_index,
            } => {
                if !self.workspaces.contains_key(&workspace_id) {
                    return Err(KernelError::NotFound(format!("workspace {workspace_id}")));
                }
                let to_index = target_index.min(self.workspace_order.len().saturating_sub(1));
                Ok(vec![KernelEvent::WorkspaceMoved {
                    workspace_id,
                    to_index,
                }])
            }
            KernelCommand::CreateScreen {
                workspace_id,
                title,
            } => {
                if !self.workspaces.contains_key(&workspace_id) {
                    return Err(KernelError::NotFound(format!("workspace {workspace_id}")));
                }
                Ok(vec![KernelEvent::ScreenCreated {
                    workspace_id,
                    screen_id: ids.next_screen(),
                    pane_id: ids.next_pane(),
                    title,
                }])
            }
            KernelCommand::FocusScreen {
                workspace_id,
                screen_id,
            } => {
                let scr = self
                    .screens
                    .get(&screen_id)
                    .ok_or_else(|| KernelError::NotFound(format!("screen {screen_id}")))?;
                if scr.workspace_id != workspace_id {
                    return Err(KernelError::InvalidState(
                        "screen does not belong to workspace".into(),
                    ));
                }
                Ok(vec![KernelEvent::ScreenFocused {
                    workspace_id,
                    screen_id,
                }])
            }
            KernelCommand::SplitPane {
                pane_id,
                direction,
                placement,
                ratio_bps,
            } => {
                let pane = self
                    .panes
                    .get(&pane_id)
                    .ok_or_else(|| KernelError::NotFound(format!("pane {pane_id}")))?;
                Ok(vec![KernelEvent::PaneSplit {
                    workspace_id: pane.workspace_id.clone(),
                    screen_id: pane.screen_id.clone(),
                    source_pane_id: pane_id,
                    new_pane_id: ids.next_pane(),
                    split_id: ids.next_split(),
                    direction,
                    placement,
                    ratio_bps: ratio_bps.clamp(1_000, 9_000),
                }])
            }
            KernelCommand::ResizeSplit {
                screen_id,
                split_id,
                ratio_bps,
            } => {
                let scr = self
                    .screens
                    .get(&screen_id)
                    .ok_or_else(|| KernelError::NotFound(format!("screen {screen_id}")))?;
                if !scr.layout.contains_split(split_id) {
                    return Err(KernelError::NotFound(format!(
                        "split {split_id} on screen {screen_id}"
                    )));
                }
                Ok(vec![KernelEvent::SplitResized {
                    workspace_id: scr.workspace_id.clone(),
                    screen_id,
                    split_id,
                    ratio_bps: ratio_bps.clamp(1_000, 9_000),
                }])
            }
            KernelCommand::FocusPane { pane_id } => {
                let pane = self
                    .panes
                    .get(&pane_id)
                    .ok_or_else(|| KernelError::NotFound(format!("pane {pane_id}")))?;
                Ok(vec![KernelEvent::PaneFocused {
                    workspace_id: pane.workspace_id.clone(),
                    screen_id: pane.screen_id.clone(),
                    pane_id,
                }])
            }
            KernelCommand::ClosePane { pane_id } => {
                let pane = self
                    .panes
                    .get(&pane_id)
                    .ok_or_else(|| KernelError::NotFound(format!("pane {pane_id}")))?;
                let scr = self
                    .screens
                    .get(&pane.screen_id)
                    .ok_or_else(|| KernelError::NotFound(format!("screen {}", pane.screen_id)))?;
                if scr.layout.leaves().len() <= 1 {
                    return Err(KernelError::InvalidState(
                        "cannot close the last pane of a screen; close the workspace instead"
                            .into(),
                    ));
                }
                Ok(vec![KernelEvent::PaneClosed {
                    workspace_id: pane.workspace_id.clone(),
                    screen_id: pane.screen_id.clone(),
                    pane_id,
                }])
            }
            KernelCommand::CreateTab {
                pane_id,
                kind,
                title,
                terminal_id,
                agent_session_id,
            } => {
                let pane = self
                    .panes
                    .get(&pane_id)
                    .ok_or_else(|| KernelError::NotFound(format!("pane {pane_id}")))?;
                Ok(vec![KernelEvent::TabCreated {
                    workspace_id: pane.workspace_id.clone(),
                    pane_id,
                    tab_id: ids.next_tab(),
                    kind,
                    title,
                    terminal_id,
                    agent_session_id,
                }])
            }
            KernelCommand::FocusTab { tab_id } => {
                let tab = self
                    .tabs
                    .get(&tab_id)
                    .ok_or_else(|| KernelError::NotFound(format!("tab {tab_id}")))?;
                Ok(vec![KernelEvent::TabFocused {
                    pane_id: tab.pane_id.clone(),
                    tab_id,
                }])
            }
            KernelCommand::RenameTab { tab_id, title } => {
                if !self.tabs.contains_key(&tab_id) {
                    return Err(KernelError::NotFound(format!("tab {tab_id}")));
                }
                Ok(vec![KernelEvent::TabRenamed { tab_id, title }])
            }
            KernelCommand::CloseTab { tab_id } => {
                let tab = self
                    .tabs
                    .get(&tab_id)
                    .ok_or_else(|| KernelError::NotFound(format!("tab {tab_id}")))?;
                Ok(vec![KernelEvent::TabClosed {
                    workspace_id: tab.workspace_id.clone(),
                    pane_id: tab.pane_id.clone(),
                    tab_id,
                }])
            }
            KernelCommand::UndoCloseTab { pane_id } => {
                let closed = self
                    .closed_tabs
                    .last()
                    .ok_or_else(|| KernelError::InvalidState("closed tab stack is empty".into()))?;
                let target_pane = pane_id
                    .or_else(|| {
                        if self.panes.contains_key(&closed.tab.pane_id) {
                            Some(closed.tab.pane_id.clone())
                        } else {
                            self.active_pane_id()
                        }
                    })
                    .ok_or_else(|| {
                        KernelError::InvalidState("no live pane available to reopen tab".into())
                    })?;
                let pane = self
                    .panes
                    .get(&target_pane)
                    .ok_or_else(|| KernelError::NotFound(format!("pane {target_pane}")))?;
                Ok(vec![KernelEvent::TabReopened {
                    workspace_id: pane.workspace_id.clone(),
                    pane_id: target_pane,
                    tab_id: closed.tab.id.clone(),
                }])
            }
            KernelCommand::MoveTab {
                tab_id,
                target_pane_id,
                index,
            } => {
                let tab = self
                    .tabs
                    .get(&tab_id)
                    .ok_or_else(|| KernelError::NotFound(format!("tab {tab_id}")))?;
                let dst = self
                    .panes
                    .get(&target_pane_id)
                    .ok_or_else(|| KernelError::NotFound(format!("pane {target_pane_id}")))?;
                Ok(vec![KernelEvent::TabMoved {
                    tab_id,
                    from_pane_id: tab.pane_id.clone(),
                    to_workspace_id: dst.workspace_id.clone(),
                    to_pane_id: target_pane_id,
                    index,
                }])
            }
            KernelCommand::BindTerminal {
                terminal_id,
                tab_id,
                cwd,
                cols,
                rows,
            } => {
                if let Some(tid) = &tab_id
                    && !self.tabs.contains_key(tid)
                {
                    return Err(KernelError::NotFound(format!("tab {tid}")));
                }
                Ok(vec![KernelEvent::TerminalBound {
                    terminal_id: terminal_id.unwrap_or_else(|| ids.next_terminal()),
                    tab_id,
                    cwd,
                    cols: cols.max(1),
                    rows: rows.max(1),
                }])
            }
            KernelCommand::CloseTerminal {
                terminal_id,
                exit_code,
            } => {
                if !self.terminals.contains_key(&terminal_id) {
                    return Err(KernelError::NotFound(format!("terminal {terminal_id}")));
                }
                Ok(vec![KernelEvent::TerminalClosed {
                    terminal_id,
                    exit_code,
                }])
            }
            KernelCommand::RegisterAgent {
                session_id,
                kind,
                tab_id,
                title,
                cwd,
            } => {
                if let Some(tid) = &tab_id
                    && !self.tabs.contains_key(tid)
                {
                    return Err(KernelError::NotFound(format!("tab {tid}")));
                }
                Ok(vec![KernelEvent::AgentRegistered {
                    session_id: session_id.unwrap_or_else(|| ids.next_agent()),
                    kind,
                    tab_id,
                    title,
                    cwd,
                }])
            }
            KernelCommand::UpdateAgentStatus { session_id, status } => {
                if !self.agents.contains_key(&session_id) {
                    return Err(KernelError::NotFound(format!("agent {session_id}")));
                }
                Ok(vec![KernelEvent::AgentStatusChanged { session_id, status }])
            }
            KernelCommand::RenameAgent { session_id, title } => {
                if !self.agents.contains_key(&session_id) {
                    return Err(KernelError::NotFound(format!("agent {session_id}")));
                }
                Ok(vec![KernelEvent::AgentRenamed { session_id, title }])
            }
            KernelCommand::UpdateRoom {
                room_id,
                workspace_id,
                members,
            } => {
                if !self.workspaces.contains_key(&workspace_id) {
                    return Err(KernelError::NotFound(format!("workspace {workspace_id}")));
                }
                Ok(vec![KernelEvent::RoomUpdated {
                    room_id,
                    workspace_id,
                    members,
                }])
            }
        }
    }
}
