/// A refused agent chat start on another machine: the machine's `error_code` (`agent_session.*`) and text.
/// The app's own agent session client is gone (the engine runs this Mac's chats); the codes stay for the
/// refusal table (`AgentRemoteStartRefusal`), which names a remote machine's refusal in the person's words.
public struct AgentSessionAttachError: Error, Sendable, Equatable {
    public var code: String
    public var message: String
    /// A typed refusal's facts (the response's `data`), when it has them.
    public var details: JSONValue? = nil

    public init(code: String, message: String, details: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.details = details
    }

    /// `agent_session.needs_keyed_start`: whether that machine's daemon says a keyed restart of
    /// its acpmux loses nothing (`safe_to_restart`); nil for any other refusal.
    public var keyedRestartSafe: Bool? {
        guard code == Self.needsKeyedStart else { return nil }
        return details?["safe_to_restart"]?.boolValue ?? false
    }

    public static let needsKeyedStart = "agent_session.needs_keyed_start"
    /// The refusal of a start on a teammate's Cloud machine (the card's New Cloud Machine, startRefusal.ts).
    public static let teamMachine = "agent_session.team_vm_blocked"

    /// The code the card sees: an owner check's refusal (`host_unverified`) on a machine its link
    /// says is a teammate's is that teammate refusal; every other code is as it came.
    public static func classified(_ code: String, teammate: Bool) -> String {
        code == "agent_session.host_unverified" && teammate ? teamMachine : code
    }

    /// A start that reached a machine that needs an update to take its endpoint credential.
    public static let endpointCredentialsUnsupported = "app.endpoint_credentials_update"
    /// A Codex start that carries a credential to a machine that would drop its provider (cmux#45774);
    /// `AgentRemoteStartRefusal.olderDaemonCodes` updates the machine and starts again.
    public static let codexCredentialsUnsupported = "app.codex_credentials_update"
    /// A start on a machine whose daemon does not serve agent chat starts.
    public static let startUnsupported = "agent_session.start_unsupported"
}
