import CmuxNextActions
import CmuxNextDesign
@testable import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing

/// A key the person never changed follows its default, also after a release changes the default
/// (Leo 2026-11-08: "if I'm on the defaults and the defaults get changed, that should reflect into
/// stuff"), and a key they set stays: a write of the default stores nothing, and the one-time launch
/// pass drops copies of the current or a former default already stored.
@MainActor @Suite(.serialized) struct StoredDefaultsTests {
    let home = FileManager.default.temporaryDirectory.appending(path: "cn-stored-defaults-\(UUID().uuidString)")
    var url: URL { home.appending(path: "cmux-next.json") }

    func controller(_ text: String, managed: ManagedPreferences = ManagedPreferences(), sidebarLooks: URL? = SidebarLookPreset.bundledFolder) async throws -> SettingsController {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(managed), managedWatchFiles: [])
        settings.personGate.ask = { _ in true } // the person says yes to a protected setting
        settings.sidebarLooksFolder = sidebarLooks
        await settings.reload()
        return settings
    }

    func marker() throws -> UserDefaults {
        let suite = "cn-stored-defaults-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @Test(arguments: ["claude", "codex", "studio"])
    func automaticFollowsTheSidebarLookUntilItIsAnOverride(_ look: String) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let looks = home.appending(path: "sidebar-looks")
        try FileManager.default.createDirectory(at: looks, withIntermediateDirectories: true)
        try Data(#"{ "sidebar.groupHeader.background": "sections" }"#.utf8).write(to: looks.appending(path: "\(look).json"))
        let settings = try await controller(#"{ "sidebar": { "groupHeader": { "background": "folder" } } }"#, sidebarLooks: looks)
        let path = SidebarSectionsSetting.groupHeaderBackgroundPath
        let row = try #require(SettingsSchema.descriptor(for: path))

        try await settings.setSetting(row, to: .string("auto"), by: .user)
        #expect(try await settings.file.value(at: path) == nil)
        #expect(!settings.isCustomized(row))
        try await settings.setSetting(at: SidebarLookPreset.configPath, to: .string(look), by: .user)
        #expect(settings.snapshot.sidebarSections.groupHeaderBackground == .sections)

        try await settings.setSetting(row, to: .string("auto"), by: .user)
        #expect(settings.snapshot.sidebarSections.groupHeaderBackground == .auto)
        #expect(try await settings.file.value(at: path) == .string("auto"))
        #expect(settings.isCustomized(row))

        let report = try #require(try await settings.forgetStoredDefaults(marker: try marker()))
        #expect(report.kept[row.id] == .string("auto"))
        #expect(try await settings.file.value(at: path) == .string("auto"))

        try await settings.setSetting(row, to: nil, by: .user)
        #expect(try await settings.file.value(at: path) == nil)
        #expect(try await settings.file.value(at: SidebarLookPreset.configPath) == .string(look))
        #expect(settings.snapshot.sidebarSections.groupHeaderBackground == .sections)
        #expect(!settings.isCustomized(row))
    }

    @Test func launchKeepsAutomaticFromAnOlderSettingsFile() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = try await controller(#"{ "sidebar": { "groupHeader": { "background": "auto" } } }"#)
        let path = SidebarSectionsSetting.groupHeaderBackgroundPath
        let report = try #require(try await settings.forgetStoredDefaults(marker: try marker()))
        #expect(report.kept[path.joined(separator: ".")] == .string("auto"))
        #expect(try await settings.file.value(at: path) == .string("auto"))
    }

    @Test func writingTheDefaultStoresNothing() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = try await controller(#"{ "appearance": { "chromeStyle": "shell" } }"#)
        let style = try #require(SettingsSchema.descriptor(for: ChromeStyleSetting.configPath))

        try await settings.setSetting(style, to: .string(ChromeStyleSetting.fallback.rawValue), by: .user)
        #expect(try await settings.file.value(at: ChromeStyleSetting.configPath) == nil)
        #expect(try await settings.file.value(at: ["appearance"]) == nil, "the emptied object goes too")
        #expect(settings.snapshot.chromeStyle == ChromeStyleSetting.fallback)

        try await settings.setSetting(style, to: .string(ChromeStyle.shell.rawValue), by: .user)
        #expect(try await settings.file.value(at: ChromeStyleSetting.configPath) == .string("shell"))
    }

    /// MDM recommends another style, which fills the key when the file leaves it out, so only a
    /// stored default keeps the person's pick.
    @Test func aRecommendedValueKeepsAnExplicitDefault() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = try await controller("{}", managed: ManagedPreferences(recommended: ["appearance.chromeStyle": .string("shell")]))
        let style = try #require(SettingsSchema.descriptor(for: ChromeStyleSetting.configPath))

        try await settings.setSetting(style, to: .string(ChromeStyleSetting.fallback.rawValue), by: .user)
        #expect(try await settings.file.value(at: ChromeStyleSetting.configPath) == .string(ChromeStyleSetting.fallback.rawValue))
    }

    /// Writes `descriptor`'s default and returns what the file then holds at its path.
    func writingTheDefault(_ path: [String], in settings: SettingsController) async throws -> JSONValue? {
        let descriptor = try #require(SettingsSchema.descriptor(for: path))
        try await settings.setSetting(descriptor, to: descriptor.defaultValue, by: .user)
        return try await settings.file.value(at: path)
    }

    /// The team's default fills the key when the file leaves it out.
    @Test func aTeamDefaultKeepsAnExplicitDefault() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = try await controller("{}")
        settings.setTeamPolicy(TeamPolicyLayer(teamName: "Acme", defaults: ["appearance.chromeStyle": .string("shell")]))
        await settings.reload()
        #expect(try await writingTheDefault(ChromeStyleSetting.configPath, in: settings) == .string(ChromeStyleSetting.fallback.rawValue))
    }

    /// A team default under an older name (`EffectiveSettings.legacyKeys`) fills the new key too.
    @Test func aTeamDefaultUnderAnOlderNameKeepsAnExplicitDefault() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = try await controller("{}")
        let old = AgentPaneDisplaySettingsSchema.legacySessionInfoPlacementPath.joined(separator: ".")
        settings.setTeamPolicy(TeamPolicyLayer(teamName: "Acme", defaults: [old: .string("push")]))
        await settings.reload()
        let path = AgentPaneDisplaySettingsSchema.sessionInfoPlacementPath
        #expect(try await writingTheDefault(path, in: settings) == .string(AgentPaneDisplaySettingsSchema.sessionInfoPlacementDefault))
    }

    /// Another editor's settings fill the code editor's keys (`editor.importFrom`, "auto" by default):
    /// VS Code's `editor.wordWrap: "on"` applies unless cmux-next.json says otherwise.
    @Test func anImportedEditorValueKeepsAnExplicitDefault() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = try await controller(#"{ "editor": { "wordWrap": "on" } }"#)
        #expect(try await writingTheDefault(EditorSettingsSchema.wordWrapPath, in: settings) == .string(EditorSettingsSchema.wordWrapDefault))
    }

    /// With no editor import, the built-in per-language values still fill an unset key (Markdown
    /// wraps), so Word Wrap Off stays stored.
    @Test func aLanguageDefaultKeepsAnExplicitDefault() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = try await controller(#"{ "editor": { "importFrom": "none", "wordWrap": "on" } }"#)
        #expect(try await writingTheDefault(EditorSettingsSchema.wordWrapPath, in: settings) == .string(EditorSettingsSchema.wordWrapDefault))
    }

    /// `editor.autoClosingQuotes` follows `editor.autoClosingBrackets` when unset.
    @Test func aKeyThatFollowsAnotherKeepsAnExplicitDefault() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = try await controller(#"{ "editor": { "importFrom": "none", "autoClosingBrackets": false } }"#)
        #expect(try await writingTheDefault(EditorSettingsSchema.autoClosingQuotesPath, in: settings)
            == .bool(EditorSettingsSchema.autoClosingQuotesDefault))
    }

    /// An older file's `browser.openTerminalLinksInCmuxBrowser` fills `browser.openLinksInCmuxBrowser`.
    @Test func anOlderKeyInTheFileKeepsAnExplicitDefault() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = try await controller(#"{ "browser": { "openTerminalLinksInCmuxBrowser": false } }"#)
        #expect(try await writingTheDefault(LinkRouting.openPath, in: settings) == .bool(LinkRouting.openDefault))
    }

    /// With no older key and no lower layer, the browser key and the editor import's own selector
    /// follow their defaults like any other (#38167 F1, F2).
    @Test func withNothingBelowTheDefaultIsRemoved() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = try await controller("{}")
        #expect(try await writingTheDefault(LinkRouting.openPath, in: settings) == nil)
        #expect(try await writingTheDefault(EditorSettingsSchema.importFromPath, in: settings) == nil)
    }

    /// The Debug tunable `agent.harnessPlacement` fills `agentPane.display.harnessPlacement`.
    @Test func aDebugTunableKeepsAnExplicitDefault() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = try await controller("{}")
        #expect(try await writingTheDefault(AgentPaneDisplaySettingsSchema.harnessPlacementPath, in: settings)
            == .string(AgentPaneDisplaySettingsSchema.harnessPlacementDefault))
    }

    /// Every entry of `unsetIsNotDefaultKeys` names a schema key or a prefix of one.
    @Test func everyFallbackEntryNamesSchemaKeys() {
        for key in SettingsSchema.unsetIsNotDefaultKeys.keys {
            #expect(SettingsSchema.all.contains { key.hasSuffix(".") ? $0.id.hasPrefix(key) : $0.id == key }, "\(key)")
        }
    }

    /// The default changed from "flat-sidebar-line" (stored by an old pick of the row's default) to
    /// the current one: the stored copy goes and the key follows the new default; a copy of the
    /// current default goes too; the theme, the background and a value that was never a default stay.
    @Test func theLaunchPassDropsStoredDefaultsOnce() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let text = """
        {
          "appearance": { "chromeStyle": "flat-sidebar-line", "theme": "Catppuccin Mocha", "backgroundOpacity": 0.9 },
          "diff": { "layout": "auto" },
          "workspaces": { "newPlacement": "bottom" }
        }
        """
        let settings = try await controller(text)
        let marker = try marker()
        let former: [String: [JSONValue]] = ["appearance.chromeStyle": [.string("flat-sidebar-line")]]

        let report = try #require(try await settings.forgetStoredDefaults(marker: marker, formerDefaults: former))
        #expect(report.dropped == ["appearance.chromeStyle": .string("flat-sidebar-line"), "diff.layout": .string("auto")])
        #expect(report.kept["appearance.theme"] == .string("Catppuccin Mocha"))
        #expect(report.kept["workspaces.newPlacement"] == .string("bottom"))

        #expect(try await settings.file.value(at: ChromeStyleSetting.configPath) == nil)
        #expect(settings.snapshot.chromeStyle == ChromeStyleSetting.fallback, "the unset key follows the current default")
        #expect(try await settings.file.value(at: ["diff"]) == nil)
        #expect(try await settings.file.value(at: ["appearance", "theme"]) == .string("Catppuccin Mocha"))
        #expect(try await settings.file.value(at: ["appearance", "backgroundOpacity"]) == .number(0.9))
        #expect(try await settings.file.value(at: ["workspaces", "newPlacement"]) == .string("bottom"))

        // The record beside the file keeps the old text, so nothing is lost.
        let record = try JSONC.parse(String(contentsOf: home.appending(path: "cmux-next.json.defaults-forgotten.json"), encoding: .utf8))
        #expect(record.value(at: ["before"]) == .string(text))

        // Once: a later pick of the former default is the person's and stays.
        try await settings.file.set(.string("flat-sidebar-line"), at: ChromeStyleSetting.configPath)
        #expect(try await settings.forgetStoredDefaults(marker: marker, formerDefaults: former) == nil)
        #expect(try await settings.file.value(at: ChromeStyleSetting.configPath) == .string("flat-sidebar-line"))
    }

    /// The toggle `updates.automatic` replaced (Leo 2026-11-22: "maybe too many settings and nonsense that
    /// can be consolidated"); files written before still carry it, and it still answers for the choice.
    static let oldDownloadPath = ["updates", "downloadAutomatically"]

    /// cmux-next.json is one file for every build on the Mac (NIGHTLY, RC, each tagged DEV build), and
    /// each build has its own UserDefaults. The pass runs once per file: a build that launches later
    /// on the same file leaves the person's pick of a former default alone. It ran once per build, so
    /// every fresh DEV build dropped `updates.downloadAutomatically: true` (a former default) from the
    /// shared file and the running NIGHTLY's updater flipped from on to deferred two seconds after
    /// that build launched (NIGHTLY updater log, 2026-11-08T08:05:19.567Z DEV launch, 08:05:21.615Z
    /// "automatic downloads deferred (setting false ...)").
    /// `updates.downloadAutomatically` is on by default again, so a pick of on stores nothing; the
    /// test uses `updates.installOnQuit`, whose former default (on) still differs from its default.
    @Test func thePassRunsOncePerFileNotOncePerBuild() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let nightly = try await controller(#"{ "diff": { "layout": "auto" } }"#)
        #expect(try await nightly.forgetStoredDefaults(marker: try marker()) != nil)

        // The person turns Install Updates When Quitting on (it was the default once) after the pass.
        try await nightly.setSetting(at: UpdatesSettings.installOnQuitPath, to: .bool(true), by: .user)
        #expect(try await nightly.file.value(at: UpdatesSettings.installOnQuitPath) == .bool(true))

        // A DEV build launches on the same file with its own UserDefaults.
        let dev = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                     managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        dev.personGate.ask = { _ in true } // the person says yes to a protected setting
        await dev.reload()
        let devMarker = try marker()
        #expect(try await dev.forgetStoredDefaults(marker: devMarker) == nil)
        #expect(devMarker.bool(forKey: SettingsController.storedDefaultsForgottenKey), "the build records it too")
        #expect(try await dev.file.value(at: UpdatesSettings.installOnQuitPath) == .bool(true))
    }

    /// A pass that found nothing to drop still counts as run for the file.
    @Test func aPassThatDroppedNothingStillRunsOncePerFile() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = try await controller(#"{ "workspaces": { "newPlacement": "bottom" } }"#)
        let report = try #require(try await settings.forgetStoredDefaults(marker: try marker()))
        #expect(report.dropped.isEmpty)

        try await settings.file.set(.bool(true), at: UpdatesSettings.installOnQuitPath)
        #expect(try await settings.forgetStoredDefaults(marker: try marker()) == nil)
        #expect(try await settings.file.value(at: UpdatesSettings.installOnQuitPath) == .bool(true))
    }

    /// Automatic Updates was an opt-in from Leo 2026-10-27 to 2026-11-07, so a stored `true` was the
    /// person's pick (Lawrence 2026-11-08: "i keep enabling auto updates but it keeps getting toggled
    /// off"). It is on by default again (Leo 2026-11-07: "Yeah, let's do that, man"), so a stored
    /// `true` is a copy of the default and goes, Automatic Updates stays on, and a stored `false`
    /// (never a default since the flip) is the person's pick and stays.
    @Test func thePassKeepsAutomaticUpdatesOn() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let on = try await controller(#"{ "updates": { "downloadAutomatically": true } }"#)
        _ = try #require(try await on.forgetStoredDefaults(marker: try marker()))
        #expect(on.snapshot.updates.downloadAutomatically)
    }

    /// The other half: a person who turned Automatic Updates off keeps it off through the pass.
    @Test func thePassKeepsAutomaticUpdatesTurnedOff() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let off = try await controller(#"{ "updates": { "downloadAutomatically": false } }"#)
        let report = try #require(try await off.forgetStoredDefaults(marker: try marker()))
        #expect(report.dropped[Self.oldDownloadPath.joined(separator: ".")] == nil)
        #expect(try await off.file.value(at: Self.oldDownloadPath) == .bool(false))
        #expect(!off.snapshot.updates.downloadAutomatically)
        #expect(off.snapshot.updates.automatic == .notify, "the retired toggle's off reads as Notify Only")
    }

    /// Writes the record an earlier build's pass left beside the file, with `dropped`.
    func forgottenRecord(dropped: [String: JSONValue]) throws {
        let record: JSONValue = .object(["dropped": .object(dropped), "kept": .object([:]), "before": .string("")])
        try Data(record.prettyText().utf8).write(to: home.appending(path: "cmux-next.json.defaults-forgotten.json"))
    }

    /// A Mac whose earlier build's pass dropped Automatic Updates (`true`, then wrongly a former
    /// default) gets it back at the next launch: Leo 2026-11-09, "that update, it wasn't just the
    /// one-click automatic thing". A former default it dropped stays dropped.
    @Test func aLaunchPutsBackAutomaticUpdatesThePassDropped() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = try await controller(#"{ "workspaces": { "newPlacement": "bottom" } }"#)
        try forgottenRecord(dropped: ["updates.downloadAutomatically": .bool(true), "diff.layout": .string("unified")])

        await settings.runLaunchMigrations(marker: try marker())
        // On by default since Leo 2026-11-07, so the dropped `true` is the default: Automatic Updates
        // is on and the key stays unset, following the default.
        #expect(try await settings.file.value(at: Self.oldDownloadPath) == nil)
        #expect(settings.snapshot.updates.downloadAutomatically)
        #expect(try await settings.file.value(at: ["diff", "layout"]) == nil)
        #expect(try await settings.file.value(at: ["workspaces", "newPlacement"]) == .string("bottom"))
    }

    /// The put-back runs once per file, and a key set since the drop keeps its value.
    @Test func thePutBackRunsOnceAndKeepsALaterPick() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = try await controller(#"{ "updates": { "downloadAutomatically": false } }"#)
        try forgottenRecord(dropped: ["updates.downloadAutomatically": .bool(true)])

        #expect(try await settings.restoreWronglyForgottenDefaults() == [])
        #expect(try await settings.file.value(at: Self.oldDownloadPath) == .bool(false))

        try await settings.file.remove(Self.oldDownloadPath)
        #expect(try await settings.restoreWronglyForgottenDefaults() == nil, "once per file")
        #expect(try await settings.file.value(at: Self.oldDownloadPath) == nil)
    }

    /// With no record beside the file (the pass never dropped anything), nothing is put back.
    @Test func noRecordNoPutBack() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = try await controller("{}")
        #expect(try await settings.restoreWronglyForgottenDefaults() == nil)
        #expect(try await settings.file.value(at: Self.oldDownloadPath) == nil)
    }

    /// A null the first builds of this change stored for a default write goes once; a set value stays.
    @Test func strayNullsGoOnce() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let text = #"{ "appearance": { "chromeStyle": null }, "diff": { "layout": "split" }, "notifications": { "quietHours": null } }"#
        let settings = try await controller(text)
        let marker = try marker()

        #expect(try await settings.dropStrayNulls(marker: marker) == ["appearance.chromeStyle"])
        #expect(try await settings.file.value(at: ["appearance"]) == nil)
        #expect(try await settings.file.value(at: ["diff", "layout"]) == .string("split"))
        #expect(try await settings.file.value(at: ["notifications", "quietHours"]) == .null, "null is Off there, on purpose")
        try await settings.file.set(.null, at: ChromeStyleSetting.configPath)
        #expect(try await settings.dropStrayNulls(marker: marker).isEmpty)
    }

    /// The passes read the file, then write it a few awaits later; a value someone set in between
    /// stays (the removal rechecks each path against the file as it is at the write).
    @Test func aValueSetSinceTheReadStays() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data(#"{ "appearance": { "chromeStyle": "shell", "theme": "Nord" }, "diff": { "layout": null } }"#.utf8).write(to: url)
        let file = CmuxConfigFile(url: url, writer: TestSettingsWriter())

        let (removed, before) = try await file.removeUnchanged([
            (path: ["appearance", "chromeStyle"], value: .string(ChromeStyleSetting.fallback.rawValue)),
            (path: ["diff", "layout"], value: .null),
        ])
        #expect(removed == [["diff", "layout"]])
        #expect(before.contains("shell"))
        #expect(try await file.value(at: ChromeStyleSetting.configPath) == .string("shell"))
        #expect(try await file.value(at: ["diff"]) == nil, "the emptied object goes too")
        #expect(try await file.value(at: ["appearance", "theme"]) == .string("Nord"))
    }

    /// The record beside the file goes first: when it cannot be written, nothing is removed.
    @Test func aFailedRecordWriteLeavesTheFile() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let text = #"{ "diff": { "layout": "auto" } }"#
        let settings = try await controller(text)
        // A directory where the record goes, so its write fails.
        try FileManager.default.createDirectory(at: home.appending(path: "cmux-next.json.defaults-forgotten.json/x"),
                                                withIntermediateDirectories: true)

        await #expect(throws: (any Error).self) { try await settings.forgetStoredDefaults(marker: try marker(), formerDefaults: [:]) }
        #expect(try String(contentsOf: url, encoding: .utf8) == text)
    }

    /// Every former default names a schema key and differs from its current default.
    @Test func formerDefaultsNameSchemaKeys() {
        for (key, values) in SettingsSchema.formerDefaults {
            let descriptor = SettingsSchema.descriptor(for: CmuxConfigFile.keyPath(from: key))
            #expect(descriptor != nil, "\(key)")
            #expect(!values.contains { $0 == descriptor?.defaultValue }, "\(key)")
        }
    }
}
