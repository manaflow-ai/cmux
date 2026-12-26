import CmuxNextActions
import CmuxNextCompat
import CmuxNextDesign
@testable import CmuxNextSettings
import Foundation
import Testing

/// The update from classic cmux (hq#1870 parity audit, cx-iy8b7): next adopts
/// the classic `cmux.json` after explicit import consent, and its migration moves
/// every classic setting next reads under another key, so the person's
/// settings come over. A next key already set wins; a classic value next
/// can't express stays where it was.
@MainActor @Suite(.serialized) struct ClassicSettingsUpgradeTests {
    static let classic = """
    {
      "paneBorderColor": "#112233",
      "activePaneBorderColor": "#445566",
      "app": {
        "globalFontMagnification": 120,
        "newWorkspacePlacement": "end",
        "equalizeSplitsOnCreate": true,
        "minimalMode": false,
        "focusHistoryIncludesPanesAndTabs": true
      },
      "notifications": {
        "paneFlashColor": "#778899",
        "paneFlash": false,
        "paneFlashOnTyping": false,
        "unreadPaneRing": true,
        "suppressWhenAppFocused": true
      },
      "diffViewer": { "defaultLayout": "unified" },
      "diff": { "layout": "split" },
      "browser": {
        "showSearchSuggestions": false,
        "defaultSearchEngine": "kagi",
        "discardHiddenWebViews": false
      },
      "sidebar": {
        "showPorts": true,
        "showLog": false,
        "showProgress": false,
        "showPullRequests": true,
        "showBranchDirectory": true,
        "showAgentActivity": false
      }
    }
    """

    static let expected: [([String], JSONValue)] = [
        (["layout", "paneBorderColor"], .string("#112233")),
        (["focusRing", "color"], .string("#445566")),
        (["notifications", "attention", "color"], .string("#778899")),
        (["notifications", "attention", "flash"], .bool(false)),
        (["notifications", "attention", "flashOnTyping"], .bool(false)),
        (["workspaces", "newPlacement"], .string("bottom")),
        (["layout", "splitSizing"], .string("even")),
        (["navigation", "history", "scope"], .string("everything")),
        (["notifications", "desktop"], .string("whenInactive")),
        (["diff", "layout"], .string("split")),
        (["browser", "omnibar", "remoteSuggestions"], .bool(false)),
        (["browser", "searchEngine"], .string("kagi")),
        (["browser", "hibernation"], .string("off")),
        (["sidebar", "workspaceRow", "ports"], .bool(true)),
        (["sidebar", "workspaceRow", "log"], .bool(false)),
        (["sidebar", "workspaceRow", "progress"], .bool(false)),
        (["sidebar", "workspaceRow", "pullRequest"], .bool(true)),
        (["sidebar", "workspaceRow", "directory"], .bool(true)),
        (["sidebar", "workspaceRow", "working"], .bool(false)),
    ]

    @Test func classicSettingsComeOverOnTheUpdate() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "cn-classic-settings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let config = home.appending(path: ".config/cmux")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try Data(Self.classic.utf8).write(to: config.appending(path: "cmux.json"))

        // NEXT starts empty. The confirmed import merges Classic, then migration runs on NEXT.
        let url = try CmuxConfigFile.prepareDefaultURL(home: home, environment: [:])
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()),
                                          managedWatchFiles: [])
        let suite = "cn-classic-config-\(UUID().uuidString)"
        let marker = try #require(UserDefaults(testSuiteName: suite))
        defer { marker.removePersistentDomain(forName: suite) }
        try await settings.importClassicConfig(marker: marker, classicURL: config.appending(path: "cmux.json"))
        await settings.reload()
        try await settings.migrateClassicSettings()

        for (path, value) in Self.expected {
            #expect(try await settings.file.value(at: path) == value, "\(path.joined(separator: "."))")
        }
        // Every 2.0 window has the minimal titlebar: classic's minimal mode is not carried (#86305).
        #expect(try await settings.file.value(at: ["window", "titlebar"]) == nil)
        // Moved keys are gone; the unread ring is not carried, so it stays.
        #expect(try await settings.file.value(at: ["app", "newWorkspacePlacement"]) == nil)
        #expect(try await settings.file.value(at: ["app", "globalFontMagnification"]) == .number(120))
        #expect(try await settings.file.value(at: ["diffViewer", "defaultLayout"]) == nil)
        #expect(try await settings.file.value(at: ["notifications", "unreadPaneRing"]) == .bool(true))
        #expect(try await settings.file.value(at: ["notifications", "attention", "style"]) == nil)
    }

    /// Classic values next would only approximate stay in classic's key
    /// rather than change what the person gets.
    @Test func approximateClassicValuesStay() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "cn-classic-settings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let config = home.appending(path: ".config/cmux")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try Data("""
        {
          "app": { "globalFontMagnification": 200 },
          "browser": { "defaultSearchEngine": "custom", "customSearchEngineURLTemplate": "https://search.example/?q={query}" },
          "notifications": { "unreadPaneRing": false },
          "sidebar": { "showBranchDirectory": true }
        }
        """.utf8).write(to: config.appending(path: "cmux.json"))

        let url = try CmuxConfigFile.prepareDefaultURL(home: home, environment: [:])
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()),
                                          managedWatchFiles: [])
        let suite = "cn-classic-config-\(UUID().uuidString)"
        let marker = try #require(UserDefaults(testSuiteName: suite))
        defer { marker.removePersistentDomain(forName: suite) }
        try await settings.importClassicConfig(marker: marker, classicURL: config.appending(path: "cmux.json"))
        await settings.reload()
        try await settings.migrateClassicSettings()

        // Classic magnified terminals too; next's UI scale is chrome only.
        #expect(try await settings.file.value(at: ["app", "uiScale"]) == nil)
        #expect(try await settings.file.value(at: ["app", "globalFontMagnification"]) == .number(200))
        // A custom engine comes over with its template, `{query}` spelled `%s`.
        #expect(try await settings.file.value(at: ["browser", "searchEngine"]) == .string("custom"))
        #expect(try await settings.file.value(at: ["browser", "customSearchEngine", "search"]) == .string("https://search.example/?q=%s"))
        #expect(try await settings.file.value(at: ["browser", "defaultSearchEngine"]) == nil)
        // The unread ring is left to next's default.
        #expect(try await settings.file.value(at: ["notifications", "attention", "persist"]) == nil)
        #expect(try await settings.file.value(at: ["notifications", "unreadPaneRing"]) == .bool(false))
        #expect(try await settings.file.value(at: ["notifications", "attention", "style"]) == nil)
        // "Show Branch + Directory" is two rows in next.
        #expect(try await settings.file.value(at: ["sidebar", "workspaceRow", "branch"]) == .bool(true))
        #expect(try await settings.file.value(at: ["sidebar", "workspaceRow", "directory"]) == .bool(true))
    }

    /// The update keeps NEXT's minimal sidebar rows: a detail Classic had on (folder, branch, pull request, ports) is
    /// not carried over, one it had off is, and a value already in NEXT's file stays. Everything else comes over.
    @Test(arguments: [#"{}"#, #"{"sidebar":{"workspaceRow":{"ports":true}}}"#])
    func theUpdateLeavesRowDetailsOffButKeepsWhatClassicTurnedOff(next: String) async throws {
        for on in [true, false] {
            let home = FileManager.default.temporaryDirectory.appending(path: "cn-classic-settings-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: home) }
            let url = try CmuxConfigFile.prepareDefaultURL(home: home, environment: [:])
            try Data(next.utf8).write(to: url)
            let classic = home.appending(path: "classic.json")
            try Data("""
            {"sidebar": {"showBranchDirectory": \(on), "showPullRequests": \(on), "showPorts": \(on), "showLog": true}}
            """.utf8).write(to: classic)
            let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                              managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
            let suite = "cn-classic-config-\(UUID().uuidString)"
            let marker = try #require(UserDefaults(testSuiteName: suite))
            defer { marker.removePersistentDomain(forName: suite) }
            try await settings.importClassicConfig(marker: marker, classicURL: classic, preserveNextSidebarRowDefaults: true)
            await settings.reload()
            try await settings.migrateClassicSettings()
            let carried: JSONValue? = on ? nil : .bool(false)
            for detail in ["directory", "branch", "pullRequest"] {
                #expect(try await settings.file.value(at: ["sidebar", "workspaceRow", detail]) == carried, "\(detail), Classic \(on)")
            }
            #expect(try await settings.file.value(at: ["sidebar", "workspaceRow", "ports"]) == (next == "{}" ? carried : .bool(true)))
            #expect(try await settings.file.value(at: ["sidebar", "workspaceRow", "log"]) == .bool(true))
        }
    }

    /// A dotfiles setup: classic's `cmux.json` is a symlink into a dotfiles
    /// repo. Next starts from a copy of its text, and its own settings
    /// migration (which moves keys) never writes classic's file, so classic
    /// after a downgrade, and the repo, keep every setting.
    @Test func aSymlinkedClassicFileIsCopiedAndNeverWritten() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "cn-classic-settings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let config = home.appending(path: ".config/cmux")
        let dotfiles = home.appending(path: "dotfiles")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: true)
        let original = Data(Self.classic.utf8)
        try original.write(to: dotfiles.appending(path: "cmux.json"))
        try FileManager.default.createSymbolicLink(at: config.appending(path: "cmux.json"), withDestinationURL: dotfiles.appending(path: "cmux.json"))
        let url = try CmuxConfigFile.prepareDefaultURL(home: home, environment: [:])
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()),
                                          managedWatchFiles: [])
        let suite = "cn-classic-config-\(UUID().uuidString)"
        let marker = try #require(UserDefaults(testSuiteName: suite))
        defer { marker.removePersistentDomain(forName: suite) }
        try await settings.importClassicConfig(marker: marker, classicURL: config.appending(path: "cmux.json"))
        await settings.reload()
        try await settings.migrateClassicSettings()
        // Next has the settings, in its own regular file.
        #expect(try await settings.file.value(at: ["workspaces", "newPlacement"]) == .string("bottom"))
        let next = try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
        #expect(next == .typeRegular)
        // Classic's file, through its link, is byte for byte what it was.
        #expect(try Data(contentsOf: dotfiles.appending(path: "cmux.json")) == original)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: config.appending(path: "cmux.json").path)
            == dotfiles.appending(path: "cmux.json").path)
    }

    @Test func importUsesBuildClassicDirectoryAndPreservesNextValues() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "cn-classic-settings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let classicRoot = home.appending(path: "classic-import")
        let classic = classicRoot.appending(path: ".config/cmux/cmux.json")
        try FileManager.default.createDirectory(at: classic.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"profile":"classic","nested":{"classic":true}}"#.utf8).write(to: classic)
        let next = home.appending(path: "next/config/cmux-next.json")
        try FileManager.default.createDirectory(at: next.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"profile":"next","nested":{"next":true}}"#.utf8).write(to: next)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: next,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()),
                                          managedWatchFiles: [])
        let suite = "cn-classic-config-\(UUID().uuidString)"
        let marker = try #require(UserDefaults(testSuiteName: suite))
        defer { marker.removePersistentDomain(forName: suite) }
        let environment = [BuildStatePaths.classicImportDirectoryKey: classicRoot.path]

        #expect(CmuxConfigFile.classicURL(home: home, environment: environment) == classic)
        try await settings.importClassicConfig(marker: marker, environment: environment)
        #expect(try await settings.file.value(at: ["profile"]) == .string("next"))
        #expect(try await settings.file.value(at: ["nested", "next"]) == .bool(true))
        #expect(try await settings.file.value(at: ["nested", "classic"]) == .bool(true))
    }

    @Test func importsTheHarnessSnapshotWithOrWithoutClassicSettings() async throws {
        for hasClassicFile in [false, true] {
            let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: home) }
            let next = try CmuxConfigFile.prepareDefaultURL(home: home, environment: [:])
            let dir = next.deletingLastPathComponent()
            let classic = dir.appending(path: "cmux.json")
            if hasClassicFile {
                try Data(#"{"agents":{"harnesses":{"fromXDG":{"icon":"classic.svg"}}}}"#.utf8).write(to: classic)
            }
            let snapshot = dir.appending(path: "classic-harnesses/profiles.json")
            try FileManager.default.createDirectory(at: snapshot.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(#"{"fromXDG":{"icon":"owned.svg"},"mine":{"command":"old"}}"#.utf8).write(to: snapshot)
            try Data(#"{"agents":{"harnesses":{"mine":{"command":"next"}}}}"#.utf8).write(to: next)
            let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []),
                                              design: DesignSettings(), fileURL: next,
                                              managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
            let suite = "cn-classic-profiles-\(UUID().uuidString)"
            let marker = try #require(UserDefaults(testSuiteName: suite))
            defer { marker.removePersistentDomain(forName: suite) }
            try await settings.importClassicConfig(marker: marker, classicURL: classic)
            #expect(try await settings.file.value(at: ["agents", "harnesses", "fromXDG", "icon"]) == .string("owned.svg"))
            #expect(try await settings.file.value(at: ["agents", "harnesses", "mine", "command"]) == .string("next"))
        }
    }

    @Test func importMarkerMakesTheConfirmedReadIdempotent() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "cn-classic-settings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let config = home.appending(path: ".config/cmux")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        let classic = config.appending(path: "cmux.json")
        try Data(#"{"first":true}"#.utf8).write(to: classic)
        let next = try CmuxConfigFile.prepareDefaultURL(home: home, environment: [:])
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: next,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()),
                                          managedWatchFiles: [])
        let suite = "cn-classic-config-\(UUID().uuidString)"
        let marker = try #require(UserDefaults(testSuiteName: suite))
        defer { marker.removePersistentDomain(forName: suite) }
        try await settings.importClassicConfig(marker: marker, classicURL: classic)
        try Data(#"{"first":false,"second":true}"#.utf8).write(to: classic)
        try await settings.importClassicConfig(marker: marker, classicURL: classic)
        #expect(try await settings.file.value(at: ["first"]) == .bool(true))
        #expect(try await settings.file.value(at: ["second"]) == nil)
    }
}
