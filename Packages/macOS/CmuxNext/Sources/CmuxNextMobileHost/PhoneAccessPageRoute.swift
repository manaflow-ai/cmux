public import CmuxNextPages
public import CmuxNextSettings

/// Settings > Mobile's "Allow Everything Your iPhone Needs": the host lists' `phone_access` card
/// (``json(_:)``) and its one op, `cmux.settings.phone_access.grant {kind}`, which
/// only the person's own click on the bundled Settings page may run (it raises a macOS prompt or
/// opens System Settings). The App passes the Files & Folders checklist's grant.
@MainActor
public final class PhoneAccessPageRoute: PageProvider {
    public static let prefix = "cmux.settings.phone_access."
    static let grantOp = "cmux.settings.phone_access.grant"

    /// Runs the grant for the kind named by its wire name; false when the list holds no such kind.
    private let grant: @MainActor (String) async -> Bool

    public init(grant: @escaping @MainActor (String) async -> Bool) {
        self.grant = grant
    }

    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        guard op == Self.grantOp else { throw PageError.unknownOp(op) }
        guard context.page == PageDescriptor.settings.id, context.userGesture else {
            throw PageError(code: "cmux.settings.user_only", message: "only you can allow access on this Mac")
        }
        guard let name = params["kind"]?.stringValue, await grant(name) else {
            throw PageError.invalidParams("kind must be one of the listed grants")
        }
        return .object([:])
    }

    /// The card's JSON from its host-localized title, help and rows (each row's fields by wire
    /// name; nil is null), as `PermissionChecklist.pageCard()` gives them.
    public static func json(_ card: (title: String, help: String, rows: [[String: String?]])) -> JSONValue {
        [
            "title": .string(card.title),
            "help": .string(card.help),
            "rows": .array(card.rows.map { row in JSONValue.object(row.mapValues { $0.map(JSONValue.string) ?? .null }) }),
        ]
    }
}
