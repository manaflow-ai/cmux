public import Foundation

/// `agent-session-set-policy` on an attached chat (cmux-tui `agent_session_settings.rs`): the
/// chat's acpmux policy, raised only with the person's proof that acpmux checks itself. The
/// daemon carries the exchange and decides nothing: unproved, acpmux answers a challenge for the
/// attached chat; proved, it applies the policy or refuses it.
public nonisolated struct AgentSessionPolicyRaise: Sendable {
    /// The attached chat's client: the verb acts on its tab's own session.
    public let client: AgentSessionAttachClient

    public init(client: AgentSessionAttachClient) { self.client = client }

    /// acpmux's answer to one `agent-session-set-policy`.
    public enum Answer: Sendable, Equatable {
        case applied
        /// acpmux asks the person's proof for `session` on its daemon run `instance`.
        case challenge(session: String, instance: String, nonce: String)
    }

    /// Sends `policy` for the attached chat, with `proof` (`nonce`, `personPolicy`) when
    /// there is one; throws the daemon's refusal (an unknown verb on an older daemon included).
    public func send(policy: String, proof: (nonce: String, personPolicy: String)? = nil) async throws -> Answer {
        var params: [String: any Sendable] = ["policy": policy]
        if let proof {
            params["policy_nonce"] = proof.nonce
            params["person_policy"] = proof.personPolicy
        }
        return try Self.answer(of: await client.call("agent-session-set-policy", params))
    }

    /// The answer in the daemon's `data`; a reply that is neither is a refusal.
    static func answer(of data: Data) throws -> Answer {
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if object?["applied"] as? Bool == true { return .applied }
        guard let challenge = object?["challenge"] as? [String: Any],
              let session = challenge["sessionId"] as? String,
              let instance = challenge["personInstance"] as? String,
              let nonce = challenge["nonce"] as? String else {
            throw AgentSessionAttachError(code: "agent_session.refused", message: "the daemon did not set the policy")
        }
        return .challenge(session: session, instance: instance, nonce: nonce)
    }
}
