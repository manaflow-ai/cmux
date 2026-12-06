use crate::clock::{Clock, IdGenerator};
use crate::command::{KernelCommand, KernelError};
use crate::model::{
    AgentMeta, ClosedTabRecord, KernelState, MAX_CLOSED_TAB_UNDO, Pane, RoomState, Screen,
    SplitNode, Tab, TerminalMeta, Workspace,
};
use cmuxd_proto::{EventRecord, KernelEvent, PaneId, TabId, WorkspaceId};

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
            KernelCommand::CloseWorkspace { workspace_id } => {
                if !self.workspaces.contains_key(&workspace_id) {
                    return Err(KernelError::NotFound(format!("workspace {workspace_id}")));
                }
                Ok(vec![KernelEvent::WorkspaceClosed { workspace_id }])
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
                    direction,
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

    /// Deterministically fold one `EventRecord` into `KernelState`.
    pub fn replay(&mut self, record: &EventRecord) -> Result<(), KernelError> {
        let expected = self.head_seq.next();
        if record.seq != expected {
            return Err(KernelError::SequenceMismatch {
                expected: expected.as_u64(),
                got: record.seq.as_u64(),
            });
        }

        match &record.event {
            KernelEvent::WorkspaceCreated {
                workspace_id,
                screen_id,
                pane_id,
                title,
                cwd,
            } => {
                self.workspace_order.push(workspace_id.clone());
                self.active_workspace = Some(workspace_id.clone());
                self.workspaces.insert(
                    workspace_id.clone(),
                    Workspace {
                        id: workspace_id.clone(),
                        title: title.clone(),
                        cwd: cwd.clone(),
                        screen_order: vec![screen_id.clone()],
                        active_screen: screen_id.clone(),
                    },
                );
                self.screens.insert(
                    screen_id.clone(),
                    Screen {
                        id: screen_id.clone(),
                        workspace_id: workspace_id.clone(),
                        title: "main".into(),
                        layout: SplitNode::Leaf(pane_id.clone()),
                        active_pane: pane_id.clone(),
                    },
                );
                self.panes.insert(
                    pane_id.clone(),
                    Pane {
                        id: pane_id.clone(),
                        workspace_id: workspace_id.clone(),
                        screen_id: screen_id.clone(),
                        tab_order: Vec::new(),
                        active_tab: None,
                    },
                );
            }
            KernelEvent::WorkspaceFocused { workspace_id } => {
                if self.workspaces.contains_key(workspace_id) {
                    self.active_workspace = Some(workspace_id.clone());
                }
            }
            KernelEvent::WorkspaceClosed { workspace_id } => {
                self.remove_workspace(workspace_id);
            }
            KernelEvent::ScreenCreated {
                workspace_id,
                screen_id,
                pane_id,
                title,
            } => {
                if let Some(ws) = self.workspaces.get_mut(workspace_id) {
                    ws.screen_order.push(screen_id.clone());
                    ws.active_screen = screen_id.clone();
                }
                self.screens.insert(
                    screen_id.clone(),
                    Screen {
                        id: screen_id.clone(),
                        workspace_id: workspace_id.clone(),
                        title: title.clone(),
                        layout: SplitNode::Leaf(pane_id.clone()),
                        active_pane: pane_id.clone(),
                    },
                );
                self.panes.insert(
                    pane_id.clone(),
                    Pane {
                        id: pane_id.clone(),
                        workspace_id: workspace_id.clone(),
                        screen_id: screen_id.clone(),
                        tab_order: Vec::new(),
                        active_tab: None,
                    },
                );
            }
            KernelEvent::ScreenFocused {
                workspace_id,
                screen_id,
            } => {
                if let Some(ws) = self.workspaces.get_mut(workspace_id)
                    && ws.screen_order.contains(screen_id)
                {
                    ws.active_screen = screen_id.clone();
                    self.active_workspace = Some(workspace_id.clone());
                }
            }
            KernelEvent::PaneSplit {
                workspace_id,
                screen_id,
                source_pane_id,
                new_pane_id,
                direction,
                ratio_bps,
            } => {
                if let Some(scr) = self.screens.get_mut(screen_id)
                    && scr.layout.split_leaf(
                        source_pane_id,
                        new_pane_id.clone(),
                        *direction,
                        *ratio_bps,
                    )
                {
                    scr.active_pane = new_pane_id.clone();
                    self.panes.insert(
                        new_pane_id.clone(),
                        Pane {
                            id: new_pane_id.clone(),
                            workspace_id: workspace_id.clone(),
                            screen_id: screen_id.clone(),
                            tab_order: Vec::new(),
                            active_tab: None,
                        },
                    );
                }
            }
            KernelEvent::PaneFocused {
                workspace_id,
                screen_id,
                pane_id,
            } => {
                if let Some(scr) = self.screens.get_mut(screen_id)
                    && scr.layout.contains(pane_id)
                {
                    scr.active_pane = pane_id.clone();
                    if let Some(ws) = self.workspaces.get_mut(workspace_id) {
                        ws.active_screen = screen_id.clone();
                    }
                    self.active_workspace = Some(workspace_id.clone());
                }
            }
            KernelEvent::PaneClosed {
                screen_id, pane_id, ..
            } => {
                self.remove_pane(screen_id, pane_id, record.ts_ms);
            }
            KernelEvent::TabCreated {
                workspace_id,
                pane_id,
                tab_id,
                kind,
                title,
                terminal_id,
                agent_session_id,
            } => {
                if let Some(pane) = self.panes.get_mut(pane_id) {
                    pane.tab_order.push(tab_id.clone());
                    pane.active_tab = Some(tab_id.clone());
                    self.tabs.insert(
                        tab_id.clone(),
                        Tab {
                            id: tab_id.clone(),
                            workspace_id: workspace_id.clone(),
                            pane_id: pane_id.clone(),
                            kind: *kind,
                            title: title.clone(),
                            terminal_id: terminal_id.clone(),
                            agent_session_id: agent_session_id.clone(),
                        },
                    );
                }
            }
            KernelEvent::TabFocused { pane_id, tab_id } => {
                if let Some(pane) = self.panes.get_mut(pane_id)
                    && pane.tab_order.contains(tab_id)
                {
                    pane.active_tab = Some(tab_id.clone());
                }
            }
            KernelEvent::TabClosed {
                pane_id, tab_id, ..
            } => {
                self.close_tab_in_pane(pane_id, tab_id, record.ts_ms);
            }
            KernelEvent::TabReopened {
                workspace_id,
                pane_id,
                tab_id,
            } => {
                if let Some(pos) = self.closed_tabs.iter().rposition(|c| &c.tab.id == tab_id) {
                    let mut restored = self.closed_tabs.remove(pos).tab;
                    restored.workspace_id = workspace_id.clone();
                    restored.pane_id = pane_id.clone();
                    if let Some(pane) = self.panes.get_mut(pane_id) {
                        pane.tab_order.push(restored.id.clone());
                        pane.active_tab = Some(restored.id.clone());
                        self.tabs.insert(restored.id.clone(), restored);
                    }
                }
            }
            KernelEvent::TerminalBound {
                terminal_id,
                tab_id,
                cwd,
                cols,
                rows,
            } => {
                self.terminals.insert(
                    terminal_id.clone(),
                    TerminalMeta {
                        id: terminal_id.clone(),
                        tab_id: tab_id.clone(),
                        cwd: cwd.clone(),
                        cols: *cols,
                        rows: *rows,
                        alive: true,
                        exit_code: None,
                    },
                );
                if let Some(tid) = tab_id
                    && let Some(tab) = self.tabs.get_mut(tid)
                {
                    tab.terminal_id = Some(terminal_id.clone());
                }
            }
            KernelEvent::TerminalClosed {
                terminal_id,
                exit_code,
            } => {
                if let Some(term) = self.terminals.get_mut(terminal_id) {
                    term.alive = false;
                    term.exit_code = *exit_code;
                }
            }
            KernelEvent::AgentRegistered {
                session_id,
                kind,
                tab_id,
                title,
                cwd,
            } => {
                self.agents.insert(
                    session_id.clone(),
                    AgentMeta {
                        id: session_id.clone(),
                        kind: *kind,
                        tab_id: tab_id.clone(),
                        title: title.clone(),
                        cwd: cwd.clone(),
                        status: "idle".into(),
                    },
                );
                if let Some(tid) = tab_id
                    && let Some(tab) = self.tabs.get_mut(tid)
                {
                    tab.agent_session_id = Some(session_id.clone());
                }
            }
            KernelEvent::AgentStatusChanged { session_id, status } => {
                if let Some(agt) = self.agents.get_mut(session_id) {
                    agt.status = status.clone();
                }
            }
            KernelEvent::RoomUpdated {
                room_id,
                workspace_id,
                members,
            } => {
                self.rooms.insert(
                    room_id.clone(),
                    RoomState {
                        room_id: room_id.clone(),
                        workspace_id: workspace_id.clone(),
                        members: members.clone(),
                    },
                );
            }
        }

        self.head_seq = record.seq;
        Ok(())
    }

    pub fn active_pane_id(&self) -> Option<PaneId> {
        let ws = self.workspaces.get(self.active_workspace.as_ref()?)?;
        let scr = self.screens.get(&ws.active_screen)?;
        Some(scr.active_pane.clone())
    }

    fn remove_workspace(&mut self, workspace_id: &WorkspaceId) {
        let Some(ws) = self.workspaces.remove(workspace_id) else {
            return;
        };
        let prev_idx = self
            .workspace_order
            .iter()
            .position(|id| id == workspace_id)
            .unwrap_or(0);
        self.workspace_order.retain(|id| id != workspace_id);

        for scr_id in ws.screen_order {
            if let Some(scr) = self.screens.remove(&scr_id) {
                for pane_id in scr.layout.leaves() {
                    if let Some(pane) = self.panes.remove(&pane_id) {
                        for tab_id in pane.tab_order {
                            self.tabs.remove(&tab_id);
                        }
                    }
                }
            }
        }
        self.rooms.retain(|_, r| &r.workspace_id != workspace_id);

        if self.active_workspace.as_ref() == Some(workspace_id) {
            self.active_workspace = if self.workspace_order.is_empty() {
                None
            } else {
                let idx = prev_idx.min(self.workspace_order.len() - 1);
                Some(self.workspace_order[idx].clone())
            };
        }
    }

    fn remove_pane(&mut self, screen_id: &cmuxd_proto::ScreenId, pane_id: &PaneId, ts_ms: u64) {
        let Some(scr) = self.screens.get_mut(screen_id) else {
            return;
        };
        let old_layout = std::mem::replace(&mut scr.layout, SplitNode::Leaf(pane_id.clone()));
        match old_layout.remove_leaf(pane_id) {
            Ok(Some(new_layout)) => {
                scr.layout = new_layout;
                if &scr.active_pane == pane_id
                    && let Some(first_leaf) = scr.layout.leaves().into_iter().next()
                {
                    scr.active_pane = first_leaf;
                }
                if let Some(pane) = self.panes.remove(pane_id) {
                    for tab_id in pane.tab_order {
                        if let Some(tab) = self.tabs.remove(&tab_id) {
                            self.push_closed_tab(tab, ts_ms);
                        }
                    }
                }
            }
            Ok(None) => {
                // Keep single-leaf screen intact if replay saw invalid close
                scr.layout = SplitNode::Leaf(pane_id.clone());
            }
            Err(restored) => {
                scr.layout = restored;
            }
        }
    }

    fn close_tab_in_pane(&mut self, pane_id: &PaneId, tab_id: &TabId, ts_ms: u64) {
        if let Some(pane) = self.panes.get_mut(pane_id) {
            let prev_idx = pane
                .tab_order
                .iter()
                .position(|id| id == tab_id)
                .unwrap_or(0);
            pane.tab_order.retain(|id| id != tab_id);
            if pane.active_tab.as_ref() == Some(tab_id) {
                pane.active_tab = if pane.tab_order.is_empty() {
                    None
                } else {
                    let idx = prev_idx.min(pane.tab_order.len() - 1);
                    Some(pane.tab_order[idx].clone())
                };
            }
        }
        if let Some(tab) = self.tabs.remove(tab_id) {
            self.push_closed_tab(tab, ts_ms);
        }
    }

    fn push_closed_tab(&mut self, tab: Tab, closed_at_ms: u64) {
        self.closed_tabs.push(ClosedTabRecord { tab, closed_at_ms });
        if self.closed_tabs.len() > MAX_CLOSED_TAB_UNDO {
            let overflow = self.closed_tabs.len() - MAX_CLOSED_TAB_UNDO;
            self.closed_tabs.drain(0..overflow);
        }
    }
}
