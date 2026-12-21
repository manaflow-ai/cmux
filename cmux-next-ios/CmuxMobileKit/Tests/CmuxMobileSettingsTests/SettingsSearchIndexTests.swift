import Foundation
import Testing

#if os(iOS)
@testable import CmuxMobileSettings

/// Settings search (``SettingsSearchIndex``): every root page is findable, hidden pages never are, nested
/// settings push their parent page first, and the ranking puts the title the person typed first.
@MainActor @Suite struct SettingsSearchIndexTests {
    private let everything = SettingsSearchAvailability(
        team: "Manaflow", screenSharing: true, chiefCalls: true, longPressMenus: true, matchMacTheme: true,
        cloud: true, internalSettings: true, developer: true, diagnostics: true)

    @Test func everyRootPageHasAnEntry() {
        let roots = Set(SettingsSearchIndex.entries(everything).filter { $0.trail == nil }.compactMap(\.path.first))
        let expected: Set<SettingsRoute> = [.account, .team, .devices, .transport, .screenSharing, .cloudMachines, .automations,
                                            .general, .appearance, .terminal, .browser, .composer, .chiefCalls, .notifications,
                                            .privacy, .developer, .internalSettings, .help, .about]
        #expect(roots == expected)
    }

    @Test func idsAreUnique() {
        let ids = SettingsSearchIndex.entries(everything).map(\.id)
        #expect(Set(ids).count == ids.count)
    }

    @Test func hiddenFeaturesAreNeverResults() {
        let entries = SettingsSearchIndex.entries(SettingsSearchAvailability())
        let routes = Set(entries.flatMap(\.path))
        for hidden: SettingsRoute in [.team, .screenSharing, .chiefCalls, .longPressMenus, .cloudMachines, .automations,
                                      .developer, .internalSettings] {
            #expect(!routes.contains(hidden), "\(hidden) shows without its gate")
        }
        #expect(!entries.contains { $0.id == "appearance.matchMac" || $0.id.hasPrefix("diagnostics") })
    }

    /// Share diagnostics sits on the root itself: its result pushes no page (the root scrolls to the row).
    @Test func diagnosticsIsARootSettingWithNoPage() {
        let entry = SettingsSearchIndex.entries(everything).first { $0.id == "diagnostics" }
        #expect(entry?.path == [])
        #expect(entry?.trail == nil)
        #expect(SettingsSearchIndex.results("analytics", in: SettingsSearchIndex.entries(everything)).contains { $0.id == "diagnostics" })
        let crash = SettingsSearchIndex.entries(everything).first { $0.id == "diagnostics.crashReports" }
        #expect(crash?.path == [])
        #expect(SettingsSearchIndex.results("crash reports", in: SettingsSearchIndex.entries(everything)).contains { $0.id == "diagnostics.crashReports" })
    }

    @Test func nestedSettingsPushTheirParentFirst() {
        let entries = SettingsSearchIndex.entries(everything)
        func path(_ id: String) -> [SettingsRoute]? { entries.first { $0.id == id }?.path }
        #expect(path("appearance.accent") == [.appearance, .accentColor])
        #expect(path("privacy.folders") == [.privacy, .folderAccess])
        #expect(path("terminal.sizing") == [.terminal, .terminalSizing])
        #expect(path("about.acknowledgements") == [.about, .acknowledgements])
        #expect(path("general.longPressMenus") == [.general, .longPressMenus])
        #expect(path("general.haptics") == [.general])
        #expect(path("privacy.faceID") == [.privacy])
    }

    @Test func emptyOrBlankQueryHasNoResults() {
        let entries = SettingsSearchIndex.entries(everything)
        #expect(SettingsSearchIndex.results("", in: entries).isEmpty)
        #expect(SettingsSearchIndex.results("   ", in: entries).isEmpty)
    }

    @Test func titlePrefixRanksFirst() {
        let results = SettingsSearchIndex.results("term", in: SettingsSearchIndex.entries(everything))
        #expect(results.first?.id == "terminal")
        #expect(results.contains { $0.id == "terminal.sizing" })
        #expect(results.contains { $0.id == "about.terms" })
    }

    @Test func matchesKeywordsCaseAndAccentFolded() {
        let entries = SettingsSearchIndex.entries(everything)
        #expect(SettingsSearchIndex.results("PASSCODE", in: entries).first?.id == "privacy.faceID")
        #expect(SettingsSearchIndex.results("wíreguard", in: entries).first?.id == "connection")
        #expect(SettingsSearchIndex.results("dark", in: entries).first?.id == "appearance")
        #expect(SettingsSearchIndex.results("licenses", in: entries).map(\.id) == ["about.acknowledgements"])
    }

    @Test func everyWordMustMatch() {
        let entries = SettingsSearchIndex.entries(everything)
        #expect(SettingsSearchIndex.results("haptic feed", in: entries).map(\.id) == ["general.haptics"])
        #expect(SettingsSearchIndex.results("haptic terminal", in: entries).isEmpty)
        // Words split on punctuation: "Follow-up while running", "Follow @cmux on X".
        #expect(SettingsSearchIndex.results("up while", in: entries).map(\.id) == ["composer.followUp"])
        #expect(SettingsSearchIndex.results("zzzz", in: entries).isEmpty)
    }

    @Test func pageTitlesFindTheirSettings() {
        let ids = SettingsSearchIndex.results("privacy", in: SettingsSearchIndex.entries(everything)).map(\.id)
        #expect(ids.first == "privacy")
        #expect(ids.contains("privacy.faceID") && ids.contains("privacy.folders"))
        #expect(ids.contains("about.privacyPolicy"))
    }

    @Test func appIconIsFoundUnderAppearance() {
        let entries = SettingsSearchIndex.entries(everything)
        let hit = SettingsSearchIndex.results("app icon", in: entries).first
        #expect(hit?.id == "appearance.appIcon")
        #expect(hit?.path == [.appearance])
        #expect(SettingsSearchIndex.results("home screen", in: entries).map(\.id).contains("appearance.appIcon"))
    }

    @Test func routeNamesOpenTheNewPages() {
        for (name, route) in [("general", SettingsRoute.general), ("appearance", .appearance), ("privacy", .privacy),
                              ("about", .about)] {
            #expect(SettingsRoute(name: name) == route)
        }
        // The App Icon picker is on Appearance; it has no page of its own.
        #expect(SettingsRoute(name: "appIcon") == nil)
    }
}
#endif
