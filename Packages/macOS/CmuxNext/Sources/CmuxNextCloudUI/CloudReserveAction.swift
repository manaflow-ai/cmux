public import CmuxNextActions
public import CmuxNextSettings

/// Session Info's AutoCloud slider (RFD 0072, `cloudReserve.set`): the share of this computer AutoCloud keeps free
/// (`cloud.autoReservePercent`, 0...100), the setting the daemon's reserve rule and Auto read. Person-only like the
/// place controls, since it decides when chats leave this Mac: an agent's run and the control socket are refused.
@MainActor
public struct CloudReserveAction {
    /// The action's catalog id.
    public static let id: ActionID = "cloudReserve.set"
    private let settings: @MainActor () -> SettingsController?

    public init(settings: @escaping @MainActor () -> SettingsController?) { self.settings = settings }

    /// Binds the action in `registry`. The slider shows its stop at once; the write lands in cmux.json, which the
    /// daemon's reserve rule and the row read back.
    public func bind(into registry: ActionRegistry) {
        let settings = settings
        registry.bindEffect(Self.id, effect: { invocation in
            guard !invocation.isAgentRun, !invocation.viaControlSocket else { return .refused(CloudMoveStrings.placeIsPersons) }
            let raw = invocation["percent"]
            guard let settings = settings(), let percent = raw.flatMap({ $0.intValue ?? $0.stringValue.flatMap(Int.init) }),
                  (0...100).contains(percent) else {
                return .refused(CloudMoveStrings.placeModeRefused(raw.map { "\($0)" }))
            }
            return .applied(ActionConfirmation(send: {
                do { try await settings.set(.number(Double(percent)), at: CmuxConfigSnapshot.autoReservePath) } catch { return "\(error)" }
                return nil
            }))
        })
    }
}

extension ActionInvocation {
    /// Whether this is an agent's run: a cmux MCP run, or one naming the agent chat that sent it.
    public var isAgentRun: Bool { origin == .mcp || callerAgentSession != nil }
}
