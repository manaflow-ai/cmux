@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextActions
import CmuxNextDesign
import CmuxNextSettings
import Foundation
import Testing

/// The New Tab page chooses its style again (Leo 2026-10-13): a style picked on the page
/// (`newTab.setTemplate`) is saved as `tabs.newTabTemplate`, so every later New Tab shows it.
/// Terminal is not a style the page sets: New Tab never opens a terminal by itself.
@MainActor
struct NewTabStyleSwitchTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
    }

    private static func settings() async throws -> (SettingsController, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cnc-newtab-style-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "cmux.json")
        try Data(#"{"tabs":{"newTabTemplate":"terminal"}}"#.utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        await settings.reload()
        return (settings, directory)
    }

    private static func pick(_ model: AgentPaneModel, _ template: String) async -> [String: Any] {
        await model.respond(to: AgentPaneRequest(body: ["method": "newTab.setTemplate", "params": ["template": template]]))
    }

    @Test func aStylePickedOnThePageIsSavedForEveryNewTab() async throws {
        let (settings, directory) = try await Self.settings()
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AgentPaneModel(host: NoHost(), allowsTabConversion: true)
        // The app saves in a Task (NewTabPage.handler); the test keeps each one and awaits it, so
        // the snapshot is read after the write and its reload, not after a guessed number of yields
        // (the reload reads the file on a detached task, which yields on this actor do not wait for).
        var saves: [Task<Void, Never>] = []
        model.onEditNewTab = { edit in if case .template(let template) = edit { saves.append(Task { await settings.saveNewTabTemplate(template) }) } }

        let reply = await Self.pick(model, "classic")
        #expect(reply["ok"] as? Bool == true)
        #expect(saves.count == 1)
        for save in saves { await save.value }
        #expect(settings.snapshot.newTabTemplate == .classic)
        let saved = try String(contentsOf: directory.appending(path: "cmux.json"), encoding: .utf8)
        #expect(saved.contains("\"classic\""))

        // Terminal and unknown values are not page styles: the setting stays. A stale pick of a
        // retired page (Composer, Threads: templates a person builds now) is normalized to Minimal
        // before it reaches the saved config. Minimal is the default, so that write removes the key
        // (#38119): the snapshot reads unset, which shows Minimal.
        _ = await Self.pick(model, "terminal")
        _ = await Self.pick(model, "sparkles")
        _ = await Self.pick(model, "threads")
        _ = await Self.pick(model, "composer")
        #expect(saves.count == 5)
        for save in saves { await save.value }
        #expect(settings.snapshot.newTabTemplate == nil, "Minimal is the default: tabs.newTabTemplate leaves cmux.json")
        let migrated = try String(contentsOf: directory.appending(path: "cmux.json"), encoding: .utf8)
        let root = try #require(try JSONSerialization.jsonObject(with: Data(migrated.utf8)) as? [String: Any], "cmux.json does not parse")
        #expect((root["tabs"] as? [String: Any])?["newTabTemplate"] == nil, "\(migrated)")
        #expect(!migrated.contains("\"classic\""))
        #expect(!migrated.contains("\"threads\""))
        #expect(!migrated.contains("\"composer\""))
    }
}
