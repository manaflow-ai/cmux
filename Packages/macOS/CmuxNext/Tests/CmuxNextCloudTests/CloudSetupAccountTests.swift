import CmuxNextCloud
import Foundation
import Testing

/// The composer's account card on Cloud names the connection a Cloud start runs on (the Settings > Cloud models
/// row, "Work token"), never this Mac's CLI login, which serves no Cloud chat (`serves_cloud` false).
@MainActor
@Suite
struct CloudSetupAccountTests {
    @Test func servedNamesTheConnectionACloudStartRunsOn() async throws {
        let login = try #require(CloudSetup.Connection(json: [
            "id": "claude-login", "kind": "claude-login", "label": "CLI login", "families": ["claude"], "serves_cloud": false,
        ]))
        let token = try #require(CloudSetup.Connection(json: [
            "id": "claude-token-1", "kind": "claude-token", "label": "Work token", "families": ["claude"], "serves_cloud": true,
        ]))
        let setup = CloudSetup(read: { .init(personal: [login, token], organization: []) })
        let state = await setup.served()
        #expect(state.accounts["claude"] == .init(id: "claude-token-1", label: "Work token", kind: "claude-token"))
        #expect(state.accounts["codex"] == nil)
        #expect(state.accountFields["claude"] as? [String: String] == ["id": "claude-token-1", "label": "Work token", "kind": "claude-token"])
    }

    @Test func aConnectionWithNoLabelIsNamedByItsID() async throws {
        let token = try #require(CloudSetup.Connection(json: [
            "id": "claude-token", "kind": "claude-token", "label": "", "families": ["claude"], "serves_cloud": true,
        ]))
        let state = await CloudSetup(read: { .init(personal: [token], organization: []) }).served()
        #expect(state.accounts["claude"]?.label == "claude-token")
    }

    @Test func onlyThisMacsLoginNamesNoCloudAccount() async throws {
        let login = try #require(CloudSetup.Connection(json: [
            "id": "claude-login", "kind": "claude-login", "label": "CLI login", "families": ["claude"], "serves_cloud": false,
        ]))
        let state = await CloudSetup(read: { .init(personal: [login], organization: []) }).served()
        #expect(state.accounts.isEmpty)
    }
}
