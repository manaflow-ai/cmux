import CmuxNextCompat
import Foundation

/// Why a peer of this Mac's agent daemon (a chat opened with `--host`) did not count an allow
/// signed by this Mac (peer-route approvals, ``AcpmuxMacApprover``).
public nonisolated enum AgentPanePeerApprovals: Sendable, Equatable {
    /// The peer, by this Mac's daemon's name for it, has not enrolled this Mac.
    case notEnrolled(peer: String)
    /// The person's answer for a prompt of `peer` waits while this Mac enrolls there; it goes
    /// once enrolled (``AgentPaneTransport/enrollThenRetry(peer:pageID:frame:)``).
    case enrolling(peer: String)
    /// Enrolling this Mac on `peer` for the person's answer failed, in the command's own words.
    case enrollFailed(peer: String, reason: String)
    /// The allow was not a one-time allow (an Always allow): only those count from this Mac.
    case onceOnly
    /// An answer with notes: the peer counts no proof over notes from this Mac.
    case notes
    /// The answer did not come from the person's own click (a key, a posted event): this Mac signs
    /// only a clicked Allow once for another machine.
    case notClicked
    /// This Mac's approver key could not be read or could not sign.
    case noApproverKey
    /// This Mac had no record of the ask (its nonce and run) when the person answered, or the ask
    /// changed while it signed: the peer refused the answer it could not prove. The ask stays open.
    case notRecorded
}

/// This app's side of peer-route approvals (``AcpmuxMacApprover``): this Mac's approver key, the
/// local daemons its hosts gave that key to, and what a pane's Enroll this Mac runs. One per app:
/// the app's composition root makes it and hands it to its hosts and panes; a test makes its own.
@MainActor
public final class AgentPanePeerApprover {
    /// The key a one-time Allow on a peer's prompt is signed with.
    public nonisolated let key: AcpmuxMacApprover
    /// Enrolls this Mac's approver key on `peer` (`acpmux host approvals enroll PEER`, over the
    /// person's own ssh to that machine), run against the daemon `daemon` names (its
    /// `ACPMUX_HOME` and `ACPMUX_SOCKET`: the one this pane talks to, which knows `peer` and holds
    /// this Mac's key): nil once enrolled, else what failed, in that command's words. nil offers
    /// no Enroll button.
    public let enroll: ((_ peer: String, _ daemon: [String: String]) async -> String?)?
    private struct RegisteredDaemon: Equatable {
        var pid: Int32
        var process: AcpmuxDaemonStop.Daemon
        var identityID: String
    }

    /// The `ACPMUX_HOME` and `ACPMUX_SOCKET` of each local daemon this app gave its key to, by
    /// socket path: what a pane on that socket enrolls through.
    var daemons: [String: [String: String]] = [:]
    /// Live daemon instances that already accepted `_acpmux/mac_approver_set` for our current key.
    private var registered: [String: RegisteredDaemon] = [:]
    /// Coalesces concurrent registrations for the same daemon socket.
    private var inFlightRegistrations: [String: Task<Void, Never>] = [:]
    /// Pooled person connection reused across daemon restarts instead of opening a fresh socket per connect.
    private let personSession = AcpmuxPersonSession()

    public init(key: AcpmuxMacApprover, enroll: ((_ peer: String, _ daemon: [String: String]) async -> String?)? = nil) {
        self.key = key
        self.enroll = enroll
    }

    /// The daemon a pane on `socket` enrolls through: the one this app registered there, else
    /// that socket alone.
    func daemon(socket: String?) -> [String: String] {
        guard let socket else { return [:] }
        return daemons[socket] ?? ["ACPMUX_SOCKET": socket]
    }

    /// Gives this Mac's acpmux the public key, so `acpmux host enroll` there knows which key to
    /// enroll on a peer (`_acpmux/mac_approver_set`, the person only), once per live daemon
    /// instance (a restarted daemon holds none: `thisMac` is in its memory only). Off the pane's
    /// connect path.
    nonisolated func register(_ environment: AcpmuxEnvironment, daemonPid: Int32? = nil) {
        // task-owner: one short coalesced person call (5 s deadline at most) per new daemon instance
        Task { @MainActor in await self.registerNow(environment, daemonPid: daemonPid) }
    }

    func registerNow(_ environment: AcpmuxEnvironment, daemonPid: Int32? = nil,
                     processLookup: @escaping @Sendable (Int32) -> AcpmuxDaemonStop.Daemon? = AcpmuxDaemonStop.kernelProcess(pid:),
                     sendApprover: (@MainActor (AcpmuxEnvironment, (id: String, publicKey: String), String) async -> Bool)? = nil) async {
        let socket = environment.socketPath
        daemons[socket] = ["ACPMUX_HOME": environment.home.path, "ACPMUX_SOCKET": socket]
        if let running = inFlightRegistrations[socket] {
            await running.value
        }
        guard let identity = await key.loadedIdentity() else { return }
        let liveProcess = daemonPid.flatMap(processLookup)
        if let daemonPid, let liveProcess,
           registered[socket] == RegisteredDaemon(pid: daemonPid, process: liveProcess, identityID: identity.id) {
            return
        }
        // task-owner: stored in inFlightRegistrations and removed when complete; bounded by 5 s socket deadline.
        let task = Task {
            let name = await MacName().displayName()
            let accepted: Bool
            if let sendApprover {
                accepted = await sendApprover(environment, identity, name)
            } else if let lease = await personSession.open(environment) {
                defer { lease.close() }
                if lease.isPerson {
                    // nil: a daemon too old for peer-route approvals, nothing to give it.
                    accepted = await lease.call("_acpmux/mac_approver_set", ["id": identity.id, "publicKey": identity.publicKey, "name": name]) != nil
                } else {
                    accepted = false
                }
            } else {
                accepted = false
            }
            if accepted, let daemonPid, let liveProcess {
                registered[socket] = RegisteredDaemon(pid: daemonPid, process: liveProcess, identityID: identity.id)
            }
        }
        inFlightRegistrations[socket] = task
        await task.value
        if inFlightRegistrations[socket] == task {
            inFlightRegistrations[socket] = nil
        }
    }
}
