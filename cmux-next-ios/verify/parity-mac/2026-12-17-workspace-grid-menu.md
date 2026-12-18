# The workspace's menu in the tab grid's More (the Mac's workspace row menu)

- Section: Workspaces
- Mac sends: the sidebar row's menu (`ContextMenuEssentials.menus[.workspaceRow]`): Rename Workspace, Color, Reset
  Color, Pin / Unpin Workspace, Mark as Read / Unread, Duplicate Workspace, Dismiss Highlight; Move to Group, Move to
  Space, Remove from Group; Copy Workspace Link; Archive Workspace, Close Workspace
- Phone: the tab grid's More, in four sections: New (the grid's (+) options) and Select Tabs; under the workspace's
  name Rename…, Appearance (Color, Reset Color, Set Icon…, Remove Icon), Pin, Mark as Read / Unread, Duplicate, Move
  to Group…, Remove from Group, Copy Link; then Close All Tabs and Close Workspace. Each row is the Workspaces row's
  own `WorkspaceCreator` call, or the grid's own step for New, Select Tabs and Close All Tabs.
- State: partial
- Notes: Not on the phone: Move to Space and Archive Workspace (not in the Workspaces row's menu either); Dismiss
  Highlight (the Mac's attention ring, which the phone does not draw). Reopen Closed Tab, Close Other Tabs, New Tab
  Group and sorting tabs have no workspace-level verb on the Mac (each is a tab's menu row, as on the phone's card
  and page menus); Files and Links and Connected Devices belong to a terminal tab's menu.
  `GridWorkspaceMenuUITests`, `WorkspaceGridMenuTests`.
