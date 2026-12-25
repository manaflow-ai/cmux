public import CmuxNextDaemon
public import CmuxNextPages
public import CmuxNextSettings
import Foundation
import CmuxNextCompat

/// Settings > Environment (RFD 0222 (c)1): the vault card's `cmux.settings.vault.state` and `cmux.settings.vault.run`,
/// over CmuxNextDaemon's ``SettingsVault``. A write carries a secret's value and the hosts it may reach, so it runs only
/// after `requirePerson`, the Settings page's own check that the call is the person's HID-backed click or key on that
/// page, spent once. Nothing a script drives the page with writes the vault.
@MainActor
public final class SettingsVaultPart: PageProvider {
    public static let stateOp = "cmux.settings.vault.state"
    public static let runOp = "cmux.settings.vault.run"
    /// The page's gate for a write: throws unless the call is the person's own gesture.
    public typealias RequirePerson = @MainActor (PageCallContext) throws -> Void
    private let vault: SettingsVault
    private let requirePerson: RequirePerson

    public init(vault: SettingsVault, requirePerson: @escaping RequirePerson) {
        self.vault = vault
        self.requirePerson = requirePerson
    }

    public func call(_ op: String, params: CmuxNextSettings.JSONValue, context: PageCallContext) async throws -> CmuxNextSettings.JSONValue {
        switch op {
        case Self.stateOp:
            return try CmuxNextSettings.JSONValue.parse(await vault.state())
        case Self.runOp:
            try requirePerson(context) // SECURITY: a secret's value and the hosts it may reach: the person's own click or key only.
            return try CmuxNextSettings.JSONValue.parse(await vault.run(SettingsVaultPartCodec.encode(params)))
        default:
            throw PageError.unknownOp(op)
        }
    }
}

private nonisolated enum SettingsVaultPartCodec {
    static func encode(_ params: CmuxNextSettings.JSONValue) throws -> Data {
        try JSONCoders.encode(params)
    }
}
