public import CmuxHomeCore
public import CmuxNextDaemon
import CmuxNextHomeModel
import CmuxNextWakeups
import Foundation

/// The daemon side of the cloud: its proxy commands and its session lease.
public typealias HomeCloudEndpoint = CloudConversationCommands & CloudLeaseSessions

/// Follows the local daemon's connection and the signed-in account
/// (home-cloud-proxy.md section 2): each change re-leases the token and
/// reconfigures the cloud source.
public final class HomeCloudLink {
    /// The daemon connection with the cloud transport and the account it serves.
    public nonisolated struct Link: Equatable, Sendable {
        var endpoint: (any HomeCloudEndpoint)?
        /// The connection the endpoint talks over.
        var id: ObjectIdentifier?
        var userID: String?
        var displayName: String
        /// The chat server (`home.server`): the build's cmux Cloud with the
        /// Stack account (`userID`), or a self-hosted server over Tailscale,
        /// which names the person itself.
        var server: HomeCloudServer

        public init(endpoint: (any HomeCloudEndpoint)? = nil, id: ObjectIdentifier? = nil, userID: String? = nil, displayName: String,
                    server: HomeCloudServer = .hosted) {
            self.endpoint = endpoint
            self.id = id
            self.userID = userID
            self.displayName = displayName
            self.server = server
        }

        public static func == (lhs: Link, rhs: Link) -> Bool {
            lhs.id == rhs.id && lhs.userID == rhs.userID && lhs.displayName == rhs.displayName && lhs.server == rhs.server
        }
    }

    private let lease: HomeCloudLease
    private let source: CloudHomeSource
    private let localID: ParticipantID
    /// The Stack project the account signs in to (the Worker's user ids derive from it).
    private let stackProjectID: String?
    /// The link the rules act on, with its endpoint (the rules see only whether it has one).
    private var last: Link?
    /// The lease state machine's state: the rules are the Rust op `cloud.link_step`
    /// (cmux-home-rules `cloud/link.rs`); this runs the effects each step returns.
    private var state = HomeRules.CloudLinkState()
    /// The pending retry of a failed lease.
    private let retry: DemandTimer
    /// Runs while forced renewals wait (its first second, then the rest).
    private let cooldown: DemandTimer
    /// The hops and timer deadlines in flight, for tests to wait on.
    let probe = HomeCloudLinkProbe()

    /// `clock` runs the retry backoff; tests pass a manual clock.
    public init(lease: HomeCloudLease, source: CloudHomeSource, localID: ParticipantID, stackProjectID: String? = nil,
         clock: any Clock<Duration> = ContinuousClock()) {
        self.lease = lease
        self.source = source
        self.localID = localID
        self.stackProjectID = stackProjectID
        retry = DemandTimer(owner: "App.homeCloud.leaseRetry", clock: clock)
        cooldown = DemandTimer(owner: "App.homeCloud.renewCooldown", clock: clock)
        source.onLeaseMissing { [weak self, probe] in
            probe.hopStarted()
            // task-owner: one hop to the main actor; ends at once
            Task { @MainActor in
                self?.handle(.leaseMissing)
                probe.hopEnded()
            }
        }
        source.onLeaseProven { [weak self, probe] in
            probe.hopStarted()
            // task-owner: one hop to the main actor; ends at once
            Task { @MainActor in
                self?.handle(.leaseProven)
                probe.hopEnded()
            }
        }
    }

    /// One observed link. Returns once the source is configured for it.
    ///
    /// The source acts as an account only once the daemon holds that
    /// account's lease; a failed lease is tried again after a backoff until
    /// it holds or the link changes. A new display name alone keeps the
    /// lease. A self-hosted server needs no Stack account; another server is
    /// another account, and the previous one ends first.
    public func apply(_ link: Link) async {
        let previous = last
        let effects = step(.apply(link: link.wire))
        if link.wire != previous?.wire { last = link }
        guard let expectedUserID = run(effects, links: [previous, link]), let endpoint = link.endpoint else { return }
        let outcome = await lease.sync(endpoint, expectedUserID: expectedUserID, server: link.server)
        run(step(.synced(link: link.wire, outcome: outcome.wire)), links: [link])
        // Published after the follow-up work above, so a test that waits
        // for idle never sees the gap between two lease steps.
        probe.setLeasing(state.leasing)
    }

    /// The daemon asked for a lease (`cloud-session-needed`). A request that
    /// names a lease this link already replaced (`expiresAt`), or that
    /// arrives while lease work runs, needs nothing more; a forced renewal
    /// soon after one succeeded waits for the cooldown.
    public func sessionNeeded(reason: String, expiresAt: UInt64? = nil) {
        handle(.sessionNeeded(reason: reason, expiresAt: expiresAt))
    }

    private func handle(_ event: HomeRules.CloudLinkEvent) {
        run(step(event), links: [])
    }

    /// One `cloud.link_step`: the new state and the effects to run.
    private func step(_ event: HomeRules.CloudLinkEvent) -> [HomeRules.CloudLinkEffect] {
        do {
            let reply: HomeRules.CloudLinkStepReply = try HomeRules.call("cloud.link_step", HomeRules.CloudLinkStepRequest(state: state, event: event))
            state = reply.state
            return reply.effects
        } catch {
            assertionFailure("cloud.link_step: \(error)")
            return []
        }
    }

    /// Runs `effects` in order. `links`: the Swift links an effect's link can
    /// name (by the rules' equality), besides `last`. Returns the account a
    /// `sync` effect expects (`.some(nil)`: any) for the caller to await.
    @discardableResult
    private func run(_ effects: [HomeRules.CloudLinkEffect], links: [Link?]) -> String?? {
        func resolve(_ wire: HomeRules.CloudLinkWire?) -> Link? {
            guard let wire else { return nil }
            return (links + [last]).lazy.compactMap { $0 }.first { $0.wire == wire }
        }
        var sync: String??
        for effect in effects {
            switch effect {
            case .rename(let identity): source.rename(cloudIdentity(identity))
            case let .configure(commands, wire, identity, leased):
                let link = resolve(wire)
                source.configure(commands: commands == .endpoint ? link?.endpoint : nil, link: link?.id,
                                 identity: identity.map(cloudIdentity), leased: leased)
            case .sync(_, let expectedUserID):
                probe.setLeasing(state.leasing)
                sync = .some(expectedUserID)
            case let .renew(reason, answering, wire, _):
                if let link = resolve(wire) { renew(reason: reason, answering: answering, on: link) }
            case .leaseRenewed(let subject): source.leaseRenewed(subject: subject)
            case .scheduleRetry(let afterMs):
                retry.schedule(after: .milliseconds(Int64(afterMs))) { @MainActor [weak self, probe] in
                    self?.handle(.retryFired)
                    probe.fired()
                }
            case .cancelRetry: retry.cancel()
            case .scheduleCooldown(let afterMs):
                cooldown.schedule(after: .milliseconds(Int64(afterMs))) { @MainActor [weak self, probe] in
                    self?.handle(.cooldownFired)
                    probe.fired()
                }
            case .cancelCooldown: cooldown.cancel()
            }
        }
        return sync
    }

    /// The `renew` effect: lease work on `current`, whose outcome steps `renewed`.
    private func renew(reason: String, answering: UInt64?, on current: Link) {
        guard let endpoint = current.endpoint else { return }
        probe.setLeasing(state.leasing)
        lease.renew(endpoint, reason: reason, server: current.server,
                    expectedUserID: { [source] in source.accountID }) { [weak self, source] outcome in
            guard let self else {
                if case .leased(let subject, _) = outcome { source.leaseRenewed(subject: subject) }
                return
            }
            run(step(.renewed(reason: reason, answering: answering, link: current.wire, outcome: outcome.wire)), links: [current])
            probe.setLeasing(state.leasing)
        }
    }

    private func cloudIdentity(_ identity: HomeRules.CloudLinkIdentity) -> CloudIdentity {
        CloudIdentity(stackUserID: identity.stackUserId, displayName: identity.displayName, localID: localID,
                      stackProjectID: identity.selfHosted ? nil : stackProjectID)
    }

    #if DEBUG
    /// Waits until the hops started so far ran and the lease work they and
    /// earlier calls started ended, with what that work started in turn
    /// (tests): one wait on the probe's idle signal. A timer deadline that
    /// passed is not covered: wait for it with `timersFired(atLeast:)`.
    func settle() async {
        await probe.wait { $0.isIdle }
    }

    #endif
}

// The JSON of `cloud.link_step` (cmux-home-rules `cloud/link.rs`): generated `HomeRules.CloudLink*` types.

/// Rust's `Link` equality: all but `hasEndpoint` match.
nonisolated extension HomeRules.CloudLinkWire: Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.userId == rhs.userId && lhs.displayName == rhs.displayName && lhs.server == rhs.server
    }
}

nonisolated extension HomeCloudLink.Link {
    var wire: HomeRules.CloudLinkWire {
        let server: HomeRules.CloudLinkServer = switch self.server {
        case .hosted: .hosted
        case .selfHosted(let url): .selfHosted(url: url.absoluteString)
        }
        return HomeRules.CloudLinkWire(hasEndpoint: endpoint != nil, id: id.map { "\($0)" }, userId: userID,
                                       displayName: displayName, server: server)
    }
}

extension HomeCloudLease.Outcome {
    var wire: HomeRules.CloudLinkOutcome {
        switch self {
        case .leased(let subject, let expiresAt): .leased(subject: subject, expiresAt: expiresAt)
        case .selfHosted(let info):
            .selfHosted(info: HomeRules.CloudLinkSelfHostInfo(userId: info.userID, login: info.login, displayName: info.displayName))
        case .signedOut: .signedOut
        case .failed: .failed
        case .superseded: .superseded
        }
    }
}
