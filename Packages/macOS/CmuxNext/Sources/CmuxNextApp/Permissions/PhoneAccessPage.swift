import CmuxNextAgentPermissions
import CmuxNextPages
import CmuxNextSettings

/// Settings > Mobile's "Allow Everything Your iPhone Needs" (``AgentPermissionsService/phoneAccess``):
/// the host lists' `phone_access` and its one op, `cmux.settings.phone_access.grant {kind}`, which
/// only the person's own click on the bundled Settings page may run (it raises a macOS prompt or
/// opens System Settings).
@MainActor
final class PhoneAccessPageRoute: PageProvider {
    static let prefix = "cmux.settings.phone_access."
    static let grantOp = "cmux.settings.phone_access.grant"

    private let checklist: @MainActor () -> PermissionChecklist?

    init(checklist: @escaping @MainActor () -> PermissionChecklist?) {
        self.checklist = checklist
    }

    func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        guard op == Self.grantOp else { throw PageError.unknownOp(op) }
        guard context.page == PageDescriptor.settings.id, context.userGesture else {
            throw PageError(code: "cmux.settings.user_only", message: "only you can allow access on this Mac")
        }
        guard let name = params["kind"]?.stringValue, let kind = PermissionKind(rawValue: name),
              let checklist = checklist(), checklist.kinds.contains(kind) else {
            throw PageError.invalidParams("kind must be one of the listed grants")
        }
        await checklist.grant(kind)
        return .object([:])
    }

    /// The card's rows, host-localized; reading it starts the list's grant reads (no prompt).
    static func json(_ checklist: PermissionChecklist) -> JSONValue {
        checklist.start()
        return [
            "title": .string(checklist.title),
            "help": .string(checklist.help),
            "rows": .array(checklist.rows.map { row -> JSONValue in
                [
                    "kind": .string(row.kind.rawValue),
                    "title": .string(row.title),
                    "detail": .string(row.detail),
                    "status": .string(row.status.rawValue),
                    "status_text": .string(row.statusText),
                    "action": row.action.map { JSONValue.string($0.rawValue) } ?? .null,
                    "action_title": row.actionTitle.map(JSONValue.string) ?? .null,
                ]
            }),
        ]
    }
}
