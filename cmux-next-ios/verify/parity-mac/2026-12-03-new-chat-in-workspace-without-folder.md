# A new agent chat in a workspace with no folder starts in the workspace's own folder, as on the Mac

- Section: Agent Chat
- Mac sends: `workspace.agent_start.get {workspace}` answers the phone through its lane (cmux-mobile-host `policy.rs`, `DaemonLanePolicy`), a read with no `cwd` seed; acpmux makes the workspace's agent-home folder for the phone's `session/new` (`server/remote_guard/agent_home_folder.rs`)
- Phone: New Tab > Claude in a workspace with no terminal (`LiveWorkspaceCreation.macStartFolder(of:)`)
- State: partial
- Notes: Aziz, 2026-12-03 (I17): "I dislike the banner which says The workspace has no folder on this Mac. Open a terminal tab first." The Mac's own rule decides the folder (chosen folder, a terminal's project folder, else `<agent-home>/<workspace key>`); the phone no longer asks the person to open a terminal. A Mac too old to answer says to update cmux on it. Unit and acpmux tests; the live pair run is not done yet.
