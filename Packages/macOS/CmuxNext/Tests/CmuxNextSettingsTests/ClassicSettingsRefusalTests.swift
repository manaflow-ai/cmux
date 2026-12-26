import CmuxNextActions
import CmuxNextDesign
@testable import CmuxNextSettings
import Foundation
import Testing

/// The settings file's owner takes each setting by its own key and refuses a whole object around settings, a value a
/// setting does not take, and a managed key. Classic's import sends what the owner takes, and one refused value costs
/// only itself (`ClassicMigrationTests` runs the same against the real daemon).
extension ClassicImportRecordTests {
    /// Settings NEXT reads under the same key and under another, a key only classic knows, and a value NEXT refuses
    /// (`terminal.fontSize`).
    static func realistic() throws -> Data {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { root.deleteLastPathComponent() }
        return try Data(contentsOf: root.appending(path: "tests/fixtures/classic-to-next/settings.json"))
    }

    static let landed: [([String], JSONValue)] = [
        (["layout", "paneBorderColor"], .string("#112233")),
        (["onlyClassic", "mode"], .string("fast")),
        (["app", "language"], .string("ja")),
        (["app", "globalFontMagnification"], .number(120)),
        (["workspaces", "newPlacement"], .string("bottom")),
        (["sidebar", "workspaceRow", "directory"], .bool(false)),
        (["sidebar", "workspaceRow", "progress"], .bool(false)),
        (["sessions", "resumeAgents"], .bool(false)),
        (["notifications", "dockBadge"], .bool(false)),
        (["notifications", "attention", "flash"], .bool(false)),
        (["shortcuts", "showModifierHoldHints"], .bool(false)),
        (["shortcuts", "bindings", "splitBrowserRight"], .string("cmd+opt+d")),
        (["ui", "calm"], .string("still")),
        (["ui", "newWorkspace", "icon"], .string("plus")),
    ]

    @Test func eachClassicSettingComesOverByItsOwnKey() async throws {
        let mac = try Mac()
        try Self.realistic().write(to: mac.classic)
        let (nightly, rc) = (try mac.channel(), try mac.channel())
        let settings = await mac.launch()
        try await settings.importClassicConfig(marker: nightly, classicURL: mac.classic, preserveNextSidebarRowDefaults: true)
        for (path, value) in Self.landed {
            #expect(try await settings.file.value(at: path) == value, "\(path.joined(separator: "."))")
        }
        #expect(try await settings.file.value(at: ["terminal", "fontSize"]) == nil, "a value NEXT refuses was written")
        #expect(nightly.bool(forKey: SettingsController.classicConfigImportedKey))

        // What the person removes stays removed for the next channel.
        for path in [["app", "language"], ["ui", "calm"], ["onlyClassic", "mode"]] { try await settings.file.remove(path) }
        try await settings.importClassicConfig(marker: rc, channels: [nightly], classicURL: mac.classic)
        for path in [["app", "language"], ["ui", "calm"], ["onlyClassic", "mode"]] {
            #expect(try await settings.file.value(at: path) == nil, "\(path.joined(separator: ".")) came back")
        }
    }

    /// A setting whose value is an object is one value: classic's comes over whole, and one NEXT has stays as it is.
    @Test(arguments: [true, false]) func aSettingThatIsAnObjectIsNeverSplit(nextHasOne: Bool) async throws {
        let mac = try Mac()
        try Data(#"{ "palette": { "aliases": { "gs": "git.status" } }, "app": { "language": "ja" } }"#.utf8).write(to: mac.classic)
        let own: JSONValue = ["np": "newTab"]
        if nextHasOne { try Data(#"{ "palette": { "aliases": { "np": "newTab" } } }"#.utf8).write(to: mac.home.appending(path: "cmux-next.json")) }
        let settings = await mac.launch()
        try await settings.importClassicConfig(marker: try mac.channel(), classicURL: mac.classic)
        #expect(try await settings.file.value(at: ["palette", "aliases"]) == (nextHasOne ? own : ["gs": "git.status"]))
        #expect(try await settings.file.value(at: ["app", "language"]) == .string("ja"))
    }

    /// A key an organization manages is refused, also where the key migration moves a classic one there; every other
    /// setting, shortcut, preference and upgrade default comes over.
    @Test func aManagedKeyCostsOnlyItself() async throws {
        let mac = try Mac()
        try Self.realistic().write(to: mac.classic)
        let (classic, nightly) = (try mac.classicPreferences(), try mac.channel())
        classic.set(true, forKey: "sidebarShowLog")
        let managed: [String: JSONValue] = ["app.language": "en", "workspaces.newPlacement": "top", "sidebar.workspaceRow.log": .bool(false), "tabs.newTabTemplate": "minimal"]
        let settings = SettingsController(writer: TestSettingsWriter(), registry: .standard(), design: DesignSettings(), fileURL: mac.home.appending(path: "cmux-next.json"),
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences(forced: managed)), managedWatchFiles: [])
        await settings.reload()
        #expect(settings.managedKeys["app.language"] != nil && settings.managedKeys["workspaces.newPlacement"] != nil, "fixture: \(settings.managedKeys.keys)")
        try await importAll(settings, mac: mac, channel: nightly, others: [classic])
        let refused = [["app", "language"], ["workspaces", "newPlacement"]]
        for path in refused { #expect(try await settings.file.value(at: path) == nil, "\(path)") }
        for (path, value) in Self.landed where !refused.contains(path) {
            #expect(try await settings.file.value(at: path) == value, "\(path.joined(separator: "."))")
        }
        #expect(try await settings.file.value(at: Self.toggle) != nil)
        #expect(nightly.bool(forKey: SettingsController.classicConfigImportedKey) && nightly.stringArray(forKey: ClassicPreferenceImport.importedKey) != nil)
    }
}
