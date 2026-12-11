public import CmuxNextDaemon

/// A connected computer other than the pane's own (remote-spaces-DESIGN.md D3): it exists only for a daemon that is
/// connected and named, and the spawns of new work beside a tab take only this, so an unresolved or offline computer
/// cannot get a terminal or a chat.
public struct ConnectedMachine {
    public let daemon: DaemonService
    public let connection: DaemonConnection
    public let session: String
    @MainActor public init?(_ daemon: DaemonService?) {
        guard let daemon, let connection = daemon.connection, let session = daemon.identity?.sessionID else { return nil }
        self.daemon = daemon
        self.connection = connection
        self.session = session
    }
}

/// The computer new work beside a tab starts on (remote-spaces-DESIGN.md D3, S13): the pane's own (`home`, whose
/// folder rules are NewTerminalStart's), another connected one in the tab's folder there, or one not connected or not
/// known (refused, never This Mac instead).
public enum WorkOrigin {
    case home
    case machine(ConnectedMachine, name: String, folder: String?)
    case notConnected(name: String)
    /// Another computer's terminal tab that names no computer (a remote-terminal tab without its reference).
    case unknown

    /// The connected computer's daemon and the tab's folder there, for ``machine(_:name:folder:)``; nil otherwise.
    public var remote: (daemon: DaemonService, folder: String?)? {
        guard case .machine(let machine, _, let folder) = self else { return nil }
        return (machine.daemon, folder)
    }
}

/// Where a new chat beside a tab runs (remote-spaces-DESIGN.md D3): on the pane's own computer, or on another connected
/// computer as a detached conversation there with a reference tab here (``RemoteConversations``).
public enum RemoteChatPlace {
    case here
    case machine(ConnectedMachine, folder: String?)

    /// The other computer's daemon; nil for ``here``.
    @MainActor public var machine: DaemonService? {
        guard case .machine(let machine, _) = self else { return nil }
        return machine.daemon
    }

    /// The tab's folder on the other computer, which its chat starts in; nil for ``here`` or no folder known.
    public var folder: String? {
        guard case .machine(_, let folder) = self else { return nil }
        return folder
    }
}
