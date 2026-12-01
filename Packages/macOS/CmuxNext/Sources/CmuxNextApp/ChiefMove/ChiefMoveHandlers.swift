import CmuxNextActions
import CmuxNextDaemonService
import Foundation

/// "Move Chief To…" and its rollback: the Chief runs on the cmux engine once lane E ports it; until then both
/// actions refuse with "Chief engine port pending" instead of running `cmux chief move` against the old agent service.
@MainActor
enum ChiefMoveHandlers {
    static let actionID: ActionID = "chief.moveTo"
    static let rollbackID: ActionID = "chief.moveRollback"

    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        for id in [actionID, rollbackID] {
            _ = registry.bind(id, unavailable: { pending }, run: { _ in throw ActionFailure(message: pending) })
        }
    }

    private static var pending: String {
        String(localized: "chiefMove.enginePending", defaultValue: "Chief engine port pending.", table: "Remote", bundle: .module.inAppLanguage)
    }
}
