import CmuxNextActions
import CmuxNextDesign
@testable import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing

/// A button that joins the browser toolbar's default list reaches people who stored their own list
/// before it existed. cmux#51248 (2026-11-25) moved the tab's browser profile out of the address bar
/// into a toolbar button pinned by default, but a `browser.toolbarButtons` stored earlier (any Show in
/// Toolbar pick writes the whole list; Lawrence's pinned DevTools in October) never named it, so the
/// profile button never showed for him (Lawrence 2026-12-06: "bring back browser profile button").
@MainActor @Suite(.serialized) struct BrowserToolbarJoinedDefaultsTests {
    let home = FileManager.default.temporaryDirectory.appending(path: "cn-toolbar-joined-\(UUID().uuidString)")
    var url: URL { home.appending(path: "cmux-next.json") }

    func controller(_ text: String, managed: ManagedPreferences = ManagedPreferences()) async throws -> SettingsController {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(managed), managedWatchFiles: [])
        await settings.reload()
        return settings
    }

    func marker() throws -> UserDefaults {
        let suite = "cn-toolbar-joined-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    func stored(_ settings: SettingsController) async throws -> [String]? {
        guard case .array(let items)? = try await settings.file.value(at: BrowserToolbarButtonsSetting.configPath) else { return nil }
        return items.compactMap(\.stringValue)
    }

    /// Lawrence's file: DevTools pinned before the profile button existed. After the launch pass the
    /// toolbar pins the profile button and keeps his DevTools, written in toolbar order like Show in Toolbar
    /// (the profile last since #77190), and the retired zoom id is not written back.
    @Test func aListStoredBeforeTheProfileButtonGainsIt() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = try await controller(#"{ "browser": { "toolbarButtons": ["media", "zoom", "downloads", "devTools"] } }"#)
        #expect(!BrowserToolbarButtonsSetting.current(settings).pinned.contains("profile"), "the stored list hides the profile button before the pass")

        await settings.runLaunchMigrations(marker: try marker())

        let pinned = BrowserToolbarButtonsSetting.current(settings).pinned
        #expect(pinned.contains("profile"), "the profile button is still unpinned: \(pinned)")
        #expect(pinned.contains("devTools"), "the person's own pin was lost: \(pinned)")
        let list = try await stored(settings)
        #expect(list == ["media", "downloads", "devTools", "profile"], "the list is not in toolbar order: \(String(describing: list))")
    }

    /// The pass runs once per button: a person who unpins the profile button afterwards keeps it unpinned.
    @Test func anUnpinAfterThePassStays() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = try await controller(#"{ "browser": { "toolbarButtons": ["devTools"] } }"#)
        let marker = try marker()
        #expect(try await settings.addJoinedBrowserToolbarDefaults(marker: marker) == ["profile"])
        let list = try await stored(settings)
        #expect(list == ["devTools", "profile"], "the list is not in toolbar order: \(String(describing: list))")

        try await settings.setSetting(at: BrowserToolbarButtonsSetting.configPath, to: .array([.string("devTools")]), by: .user)
        #expect(try await settings.addJoinedBrowserToolbarDefaults(marker: marker).isEmpty, "a second launch pinned it again")
        #expect(try await stored(settings) == ["devTools"])
    }

    /// A stored copy of the first default becomes today's default once the profile joins it: the key goes, so the
    /// list follows the default again (since #77190 the profile alone, the first default's buttons showing while
    /// they have something to show). No stored list or a managed one is left alone.
    @Test func aCopyOfTheFirstDefaultFollowsTheDefaultAgain() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = try await controller(#"{ "browser": { "toolbarButtons": ["media", "zoom", "downloads"] } }"#)
        #expect(try await settings.addJoinedBrowserToolbarDefaults(marker: try marker()) == ["profile"])
        #expect(try await stored(settings) == nil)
        #expect(BrowserToolbarButtonsSetting.current(settings).pinned == BrowserToolbarButtonsSetting.fallback)
    }

    @Test func noStoredListOrAManagedOneIsLeftAlone() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let plain = try await controller(#"{ "browser": {} }"#)
        #expect(try await plain.addJoinedBrowserToolbarDefaults(marker: try marker()).isEmpty)
        #expect(try await stored(plain) == nil)
        #expect(BrowserToolbarButtonsSetting.current(plain).pinned.contains("profile"))

        let managed = try await controller(#"{ "browser": { "toolbarButtons": ["devTools"] } }"#,
                                           managed: ManagedPreferences(forced: ["browser.toolbarButtons": .array([.string("media")])]))
        #expect(try await managed.addJoinedBrowserToolbarDefaults(marker: try marker()).isEmpty)
        #expect(try await stored(managed) == ["devTools"])
    }

    /// The class of bug: every button in today's default that was not in the first one is listed as joined, so a
    /// person's older list gains it. A button added to the default without a `joinedDefaults` entry fails here.
    @Test func everyButtonThatJoinedTheDefaultIsListed() {
        let joined = Set(BrowserToolbarButtonsSetting.fallback).subtracting(BrowserToolbarButtonsSetting.firstDefaults)
        let missing = joined.subtracting(BrowserToolbarButtonsSetting.joinedDefaults)
        #expect(missing.isEmpty, "add \(missing.sorted()) to BrowserToolbarButtonsSetting.joinedDefaults")
        #expect(BrowserToolbarButtonsSetting.joinedDefaults.allSatisfy(BrowserToolbarButtonsSetting.values.contains))
    }
}
