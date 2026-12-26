extension WorkspaceSpawn {
    /// Applies Settings > General > Work style (`terminals`) to a spawn that asks for a default new workspace
    /// (`wantsNewTabPage`, normally a person's own action): with Terminals it opens a terminal instead of the New Tab
    /// page and sets ``personsTerminalWorkspace`` so close-selection and folded-group opening match the New Tab page.
    public mutating func applyWorkStyle(wantsNewTabPage: Bool, byPerson: Bool = true, terminals: Bool) {
        let wantsPage = wantsNewTabPage && command == nil && firstChat == nil && firstSession == nil
        _ = workStyle(terminals: terminals)
        settle(newTabPage: wantsPage && !terminals, byPerson: byPerson && wantsPage, terminals: terminals)
    }

    /// Returns a copy with ``applyWorkStyle(wantsNewTabPage:byPerson:terminals:)`` applied.
    public func applyingWorkStyle(wantsNewTabPage: Bool, byPerson: Bool = true, terminals: Bool) -> Self {
        var copy = self
        copy.applyWorkStyle(wantsNewTabPage: wantsNewTabPage, byPerson: byPerson, terminals: terminals)
        return copy
    }

    /// Whether a default first tab opens the New Tab page rather than a terminal.
    public static func opensFirstPage(terminals: Bool, canOpenPage: Bool) -> Bool {
        !terminals && canOpenPage
    }

    /// Whether a new empty workspace auto-opens its first tab (New Tab page under GUI work style,
    /// terminal on this Mac under Terminals work style; remote empty workspaces stay blank, cx-k21v).
    public static func opensFirstEmptyTab(terminals: Bool, isLocal: Bool, canOpenPage: Bool) -> Bool {
        terminals ? isLocal : canOpenPage
    }

    /// Whether a person's terminal workspace opening into `sourceWindow` should hold terminal keys.
    public func holdsTerminalKeys(target: String?, sourceWindow: String?, opensPage: Bool) -> Bool {
        personsTerminalWorkspace && !opensNewTabPage && target != nil && target == sourceWindow && !opensPage
    }

    /// Whether a person's local workspace create inherits the focused local pane's working directory.
    public func inheritsLocalCwd(byPerson: Bool, targetIsLocal: Bool, inheritsWindowCwd: Bool, focusedOnLocal: Bool) -> Bool {
        byPerson && cwd == nil && inheritedCwd == nil && targetIsLocal && inheritsWindowCwd && focusedOnLocal
    }
}
