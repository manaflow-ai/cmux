import CmuxNextDaemon
import CmuxNextHomeEngine
import CmuxNextPages
import CmuxNextSettings

/// `cmux.chief.profile.*` of the home-channels page -> this build's Chief owner, with the person's
/// gesture confirmed on the app's trusted connection (ChiefProfilePageRelay). Thin: route only.
@MainActor
final class ChiefProfilePageRoute: PageProvider {
    nonisolated static let prefix = "cmux.chief.profile."
    private let relay: ChiefProfilePageRelay

    init(owner: ChiefConversationOwner) {
        relay = .shared(for: owner)
    }

    func call(_ op: String, params: CmuxNextSettings.JSONValue, context: PageCallContext) async throws -> CmuxNextSettings.JSONValue {
        guard op.hasPrefix(Self.prefix) else { throw PageError.unknownOp(op) }
        let operation = String(op.dropFirst("cmux.".count))
        try ChiefProfilePagePolicy.refuseIfDisabled(operation)
        var members = params.objectValue ?? [:]
        let key = DaemonPageRelay.idempotencyKey(members.removeValue(forKey: "idempotency_key")?.stringValue, context: context)
        do {
            let result = try await relay.send(operation: operation, params: try DaemonPageRelay.daemonParams(members),
                                              idempotencyKey: key, gestureEvent: context.userGesture ? context.gestureEvent : nil)
            return ChiefProfilePagePolicy.filter(try DaemonPageRelay.pageValue(result), operation: operation)
        } catch let error as DaemonError {
            throw DaemonPageRelay.pageError(error)
        }
    }
}
