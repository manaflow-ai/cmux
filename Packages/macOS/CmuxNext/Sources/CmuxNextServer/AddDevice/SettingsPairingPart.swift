public import CmuxNextPages
public import CmuxNextSettings

/// Settings > Devices' pairing tickets (`cmux.settings.pairing.*`). The page reads them as the
/// `devices_pairing` host list.
@MainActor
public final class SettingsPairingPart: PageProvider {
    public static let newOp = "cmux.settings.pairing.new"
    public static let revokeOp = "cmux.settings.pairing.revoke"
    public static let refreshOp = "cmux.settings.pairing.refresh"
    public static let ops = [newOp, revokeOp, refreshOp]
    /// The page's gate: throws unless the call is the person's own click or key there, spent once.
    public typealias RequirePerson = @MainActor (PageCallContext) throws -> Void
    private let tickets: PairingTicketsModel
    private let requirePerson: RequirePerson

    public init(tickets: PairingTicketsModel, requirePerson: @escaping RequirePerson) {
        self.tickets = tickets
        self.requirePerson = requirePerson
    }

    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        switch op {
        case Self.newOp:
            // SECURITY: a ticket lets another computer in, so one click of the person's makes one ticket. The
            // answer has no ticket: the host copied the line itself.
            try requirePerson(context)
            return Self.answer(await tickets.make())
        case Self.revokeOp:
            guard let id = params["id"]?.stringValue, !id.isEmpty else { throw PageError.invalidParams("id is required") }
            return Self.answer(await tickets.revoke(id)) // It only narrows: any click may.
        case Self.refreshOp:
            await tickets.refresh()
            return .object([:])
        default:
            throw PageError.unknownOp(op)
        }
    }

    private static func answer(_ error: String?) -> JSONValue {
        error.map { ["error": .string($0)] } ?? .object([:])
    }
}
