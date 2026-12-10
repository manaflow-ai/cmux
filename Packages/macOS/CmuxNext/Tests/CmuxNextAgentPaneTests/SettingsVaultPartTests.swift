import CmuxNextDaemon
import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Settings > Environment (RFD 0222): `cmux.settings.vault.state` reads at once; `cmux.settings.vault.run` writes a
/// secret only after the page's person check passes, and sends nothing when it refuses.
@MainActor
struct SettingsVaultPartTests {
    private struct Refused: Error {}
    private let context = PageCallContext(page: PageDescriptor.settings.id, userGesture: true)

    private func part(sent: @escaping @MainActor (String) -> Void, gate: @escaping SettingsVaultPart.RequirePerson) -> SettingsVaultPart {
        let vault = SettingsVault(available: { true }) { action, _ in
            sent(action)
            return CmuxNextDaemon.JSONValue.object(["entries": .array([]), "grants": .array([]), "ok": .bool(true)])
        }
        return SettingsVaultPart(vault: vault, requirePerson: gate)
    }

    @Test func stateReadsWithoutThePersonCheck() async throws {
        var sent: [String] = [], checked = 0
        let vault = part(sent: { sent.append($0) }, gate: { _ in checked += 1 })
        let state = try await vault.call(SettingsVaultPart.stateOp, params: .object([:]), context: context)
        #expect(state["available"] == .bool(true))
        #expect(sent == ["list", "grants"])
        #expect(checked == 0)
    }

    @Test func aWriteRefusedByThePersonCheckSendsNothing() async throws {
        var sent: [String] = []
        let vault = part(sent: { sent.append($0) }, gate: { _ in throw Refused() })
        let write: CmuxNextSettings.JSONValue = .object(["action": .string("set"), "params": .object(["name": .string("K")])])
        await #expect(throws: Refused.self) { try await vault.call(SettingsVaultPart.runOp, params: write, context: context) }
        #expect(sent.isEmpty)
    }

    @Test func aWriteThePersonMadeIsSentAndAnUnknownOpIsRefused() async throws {
        var sent: [String] = [], checked = 0
        let vault = part(sent: { sent.append($0) }, gate: { _ in checked += 1 })
        let write: CmuxNextSettings.JSONValue = .object(["action": .string("set"), "params": .object(["name": .string("K")])])
        _ = try await vault.call(SettingsVaultPart.runOp, params: write, context: context)
        #expect(checked == 1)
        #expect(sent == ["set"])
        await #expect(throws: PageError.self) { try await vault.call("cmux.settings.vault.other", params: .object([:]), context: context) }
    }
}
