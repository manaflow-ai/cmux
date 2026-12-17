extension WorkspaceSpawn {
    /// Terminal-First (Work Style: Terminals, `on`): a workspace that would open on the New Tab page opens a terminal.
    /// `WindowManager.startWorkspace` applies it to every create (Cmd-N, New Window, New Space, a space switched to with
    /// nothing in it, the Dock's and a reopen's window, the launch's first workspace), so no entry point brings the page
    /// back. An asked-for chat (`firstChat`, `firstSession`: a chat link, Open in New Workspace) is the person's pick and stays.
    public func terminalFirst(_ on: Bool) -> WorkspaceSpawn {
        guard on, opensNewTabPage else { return self }
        var spawn = self
        spawn.opensNewTabPage = false
        return spawn
    }
}
