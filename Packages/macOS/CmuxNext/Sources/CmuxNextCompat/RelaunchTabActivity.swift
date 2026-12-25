/// Per-tab activity flags read when deciding whether an app relaunch must wait.
public nonisolated struct RelaunchTabActivity: Sendable, Equatable {
    public var busyAgent: Bool
    public var runningCommand: Bool

    public init(busyAgent: Bool = false, runningCommand: Bool = false) {
        self.busyAgent = busyAgent
        self.runningCommand = runningCommand
    }
}

/// Shows the pane-still-opening notice when a layout resize hits a pending split stand-in.
/// Implemented by `DaemonService` in `CmuxNextDaemonService`.
@MainActor
public protocol PaneNotReadyNoticeSink: AnyObject {
    func showPaneNotReady(command: String, reference: String)
}
