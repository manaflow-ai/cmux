import CmuxNextActions
import CmuxNextDesign
@testable import CmuxNextSettings
import Foundation
import Testing

/// A Cloud start card's Use my GitHub login (``CloudNewWorkspaceSetting/turnOnUseMyGitHubLogin(_:)``): it writes the
/// opt-in to the person's own file and answers whether it counts, so a device policy that keeps it off still wins.
@MainActor @Suite(.serialized) struct CloudUseMyGitHubLoginTurnOnTests {
    static func settings(managed: ManagedPreferences = ManagedPreferences()) throws -> (SettingsController, URL) {
        let home = FileManager.default.temporaryDirectory.appending(path: "cn-use-my-github-login-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: home.appending(path: "cmux-next.json"))
        let settings = SettingsController(writer: TestSettingsWriter(), registry: .standard(), design: DesignSettings(),
                                          fileURL: home.appending(path: "cmux-next.json"),
                                          managedReader: FixedManagedPreferenceReader(managed), managedWatchFiles: [])
        return (settings, home)
    }

    @Test func turnsTheOptInOnInThePersonsFile() async throws {
        let (settings, home) = try Self.settings()
        defer { try? FileManager.default.removeItem(at: home) }
        await settings.reload()
        #expect(!CloudNewWorkspaceSetting.useMyGitHubLogin(settings))
        #expect(await CloudNewWorkspaceSetting.turnOnUseMyGitHubLogin(settings))
        #expect(CloudNewWorkspaceSetting.useMyGitHubLogin(settings))
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: home.appending(path: "cmux-next.json"))) as? [String: Any]
        #expect((saved?["cloud"] as? [String: Any])?["useMyGitHubLogin"] as? Bool == true)
    }

    @Test func aPolicyThatKeepsItOffAnswersFalse() async throws {
        let (settings, home) = try Self.settings(managed: ManagedPreferences(forced: ["cloud.useMyGitHubLogin": .bool(false)]))
        defer { try? FileManager.default.removeItem(at: home) }
        await settings.reload()
        #expect(!(await CloudNewWorkspaceSetting.turnOnUseMyGitHubLogin(settings)))
        #expect(!CloudNewWorkspaceSetting.useMyGitHubLogin(settings))
    }
}
