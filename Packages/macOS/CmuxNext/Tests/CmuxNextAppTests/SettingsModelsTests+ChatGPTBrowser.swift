@testable import CmuxNextAccounts
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextCloud
import CmuxNextPages
import CmuxNextSettings
import Foundation
import Observation
import os
import Testing

// Sign in with ChatGPT runs in the browser (`connectChatGPT`); the device code form is off.
extension SettingsModelsTests {
    /// Sign in with ChatGPT in the browser (the device code form is off): Cloud Models signing a
    /// disabled, signed-out plan in again turns it on before the attempt starts, as the device path did.
    @Test(arguments: [false, true])
    func aDisabledPlanTurnsOnDuringCloudBrowserSignIn(cloud: Bool) async throws {
        let daemon = Daemon()
        daemon.savedPlanEnabled.withLock { $0 = false }
        daemon.waits.withLock { $0 = ["done"] }
        let models = make(daemon: daemon)
        _ = await models.loadedState()
        _ = try await models.run(["action": "connectChatGPT", "id": "chatgpt-1", "servesCloud": .bool(cloud)], context: click)
        await models.chatgptTask?.value

        let methods = daemon.calls.withLock { $0.map(\.method) }
        let began = try #require(methods.firstIndex(of: AcpmuxHarnessMethod.chatgptBegin.rawValue))
        if cloud {
            let enabled = try #require(methods.firstIndex(of: AcpmuxHarnessMethod.accountSet.rawValue))
            #expect(enabled < began)
            #expect(daemon.calls.withLock { $0[enabled].params } == ["id": "chatgpt-1", "enabled": "true", "instance": "fixture-plan"])
        } else {
            #expect(!methods.contains(AcpmuxHarnessMethod.accountSet.rawValue))
        }
        #expect(daemon.calls.withLock { $0[began].params["id"] } == "chatgpt-1")
    }
}
