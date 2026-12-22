import CmuxNextActions
import CmuxNextDesign
@testable import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing

/// An update from classic cmux lands terminal-first with classic's default keys (``ClassicUpgradeDefaults``), once,
/// and never over a value the person's `cmux.json` already holds.
@MainActor @Suite(.serialized) struct ClassicUpgradeDefaultsTests {
    func settings(_ json: String) async throws -> (SettingsController, URL) {
        let home = FileManager.default.temporaryDirectory.appending(path: "cn-classic-upgrade-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let url = home.appending(path: "cmux-next.json")
        try Data(json.utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: .standard(), design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        await settings.reload()
        return (settings, home)
    }

    func marker() throws -> (UserDefaults, String) {
        let name = "cn-classic-upgrade-\(UUID().uuidString)"
        return (try #require(UserDefaults(testSuiteName: name)), name)
    }

    func value(_ settings: SettingsController, _ id: String) async throws -> JSONValue? {
        try await settings.file.value(at: ["shortcuts", "bindings", id])
    }

    @Test func classicUpgradeLandsTerminalFirstThenClassicKeysAfterTheShortcutImport() async throws {
        let (settings, home) = try await settings("{}")
        defer { try? FileManager.default.removeItem(at: home) }
        let (marker, name) = try marker()
        defer { UserDefaults().removePersistentDomain(forName: name) }

        // Before classic's recorded shortcuts came over, only terminal-first: a recorded key must win.
        try await settings.applyClassicUpgradeDefaults(marker: marker)
        #expect(try await settings.file.value(at: NewTabTemplate.configPath) == .string("terminal"))
        #expect(settings.snapshot.newTabTemplate == .terminal)
        #expect(try await value(settings, "showNotifications") == nil)
        #expect(!marker.bool(forKey: ClassicUpgradeDefaults.appliedKey))

        marker.set(true, forKey: ClassicShortcutImport.importedKey)
        try await settings.applyClassicUpgradeDefaults(marker: marker)
        for row in ClassicUpgradeDefaults.keys {
            #expect(try await value(settings, row.actionID) == .string(row.key), "\(row.actionID) keeps classic's key")
        }
        // The NEXT action that held a classic key gives it up; one moved to its own classic key keeps that.
        #expect(try await value(settings, "home.openChiefDock") == .null)
        #expect(try await value(settings, "bookmark.toggleBar") == .null)
        #expect(try await value(settings, "newCloudWorkspace") == .string("cmd+y"))
        #expect(marker.bool(forKey: ClassicUpgradeDefaults.appliedKey))

        // The person picks the GUI style afterwards: a later launch leaves it.
        try await settings.file.set(.string("minimal"), at: NewTabTemplate.configPath)
        #expect(try await settings.applyClassicUpgradeDefaults(marker: marker).isEmpty)
        #expect(try await settings.file.value(at: NewTabTemplate.configPath) == .string("minimal"))
    }

    @Test func personsOwnValuesWinAndPairsStayTogether() async throws {
        // The person bound Jump to Last Prompt and gave Cmd-I to something else; Cloud Workspace too.
        let json = #"{ "tabs": { "newTabTemplate": "minimal" }, "shortcuts": { "bindings": { "jumpToLastPrompt": "cmd+ctrl+opt+y", "toggleSidebar": "cmd+i", "newCloudWorkspace": "cmd+ctrl+opt+n" } } }"#
        let (settings, home) = try await settings(json)
        defer { try? FileManager.default.removeItem(at: home) }
        let (marker, name) = try marker()
        defer { UserDefaults().removePersistentDomain(forName: name) }
        marker.set(true, forKey: ClassicShortcutImport.importedKey)

        try await settings.applyClassicUpgradeDefaults(marker: marker)
        #expect(try await settings.file.value(at: NewTabTemplate.configPath) == .string("minimal"))
        #expect(try await value(settings, "jumpToLastPrompt") == .string("cmd+ctrl+opt+y"))
        // Its pair stays: the bookmark bar keeps Cmd-Shift-B.
        #expect(try await value(settings, "bookmark.toggleBar") == nil)
        // Cmd-I is the person's: Notifications does not take it, and Chief's dock keeps its own.
        #expect(try await value(settings, "showNotifications") == nil)
        #expect(try await value(settings, "home.openChiefDock") == nil)
        // Cloud Workspace kept the person's key, so Cloud Machine cannot take Cmd-Shift-Y from its default.
        #expect(try await value(settings, "newCloudMachine") == nil)
        #expect(try await value(settings, "newCloudWorkspace") == .string("cmd+ctrl+opt+n"))
        // Rows with free keys still come over.
        #expect(try await value(settings, "splitBrowserRight") == .string("cmd+opt+d"))
    }
}

extension ClassicUpgradeDefaultsTests {
    /// Classic's shortcut import writes the recorder's object form, and classic's cmux.json brings flat
    /// `shortcuts.<id>` members: a key held in either form is the person's, never given to a second action.
    @Test func keysHeldInObjectOrFlatFormStayThePersons() async throws {
        let json = #"{ "shortcuts": { "toggleSidebar": "cmd+shift+a", "bindings": { "nextSurface": { "first": { "key": "i", "command": true } } } } }"#
        let (settings, home) = try await settings(json)
        defer { try? FileManager.default.removeItem(at: home) }
        let (marker, name) = try marker()
        defer { UserDefaults().removePersistentDomain(forName: name) }
        marker.set(true, forKey: ClassicShortcutImport.importedKey)

        try await settings.applyClassicUpgradeDefaults(marker: marker)
        #expect(try await value(settings, "showNotifications") == nil)
        #expect(try await value(settings, "home.openChiefDock") == nil)
        #expect(try await value(settings, "focusTextBoxInput") == nil)
        #expect(try await value(settings, "search.chats") == nil)
        #expect(try await value(settings, "jumpToLastPrompt") == .string("cmd+shift+b"))
    }
}
