- 2026-11-30 (lane/sidebar-churn-harness-bg-row, sidebar-ephemeral-session-churn): Sidebar-Look: Leo, 2026-11-30:
  "the sidebar keeps redrawing adjusting things keep moving and getting added". In the Priority view, running chats
  that no row lists (acpmux `requiresOpen`: ephemeral one-shots and agent-started lanes) draw one
  "N running in background" header row under the rows, styled as the Archived fold's header, instead of nothing; it
  draws and lays out nothing at 0 and while the panel is collapsed, so a burst of one-shots moves no row. Model
  `SidebarPriorityPanel.background` (counted in `SidebarPriorityFeed.panel()`), placement
  `SidebarPriorityPanelView.placeBackground`. Regression:
  `SidebarPriorityOpenedSessionsTests.hiddenRunningChatsAreOneBackgroundCount`.
