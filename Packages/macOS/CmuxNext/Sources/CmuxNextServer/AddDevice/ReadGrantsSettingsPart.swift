public import CmuxNextPages
public import CmuxNextSettings
import Foundation

/// Settings > Devices > Folder Access (Leo, 2026-12-13: "there should be a \"these are whitelisted
/// files/folders and you dont have to keep asking\""): the host list of standing read grants
/// (``ReadGrantAskModel/settingsJSON``) and its Remove (`cmux.settings.read_grants.revoke {id}`).
/// Remove only narrows (that machine asks again), so it needs no person gesture.
@MainActor
public final class ReadGrantsSettingsPart: PageProvider {
    public static let revokeOp = "cmux.settings.read_grants.revoke"
    weak var model: ReadGrantAskModel?

    public init(model: ReadGrantAskModel) {
        self.model = model
    }

    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        guard op == Self.revokeOp else { throw PageError.unknownOp(op) }
        guard let id = params["id"]?.stringValue, !id.isEmpty else { throw PageError.invalidParams("id") }
        guard let model else { throw PageError(code: "cmux.page.unavailable", message: "no read_grants") }
        return await model.revoke(id) ? .object([:]) : ["error": .string(ReadGrantAskStrings.revokeFailed)]
    }
}

extension ReadGrantAskModel {
    /// The host list Settings > Devices > Folder Access draws (`read_grants`): each grant's machine, its
    /// folder (with `~`; null for all reads) and whether it covers every read.
    public var settingsJSON: JSONValue {
        .array(grants.map { grant in
            .object(["id": .string(grant.id), "machine": .string(grant.who),
                     "folder": grant.all ? .null : .string((grant.folder as NSString).abbreviatingWithTildeInPath),
                     "all": .bool(grant.all)])
        })
    }
}
