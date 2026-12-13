public import Foundation

/// Why a terminal view lost its stream, as its placeholder names it.
public nonisolated enum TerminalDisconnectCause: Sendable, Equatable {
    case streamEnded
    case connectionLost
    case attachFailed
    case fellBehind
    /// An administrator turned off the feature that reaches this terminal's
    /// machine (`DisabledFeatures`); the view does not reconnect.
    case turnedOffByOrganization
    /// The session says the terminal no longer exists (it was closed); the view does not reconnect.
    case terminalClosed
}

/// A terminal view's link to its terminal. A disconnected view keeps its
/// last screen and re-attaches, by itself for a while, then on the next event
/// (shown again, a key press, a click, focus or Retry); an exited one never does.
public nonisolated enum TerminalConnectionStatus: Sendable, Equatable {
    case connected
    /// A restored view has not shown its terminal yet (first attach or a
    /// retry after it failed).
    case restoring
    /// A new view (a split, a tab) whose terminal the daemon has not confirmed yet: nothing to show
    /// but the pane's ground. It becomes `connected` at its first replay.
    case starting
    case disconnected(TerminalDisconnectCause, reconnecting: Bool)
    case exited
}

/// Why a dead terminal's host was lost when no exit status reached the
/// owner (tab `end.kind == host_lost`). The banner says "Terminal lost"
/// instead of "Process exited": the shell did not exit normally.
public nonisolated enum TerminalHostLoss: Sendable, Equatable {
    /// The host process ended (killed, crashed) before it reported an exit.
    case hostEnded
    /// A logout or session shutdown ended it.
    case sessionShutdown
    /// The owner no longer finds the host it recorded.
    case hostMissing
    /// The owner restarted the terminal after host losses until its restart
    /// budget ran out.
    case restartExhausted
    /// The owner's restart after a host loss failed.
    case restartFailed
    /// The owner's restart after a host loss found no free PTY: closing
    /// terminals frees one, then this terminal can restart.
    case restartFailedNoFreeTerminal
}

extension TerminalConnectionStatus {
    /// The status as diagnostics name it (the `link` of a surface in `debug.surfaces`).
    public var diagnosticName: String {
        switch self {
        case .connected: "connected"
        case .restoring: "restoring"
        case .starting: "starting"
        case .exited: "exited"
        case .disconnected(let cause, let reconnecting): "disconnected:\(cause)\(reconnecting ? ":reconnecting" : "")"
        }
    }
}
