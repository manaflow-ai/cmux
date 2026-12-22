import CmuxNextCompat
public import CmuxNextDaemon

/// Full access for a new chat on an SSH machine the person granted it to (cmux#86971).
///
/// The machine's daemon starts every chat there in Ask, whatever its caller says: a client of
/// that daemon can claim any field, and none is proof of the person's consent. The chat is then
/// raised to `approve-all` through acpmux's own policy grant: acpmux issues a challenge for this
/// chat on its daemon run, and only a proof made with the person key this app holds for that run
/// counts (``AgentSessionPolicyRaise``, acpmux `hub/person/policy_grant.rs`). This app makes that
/// proof only when the person authenticated on this Mac and granted Full access to that very run
/// (``AcpmuxRemotePersonKeys/policyProof(machine:instance:session:policy:nonce:)``), and only for
/// the chat it just started. A restart, a new key or a challenge for another chat gets no proof,
/// and the chat stays in Ask.
public nonisolated final class AgentRemoteFullAccessRaise: Sendable {
    /// The policy that answers every permission prompt (acpmux `approve-all`).
    public static let policy = "approve-all"

    let machine: String
    let session: String
    private let keys: AcpmuxRemotePersonKeys
    private let done = Mutex(false)

    /// A raise of `session` on `machine` (an SSH machine, nil for any other), or nil when the
    /// person granted that machine nothing.
    public init?(machine: String?, session: String, keys: AcpmuxRemotePersonKeys = .shared) {
        guard let machine, keys.fullAccess(machine: machine) else { return nil }
        self.machine = machine
        self.session = session
        self.keys = keys
    }

    /// Raises the chat once, on its first attach; later attaches (a reconnect) leave it as the
    /// person set it since. True when acpmux applied the policy.
    @discardableResult
    public func runOnce(_ raise: AgentSessionPolicyRaise) async -> Bool {
        let first = done.withLock { done in
            defer { done = true }
            return !done
        }
        guard first else { return false }
        return await run(raise)
    }

    func run(_ raise: AgentSessionPolicyRaise) async -> Bool {
        let session: String, instance: String, nonce: String
        switch try? await raise.send(policy: Self.policy) {
        case .applied?: return true
        case .challenge(let named, let run, let issued)?: (session, instance, nonce) = (named, run, issued)
        case nil: return false
        }
        guard session == self.session,
              let proof = keys.policyProof(machine: machine, instance: instance, session: session,
                                           policy: Self.policy, nonce: nonce) else { return false }
        return (try? await raise.send(policy: Self.policy, proof: (nonce, proof))) == .applied
    }
}
