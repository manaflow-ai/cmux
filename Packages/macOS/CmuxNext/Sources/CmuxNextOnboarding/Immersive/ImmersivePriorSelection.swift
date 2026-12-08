/// Each window's workspace as the launch restored it, read before the immersive walk starts, so exiting the
/// walk shows the person's own layout again: the walk's demo workspaces, its cleanup and the classic migration
/// after it all move a window's selection, and nothing else puts it back.
nonisolated public struct ImmersivePriorSelection: Sendable, Equatable {
    /// Window id and the workspace it showed, for windows that showed one of the person's own.
    public let windows: [Selection]

    public struct Selection: Sendable, Equatable {
        public let window: String
        public let workspace: String
    }

    /// `windows`: each window's id and shown workspace at launch. `launchMade` is the workspace the launch
    /// made for an empty tree (a new person's first New Tab): it is not theirs to return to.
    public init(_ windows: [(window: String, workspace: String?)], launchMade: String?) {
        self.windows = windows.compactMap { entry in
            guard let workspace = entry.workspace, workspace != launchMade else { return nil }
            return Selection(window: entry.window, workspace: workspace)
        }
    }

    /// The windows to show their prior workspace again: still open, now showing another that `from` allows
    /// moving off, and that prior workspace still there (`exists`). A window that already shows it, whose
    /// workspace closed, or that shows one `from` refuses (the person's later choice) is left as it is.
    public func reselections(now: [(window: String, workspace: String?)], exists: (String) -> Bool,
                             from: (String?) -> Bool = { _ in true }) -> [(window: String, workspace: String)] {
        windows.compactMap { prior in
            guard let current = now.first(where: { $0.window == prior.window }),
                  current.workspace != prior.workspace, from(current.workspace),
                  exists(prior.workspace) else { return nil }
            return (prior.window, prior.workspace)
        }
    }

    /// Shows each of ``reselections(now:exists:from:)`` through `select(window, workspace)`.
    public func reselect(now: [(window: String, workspace: String?)], exists: (String) -> Bool,
                         from: (String?) -> Bool = { _ in true }, select: (String, String) -> Void) {
        for (window, workspace) in reselections(now: now, exists: exists, from: from) { select(window, workspace) }
    }
}
