@testable import CmuxNextAccounts
import CmuxNextPages
import Testing

extension SettingsModelsTests {
    @Test func cloudUseAlsoTogglesEligibleSubscriptionsAndRejectsMacLogins() async throws {
        let click = PageCallContext(userGesture: true)
        let daemon = Daemon()
        let models = make(daemon: daemon)
        models.apply(["connections": [
            ["id": "claude-token", "kind": "claude-token", "credential_instance": "tok-1", "key_revision": "tok-rev", "serves_cloud": true, "can_serve_cloud": true],
            ["id": "claude-login", "kind": "claude-login", "credential_instance": "cli-1", "key_revision": "cli-rev", "serves_cloud": false, "can_serve_cloud": false],
        ]])
        await #expect(throws: PageError.self) {
            try await models.run([
                "action": "setCloud", "id": "claude-login", "instance": "cli-1", "keyRevision": "cli-rev", "on": true,
            ], context: click)
        }
        _ = try await models.run([
            "action": "setCloud", "id": "claude-token", "instance": "tok-1", "keyRevision": "tok-rev", "on": false,
        ], context: click)
        #expect(daemon.calls.withLock { $0 }.first == Call(method: "_acpmux/account/set", params: [
            "id": "claude-token", "instance": "tok-1", "keyRevision": "tok-rev", "cloudUse": "false",
        ]))
    }
}
