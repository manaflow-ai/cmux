//! Which agent-started rows draw while `hides_started` hides the rest (`sidebar.showAgentSessions` off): one that waits
//! on the person, or one whose turn runs. Leo 2026-12-06, of his coordinator's "16 sessions are working": "just show
//! these on my sidebar and give them proper names". `SidebarSessionTreeState.needsPerson` in the app.

impl crate::sidebar_layout_engine::AgentState {
    pub(crate) fn draws_while_hidden(self) -> bool {
        matches!(self, Self::Blocked | Self::Running)
    }
}

impl crate::sidebar_list_rules::AgentState {
    pub(crate) fn draws_while_hidden(self) -> bool {
        matches!(self, Self::Blocked | Self::Running)
    }
}
