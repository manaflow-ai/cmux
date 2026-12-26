public import CmuxNextDaemon

/// The public ids of terminals on other machines, which an attach needs and a tab does not know:
/// it holds only the terminal's host id. A machine names a terminal when it is asked to keep it.
@MainActor
public final class RemoteTerminalNames {
    private var names: [String: [TerminalID: ResourceID]] = [:]
    private var asks = RemoteTerminalAsks()
    /// The terminal changes of each session with an ask open, by session.
    private var following: [String: (events: DaemonSideEvents, token: UInt64)] = [:]
    /// Keeps a terminal and names it (tests answer for it).
    var keep: @MainActor (DaemonConnection, TerminalID) async throws -> ResourceID? = { try await $0.keepTerminal($1) }
    /// The machine cannot name a terminal, or does not have it; once for each.
    private let refused: () -> Void
    /// These terminals of a session have an answer, or may be asked for again.
    private let changed: (_ session: String, _ terminals: Set<TerminalID>) -> Void

    public init(refused: @escaping () -> Void, changed: @escaping (_ session: String, _ terminals: Set<TerminalID>) -> Void) {
        self.refused = refused
        self.changed = changed
    }

    public func name(of ref: RemoteTerminalRef) -> ResourceID? { names[ref.sessionID]?[ref.terminalID] }

    public func learn(_ ref: RemoteTerminalRef, name: ResourceID) {
        names[ref.sessionID, default: [:]][ref.terminalID] = name
        asks.named(ref)
        unfollowIfDone(ref.sessionID)
    }

    /// Asks the terminal's machine for its name, unless that is under way or would find nothing new.
    public func ask(_ ref: RemoteTerminalRef, on daemon: DaemonService) {
        guard let connection = daemon.connection, asks.begin(ref) else { return }
        follow(ref.sessionID, on: daemon)
        // task-owner: one bounded keep request; `asks` dedupes it and a gone owner drops the result
        Task { [weak self, weak daemon, keep] in
            var name: ResourceID?
            // A machine that names terminals and has no name for this one is still taking it over.
            var settled = false
            do {
                name = try await keep(connection, ref.terminalID)
                settled = daemon?.supports(DaemonCapability.remoteTerminalTabs.rawValue) != true
            } catch { settled = true }
            guard let self else { return }
            if let name { names[ref.sessionID, default: [:]][ref.terminalID] = name }
            let answer = asks.finish(ref, named: name != nil, settled: settled && daemon?.connection === connection)
            if answer == .unnamed(tell: true) { refused() }
            unfollowIfDone(ref.sessionID)
            changed(ref.sessionID, [ref.terminalID])
        }
    }

    /// The session connected, dropped or restarted: what it could not name may be asked for again.
    public func connectionChanged(_ session: String) {
        _ = asks.terminalsChanged(on: session)
        unfollow(session)
    }

    /// Until the session has no ask open: a change of its terminals asks again for those without a name.
    private func follow(_ session: String, on daemon: DaemonService) {
        guard following[session] == nil else { return }
        let events = daemon.store.sideEvents
        let token = events.subscribe { [weak self] event in
            guard case .terminalRegistryChanged = event, let self else { return }
            let again = asks.terminalsChanged(on: session)
            unfollowIfDone(session)
            if !again.isEmpty { changed(session, again) }
        }
        following[session] = (events, token)
    }

    private func unfollowIfDone(_ session: String) {
        if !asks.follows(session) { unfollow(session) }
    }

    private func unfollow(_ session: String) {
        guard let (events, token) = following.removeValue(forKey: session) else { return }
        events.unsubscribe(token)
    }
}
