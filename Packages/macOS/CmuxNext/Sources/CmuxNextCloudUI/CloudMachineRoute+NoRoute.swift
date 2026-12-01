public import CmuxNextCloud
import os

/// A Cloud Claude start with no model route ends here instead of launching. Launched, the chat had no
/// `ANTHROPIC_BASE_URL` and died on "Not logged in · Please run /login" (2026-11-29 06:33Z and 07:04Z).
extension CloudMachineRoute {
    /// A Claude chat with no connection of its own on a machine with no model-route report (``Verdict/unsupported``):
    /// nothing says its agent reaches a model, so it starts only on the machine's verified own sign-in (``prepare``'s
    /// `ownSignIn`). Any other agent, or a chat that carries its connection, starts on the image's software as before.
    public nonisolated static func refusesUnreported(_ verdict: Verdict, family: String?, carriesConnection: Bool) -> Bool {
        verdict == .unsupported && family == "claude" && !carriesConnection
    }

    /// Whether a machine whose check came back with `verdict` serves this start with no update (``starts(_:agent:carriesConnection:)``),
    /// where a chat ``refusesUnreported(_:family:carriesConnection:)`` takes it only on `ownSignIn`: whether the machine's own
    /// Claude sign-in works now (``prepare``'s `ownSignIn`).
    static func startsHere(_ verdict: Verdict, agent: Agent?, carriesConnection: Bool, family: String?,
                           ownSignIn: (@MainActor () async -> Bool)?) async -> Bool {
        guard starts(verdict, agent: agent, carriesConnection: carriesConnection) else { return false }
        guard refusesUnreported(verdict, family: family, carriesConnection: carriesConnection) else { return true }
        return await ownSignIn?() == true
    }

    /// A machine with no model-route report after its update: the start goes on with the machine's own software,
    /// unless the chat ``refusesUnreported(_:family:carriesConnection:)`` and `ownSignIn` does not answer yes, which
    /// ends it with ``routeUnavailable(machine:)``.
    static func startUnreported(machine: String, family: String?, carriesConnection: Bool, ownSignIn: (@MainActor () async -> Bool)?,
                                logger: Logger) async throws {
        if refusesUnreported(.unsupported, family: family, carriesConnection: carriesConnection), await ownSignIn?() != true {
            logger.info("cloud start chat: \(machine, privacy: .public) has no model-route report after its update and its Claude has no working sign-in; refusing with no route")
            throw await routeUnavailable(machine: machine)
        }
        logger.info("cloud start chat: \(machine, privacy: .public) has no model-route report after its update, or the update did not end in time; starting on its own software")
    }

    /// The start's failure when it ends with no model route for Claude (``refusesUnreported(_:family:carriesConnection:)``):
    /// acpmux's `agent_session.route_unavailable` words (``CloudStartSessionStrings/routeUnavailable``), Retry on the machine.
    @MainActor public static func routeUnavailable(machine: String) -> CloudMoveFailure {
        CloudMoveFailure(message: CloudStartSessionStrings.routeUnavailable(machine, id: machine, agent: "claude", agentName: "Claude", router: false),
                         retry: .move(machineID: machine))
    }
}
