# A Mac window's right Dock is not a workspace row (kind `dock`)

- Section: Workspaces
- Mac sends: daemon `create-workspace {kind: "dock"}` for the Dock's workspace, and `docks[].sidebar_panel` in its window record (`workspace-kind-dock-v1`); the raw tree names the workspace `kind: "dock"`
- Phone: the Workspaces list leaves the Dock out, as the Mac's sidebar does (`DaemonTree.isHomeRow`); its tabs stay known for the Feed
- State: works
- Notes: the phone listed the Mac's ⌥⌘B Dock as a workspace named "Dock". `DockPanelWorkspaceTests` (CmuxMobileLiveTests); the daemon's `workspace.list` (CLI, MCP) and the Cloud host replica leave it out too.
