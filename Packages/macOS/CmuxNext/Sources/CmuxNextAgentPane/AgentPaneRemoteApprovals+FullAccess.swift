import Foundation

/// Full access on an SSH machine (cmux#86971). A chat there starts in Ask: that machine's daemon
/// never takes a caller's word for the person's consent. The person grants Full access per
/// machine with local authentication on this Mac; the grant holds for that machine's current
/// daemon run only, and a new chat there is then raised through acpmux's own proof check
/// (``AgentRemoteFullAccessRaise``). A Full access pick in a chat whose machine has no grant is
/// answered here, with the notice that offers it.
extension AgentPaneRemoteApprovals {
    /// A switch into a mode that skips approvals (by session/set_mode, or by a config option whose
    /// value is such a mode) answered on this Mac: refused while `sessions.allowFullAccess` is off
    /// (acpmux enforces the same setting for every client, hub/start_mode.rs; this answers the page
    /// without the round trip), and in a chat on an SSH machine the person has not granted Full
    /// access, where the transport is told to offer the grant.
    @MainActor static func fullAccessRefusal(_ facts: AgentPaneTransport.Facts, socket: AcpmuxPaneSocket,
                                             transport: AgentPaneTransport) -> AgentPaneTransport.Step? {
        guard let setting = facts.setting else { return nil }
        let value: String = switch setting.asked {
        case .mode(let mode): mode
        case .option(_, let value): value
        }
        guard AgentPaneModeConfirmation.isFullAccess(value) else { return nil }
        if transport.allowsFullAccess() {
            guard let approvals = transport.remoteApprovals, !approvals.fullAccessGranted else { return nil }
            transport.onRemoteFullAccessNeeded?(approvals)
        }
        return AgentPaneTransport.refuse(.refuse(.fullAccessOff, method: facts.method, requestID: facts.pageID), socket: socket)
    }

    /// Whether the person granted Full access to this machine's current daemon run.
    var fullAccessGranted: Bool { AcpmuxRemotePersonKeys.shared.fullAccess(machine: machineID) }

    /// A copy whose ``grantFullAccess`` authenticates the person on this Mac with `authenticate`,
    /// keys the machine's daemon with ``restart`` when this app holds no key for it, and records
    /// the grant for the daemon run that holds the key.
    public func offeringFullAccess(authenticate: @escaping @Sendable (_ reason: String) async -> Bool) -> Self {
        let (machine, restart) = (machineID, restart)
        return Self(machineID: machineID, label: label, restart: restart, grantFullAccess: {
            await AcpmuxRemotePersonKeys.shared.authenticateAndGrantFullAccess(
                machine: machine, authenticate: { await authenticate(Self.fullAccessReason) },
                restart: { await restart() == nil })
        }, prepare: prepare)
    }

    static func fullAccessTitle(_ machine: String) -> String {
        String(format: String(localized: "agentPane.remoteFullAccess.title", defaultValue: "Full access is not granted on %@", bundle: .localizedModule), machine)
    }

    static func fullAccessDetail(_ machine: String) -> String {
        String(format: String(localized: "agentPane.remoteFullAccess.detail", defaultValue: "Chats on %@ ask before they act. Grant Full access to let new chats there edit files and run commands without asking. The grant ends when that machine's agent service restarts.", bundle: .localizedModule), machine)
    }

    static var fullAccessGrant: String {
        String(localized: "agentPane.remoteFullAccess.grant", defaultValue: "Grant Full Access", bundle: .localizedModule)
    }

    static var fullAccessGrantFailed: String {
        // retry-prompt-ok: local authentication is the person's choice; the button stays to try again.
        String(localized: "agentPane.remoteFullAccess.grantFailed", defaultValue: "Full access was not granted. Authenticate on this Mac, then try again.", bundle: .localizedModule)
    }

    /// The reason the system's authentication sheet shows.
    static var fullAccessReason: String {
        String(localized: "agentPane.remoteFullAccess.reason", defaultValue: "let new agent chats on this machine edit files and run commands without asking", bundle: .localizedModule)
    }
}

extension AgentPaneRemoteApprovals {
    /// `transport`'s approvals events (remote approvals off, Full access not granted on an SSH
    /// machine, a peer that did not count this Mac's allow) show `view`'s approvals notice; nil
    /// `view`: they show nothing.
    @MainActor static func bindNotices(of transport: AgentPaneTransport, to view: AgentPaneView?) {
        guard let view else {
            (transport.onRemoteApprovalsOff, transport.onRemoteFullAccessNeeded, transport.onPeerApprovalsOff) = (nil, nil, nil)
            return
        }
        transport.onRemoteApprovalsOff = { [weak view] approvals in view?.showRemoteApprovalsOff(approvals) }
        transport.onRemoteFullAccessNeeded = { [weak view] approvals in view?.showRemoteFullAccessGrant(approvals) }
        transport.onPeerApprovalsOff = { [weak view] reason in view?.showPeerApprovalsOff(reason) }
    }
}
