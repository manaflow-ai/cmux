@testable import CmuxNextSettings
import CmuxNextActions
import CmuxNextDesign
import Foundation
import Testing

/// Reset All owns cleanup of keys that were removed from the active settings schema.
@MainActor @Suite(.serialized) struct ResetAllRetiredKeysTests {
    @Test func resetAllPrunesEveryRetiredKeyButKeepsUnknownKeys() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "cn-reset-retired-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let url = home.appending(path: "cmux-next.json")
        try Data(#"""
        {
          "appearance": { "tabBarBackground": true },
          "updates": { "quietHours": "night" },
          "tabs": {
            "newTabKind": "terminal",
            "hiddenButtons": ["splitDown"],
            "tabBar": { "terminal": false, "browser": true, "agent": false }
          },
          "custom": { "keep": true }
        }
        """#.utf8).write(to: url)

        let settings = SettingsController(
            writer: TestSettingsWriter(),
            registry: ActionRegistry(catalog: []),
            design: DesignSettings(),
            fileURL: url,
            managedReader: FixedManagedPreferenceReader(ManagedPreferences()),
            managedWatchFiles: []
        )
        settings.personGate.ask = { _ in true } // the person says yes to a protected setting
        await settings.reload()

        try await settings.resetAllSettings(by: .user)

        for key in SettingsSchema.retiredKeys.keys {
            #expect(try await settings.file.value(at: CmuxConfigFile.keyPath(from: key)) == nil, Comment(rawValue: key))
        }
        #expect(try await settings.file.value(at: ["custom", "keep"]) == .bool(true))
    }

    /// A renamed row's old key goes too, or it would apply again behind the reset
    /// (`agentPane.display.inspector.placement`, now `agentPane.display.sessionInfo.placement`).
    @Test func resetAllPrunesARenamedRowsOldKey() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "cn-reset-renamed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let url = home.appending(path: "cmux-next.json")
        try Data(#"{ "agentPane": { "display": { "inspector": { "placement": "push" } } } }"#.utf8).write(to: url)
        let settings = SettingsController(
            writer: TestSettingsWriter(),
            registry: ActionRegistry(catalog: []),
            design: DesignSettings(),
            fileURL: url,
            managedReader: FixedManagedPreferenceReader(ManagedPreferences()),
            managedWatchFiles: []
        )
        settings.personGate.ask = { _ in true } // the person says yes to a protected setting
        await settings.reload()

        try await settings.resetAllSettings(by: .user)

        #expect(try await settings.file.value(at: ["agentPane", "display", "inspector", "placement"]) == nil)
    }
}
