# Workspace names: every phone surface names a workspace exactly as the Mac's sidebar row does

- Section: Sidebar
- Mac sends: `set-workspace-label {key, label}` (`workspace-label-v1`) with each row's shown name (`AppServices.shownWorkspaceName`: its title, its name, or the front tab's chat, page, terminal or CLI agent title while it keeps `workspace-N`), whenever that name changes
- Phone: the workspace list, the tabs screen's bar and workspace subtitle, the switcher and the overview read `Workspace.title`, which is the daemon's `label` (`DaemonTree.workspaceTitle`)
- State: works
- Notes: Aziz, 2026-12-18: iOS showed `workspace-63` where the sidebar showed "Diagnostics Onboarding". A Mac that has not published yet (older Mac) or a label a rename made stale falls back to the title, a front chat's title, then the name.
