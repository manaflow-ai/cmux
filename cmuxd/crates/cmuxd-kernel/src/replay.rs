use crate::command::KernelError;
use crate::model::{
    AgentMeta, ClosedTabRecord, KernelState, MAX_CLOSED_TAB_UNDO, Pane, RoomState, Screen,
    SplitNode, Tab, TerminalMeta, Workspace,
};
use cmuxd_proto::{EventRecord, KernelEvent, PaneId, ScreenId, TabId, WorkspaceId};

impl KernelState {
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
            KernelEvent::WorkspaceRenamed {
                workspace_id,
                title,
            } => {
                if let Some(ws) = self.workspaces.get_mut(workspace_id) {
                    ws.title = title.clone();
                }
            }
            KernelEvent::WorkspaceClosed { workspace_id } => {
                self.remove_workspace(workspace_id);
            }
            KernelEvent::WorkspaceMoved {
                workspace_id,
                to_index,
            } => {
                if let Some(pos) = self
                    .workspace_order
                    .iter()
                    .position(|id| id == workspace_id)
                {
                    let ws = self.workspace_order.remove(pos);
                    let clamped = (*to_index).min(self.workspace_order.len());
                    self.workspace_order.insert(clamped, ws);
                }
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
                split_id,
                direction,
                placement,
                ratio_bps,
            } => {
                let effective_split_id = if *split_id > 0 {
                    *split_id
                } else {
                    self.max_split_id().saturating_add(1)
                };
                if let Some(scr) = self.screens.get_mut(screen_id)
                    && scr.layout.split_leaf(
                        source_pane_id,
                        new_pane_id.clone(),
                        effective_split_id,
                        *direction,
                        *placement,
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
            KernelEvent::SplitResized {
                screen_id,
                split_id,
                ratio_bps,
                ..
            } => {
                if let Some(scr) = self.screens.get_mut(screen_id) {
                    scr.layout.set_ratio_by_id(*split_id, *ratio_bps);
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
            KernelEvent::TabRenamed { tab_id, title } => {
                if let Some(tab) = self.tabs.get_mut(tab_id) {
                    tab.title = title.clone();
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
            KernelEvent::TabMoved {
                tab_id,
                from_pane_id,
                to_workspace_id,
                to_pane_id,
                index,
            } => {
                if from_pane_id == to_pane_id {
                    if let Some(pane) = self.panes.get_mut(to_pane_id)
                        && let Some(pos) = pane.tab_order.iter().position(|id| id == tab_id)
                    {
                        let moved = pane.tab_order.remove(pos);
                        let at =
                            index.map_or(pane.tab_order.len(), |i| i.min(pane.tab_order.len()));
                        pane.tab_order.insert(at, moved);
                        pane.active_tab = Some(tab_id.clone());
                    }
                } else {
                    let mut emptied_src_screen = None;
                    if let Some(src) = self.panes.get_mut(from_pane_id) {
                        src.tab_order.retain(|id| id != tab_id);
                        if src.active_tab.as_ref() == Some(tab_id) {
                            src.active_tab = src.tab_order.last().cloned();
                        }
                        if src.tab_order.is_empty() {
                            emptied_src_screen = Some(src.screen_id.clone());
                        }
                    }
                    if let Some(tab) = self.tabs.get_mut(tab_id) {
                        tab.workspace_id = to_workspace_id.clone();
                        tab.pane_id = to_pane_id.clone();
                    }
                    if let Some(dst) = self.panes.get_mut(to_pane_id) {
                        dst.tab_order.retain(|id| id != tab_id);
                        let at = index.map_or(dst.tab_order.len(), |i| i.min(dst.tab_order.len()));
                        dst.tab_order.insert(at, tab_id.clone());
                        dst.active_tab = Some(tab_id.clone());
                    }
                    if let Some(screen_id) = emptied_src_screen
                        && self
                            .screens
                            .get(&screen_id)
                            .is_some_and(|scr| scr.layout.leaves().len() > 1)
                    {
                        self.remove_pane(&screen_id, from_pane_id, record.ts_ms);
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
            KernelEvent::AgentRenamed { session_id, title } => {
                if let Some(agt) = self.agents.get_mut(session_id) {
                    agt.title = title.clone();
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

    fn remove_pane(&mut self, screen_id: &ScreenId, pane_id: &PaneId, ts_ms: u64) {
        let Some(scr) = self.screens.get_mut(screen_id) else {
            return;
        };
        let sibling = scr.layout.close_sibling(pane_id);
        let old_layout = std::mem::replace(&mut scr.layout, SplitNode::Leaf(pane_id.clone()));
        match old_layout.remove_leaf(pane_id) {
            Ok(Some(new_layout)) => {
                scr.layout = new_layout;
                if &scr.active_pane == pane_id
                    && let Some(next_pane) = sibling
                        .filter(|s| scr.layout.contains(s))
                        .or_else(|| scr.layout.leaves().into_iter().next())
                {
                    scr.active_pane = next_pane;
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
                scr.layout = SplitNode::Leaf(pane_id.clone());
            }
            Err(restored) => {
                scr.layout = restored;
            }
        }
    }

    fn close_tab_in_pane(&mut self, pane_id: &PaneId, tab_id: &TabId, ts_ms: u64) {
        let mut emptied_screen = None;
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
            if pane.tab_order.is_empty() {
                emptied_screen = Some(pane.screen_id.clone());
            }
        }
        if let Some(tab) = self.tabs.remove(tab_id) {
            self.push_closed_tab(tab, ts_ms);
        }
        if let Some(screen_id) = emptied_screen
            && self
                .screens
                .get(&screen_id)
                .is_some_and(|scr| scr.layout.leaves().len() > 1)
        {
            self.remove_pane(&screen_id, pane_id, ts_ms);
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
