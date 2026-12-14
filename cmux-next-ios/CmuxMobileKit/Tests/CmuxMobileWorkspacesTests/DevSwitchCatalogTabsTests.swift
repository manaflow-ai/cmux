#if os(iOS)
import CmuxMobileDesign
import Foundation
import CmuxMobileModel
import CmuxMobileWorkspaces
import CmuxTabsKit
import Testing

/// The `tabs.history` switch's catalog entry and CmuxTabsKit's reader agree: the same key, every
/// style listed once, and the catalog's default is what ships.
@Suite struct DevSwitchCatalogTabsTests {
    @Test func tabHistoryCatalogMatchesTabsKit() throws {
        let entry = try #require(DevSwitches.named("tabs.history"))
        #expect(entry.key == TabsKitHistoryStyle.defaultsKey)
        #expect(Set(entry.options.map(\.value)) == Set(TabsKitHistoryStyle.allCases.map(\.rawValue)))
        #expect(entry.options.count == TabsKitHistoryStyle.allCases.count)
        #expect(entry.defaultValue == TabsKitHistoryStyle.shipped.rawValue)
        for style in TabsKitHistoryStyle.allCases { #expect(entry.label(of: style.rawValue) == style.title) }
    }

    /// `tabs.quickSlide`: the catalog lists every prototype WorkspaceScreen accepts, with
    /// CmuxTabsKit's labels, and its default is the one WorkspaceScreen uses.
    @Test func quickSlideCatalogMatchesTabsKit() throws {
        let entry = try #require(DevSwitches.named("tabs.quickSlide"))
        #expect(entry.key == CmuxMobilePreferences.Key.quickSlide)
        #expect(Set(entry.options.map(\.value)) == Set(TabsKitQuickSlide.allCases.map(\.rawValue)))
        #expect(entry.options.count == TabsKitQuickSlide.allCases.count)
        #expect(entry.defaultValue == CmuxMobilePreferences.defaultQuickSlide)
        for mode in TabsKitQuickSlide.allCases { #expect(entry.label(of: mode.rawValue) == mode.label) }
    }

    /// I42: every build starts on the dock, Release (cmux INTERNAL, the App Store) included: those
    /// builds have no Developer page, so a Release-only `off` left INTERNAL without the slide. This
    /// test runs DEBUG, so it also reads the source: one unconditional declaration, no `#else`.
    @Test func quickSlideStartsOnTheDockInEveryBuild() throws {
        #expect(CmuxMobilePreferences.defaultQuickSlide == TabsKitQuickSlide.dock.rawValue)
        let file = URL(fileURLWithPath: CheckoutPath.of(#filePath))
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CmuxMobileDesign/CmuxMobilePreferences.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        let declarations = source.components(separatedBy: "\n").filter { $0.contains("static let defaultQuickSlide =") }
        #expect(declarations.count == 1, "defaultQuickSlide has one value in every build configuration: \(declarations)")
    }

    /// `tabs.quickSlideLanding`: the catalog lists every landing CmuxTabsKit has, with its labels,
    /// and its default is the one WorkspaceScreen starts with.
    @Test func quickSlideLandingCatalogMatchesTabsKit() throws {
        let entry = try #require(DevSwitches.named("tabs.quickSlideLanding"))
        #expect(entry.key == CmuxMobilePreferences.Key.quickSlideLanding)
        #expect(Set(entry.options.map(\.value)) == Set(TabsKitQuickSlideLanding.allCases.map(\.rawValue)))
        #expect(entry.options.count == TabsKitQuickSlideLanding.allCases.count)
        #expect(entry.defaultValue == CmuxMobilePreferences.defaultQuickSlideLanding)
        #expect(TabsKitQuickSlideLanding(rawValue: entry.defaultValue) != nil)
        for mode in TabsKitQuickSlideLanding.allCases { #expect(entry.label(of: mode.rawValue) == mode.label) }
    }

    /// `tabs.newTabNow`: the catalog's key is the one the tabs source reads, its default is the
    /// code's (unset reads as on), and its values are the two the code tells apart.
    @Test func newTabNowCatalogMatchesTheTabsSource() throws {
        let entry = try #require(DevSwitches.named("tabs.newTabNow"))
        #expect(entry.key == WorkspaceTabsSource.newTabNowKey)
        #expect(Set(entry.options.map(\.value)) == ["on", "off"])
        #expect(entry.defaultValue == "on")
        let defaults = try #require(UserDefaults(suiteName: "DevSwitchCatalogTabsTests.newTabNow"))
        defaults.removePersistentDomain(forName: "DevSwitchCatalogTabsTests.newTabNow")
        #expect(WorkspaceTabsSource.opensNewTabsNow(in: defaults, stripOn: true))
        for option in entry.options {
            defaults.set(option.value, forKey: entry.key)
            #expect(WorkspaceTabsSource.opensNewTabsNow(in: defaults, stripOn: true) == (option.value == "on"))
        }
        #expect(!WorkspaceTabsSource.opensNewTabsNow(in: defaults, stripOn: false))
    }
}
#endif
