public import CmuxNextCloud

/// A Cloud Claude start with no model route ends here instead of launching. Launched, the chat had no
/// `ANTHROPIC_BASE_URL` and died on "Not logged in · Please run /login" (2026-11-29 06:33Z and 07:04Z).
extension CloudMachineRoute {
    /// A Claude chat with no connection of its own on a machine with no model-route report (``Verdict/unsupported``):
    /// nothing says its agent reaches a model, so it starts only on the machine's verified own sign-in (``prepare``'s
    /// `ownSignIn`). Any other agent, or a chat that carries its connection, starts on the image's software as before.
    public nonisolated static func refusesUnreported(_ verdict: Verdict, family: String?, carriesConnection: Bool) -> Bool {
        verdict == .unsupported && family == "claude" && !carriesConnection
    }

    /// The start's failure when it ends with no model route for Claude (``refusesUnreported(_:family:carriesConnection:)``):
    /// acpmux's `agent_session.route_unavailable` words (``CloudStartSessionStrings/routeUnavailable``), Retry on the machine.
    @MainActor public static func routeUnavailable(machine: String) -> CloudMoveFailure {
        CloudMoveFailure(message: CloudStartSessionStrings.routeUnavailable(machine, id: machine, agent: "claude", agentName: "Claude", router: false),
                         retry: .move(machineID: machine))
    }
}
