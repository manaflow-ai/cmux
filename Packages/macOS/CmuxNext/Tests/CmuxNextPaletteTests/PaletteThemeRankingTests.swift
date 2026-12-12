import CmuxNextActions
@testable import CmuxNextPalette
import Foundation
import Testing

/// Global default Theme (`setting:appearance.theme`) is promoted as a first-class theme picker in
/// the palette: non-demoted, paintbrush icon, and natural global/default theme aliases so typing
/// "theme" (or "them", "default theme", "global theme", "change theme", "set theme", "switch theme")
/// leads with Theme ahead of workspace/space overrides and Customize Appearance.
@MainActor
@Suite(.paletteRanker)
struct PaletteThemeRankingTests {
    @MainActor private final class Source: PaletteSettingsSource {
        var rows: [PaletteSettingRow] = [
            PaletteSettingRow(
                id: "appearance.theme",
                title: "Theme",
                group: "App Theme",
                value: "Ghostty config",
                kind: .options([
                    PaletteSettingOption(id: "reset", title: "Ghostty config", isCurrent: true),
                    PaletteSettingOption(id: "\"Rose Pine\"", title: "Rose Pine"),
                ]),
                keywords: [
                    "theme", "default", "global", "change", "switch", "choose", "pick", "select",
                    "color", "ghostty", "Appearance", "App Theme",
                ]
            ),
            PaletteSettingRow(
                id: "appearance.themeEdits",
                title: "Theme Edits",
                group: "App Theme",
                value: "{}",
                kind: .options([]),
                keywords: ["theme", "edit", "Appearance", "App Theme"]
            ),
        ]
        func preview(row: String, option: String?) {}
        func commit(row: String, option: String) {}
        func commit(row: String, text: String) {}
    }

    @Test func globalThemeSettingIsPromotedWithPaintbrushAndAliases() throws {
        let provider = SettingsPaletteProvider(source: Source(), showsItemsForEmptyQuery: true)
        let items = provider.makeItems()
        let theme = try #require(items.first { $0.id == "setting:appearance.theme" })
        let edits = try #require(items.first { $0.id == "setting:appearance.themeEdits" })

        #expect(!theme.isDemoted)
        #expect(theme.symbol == "paintbrush")
        #expect(theme.aliases == SettingsPaletteProvider.globalThemeAliases)
        #expect(edits.isDemoted)
        #expect(edits.symbol == "slider.horizontal.3")
        #expect(edits.aliases.isEmpty)

        guard case .push(let page) = theme.primary.effect.resolved() else {
            Issue.record("Theme row does not push its theme picker page")
            return
        }
        #expect(page.symbol == "paintbrush")
    }

    @Test func globalThemeRanksFirstForThemeAndNaturalQueries() throws {
        let provider = SettingsPaletteProvider(source: Source(), showsItemsForEmptyQuery: true)
        let actionSection = PaletteSection(id: "workspace", title: "Workspace", order: 10)
        let noop = PaletteCommand(id: "run", title: "Run", effect: .perform {})
        let actions: [PaletteItem] = [
            PaletteItem(
                id: "action:space.setTheme",
                title: "Set Space Theme…",
                symbol: "paintbrush",
                section: actionSection,
                keywords: ["room", "profile", "theme", "colors", "ghostty", "appearance"],
                primary: noop,
                rankBias: 120,
                actionID: "space.setTheme"
            ),
            PaletteItem(
                id: "action:workspace.setTheme",
                title: "Set Workspace Theme…",
                symbol: "paintbrush",
                section: actionSection,
                keywords: ["workspace", "theme", "colors", "ghostty", "appearance"],
                primary: noop,
                rankBias: 120,
                actionID: "workspace.setTheme"
            ),
            PaletteItem(
                id: "action:browserTheme",
                title: "Browser Theme…",
                symbol: "circle.righthalf.filled",
                section: actionSection,
                keywords: ["browser", "appearance", "dark"],
                primary: noop,
                actionID: "browserTheme"
            ),
            PaletteItem(
                id: "action:appearance.customize",
                title: "Customize Appearance…",
                symbol: "paintbrush",
                section: actionSection,
                keywords: ["appearance", "customize", "personalize", "theme", "colors", "background", "font"],
                primary: noop,
                rankBias: 120,
                actionID: "appearance.customize"
            ),
        ]
        let items = actions + provider.makeItems()
        // Mirror root `mergesSectionsWhenTyping`: all rows merge into one typing section so
        // actions and settings compete directly by match tier rather than by section.
        let entries = PaletteSearchIndex(items: items).entries.map { entry -> PaletteSearchEntry in
            var copy = entry
            copy.typingSectionIndex = 0
            return copy
        }
        var index = PaletteSearchIndex(entries: entries)
        let ranker = PaletteRanker()
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

        func rankedIDs(for query: String) -> [String] {
            ranker.rank(
                index: &index,
                query: query,
                sectionOrders: [0, 1],
                frecency: FrecencyStore(),
                now: now,
                showsRecent: false
            ).flatMap(\.rows).map { items[$0.index].id }
        }

        let themeOrder = rankedIDs(for: "theme")
        #expect(Array(themeOrder.prefix(4)) == [
            "setting:appearance.theme",
            "action:space.setTheme",
            "action:workspace.setTheme",
            "action:browserTheme",
        ])
        let customizeRank = try #require(themeOrder.firstIndex(of: "action:appearance.customize"))
        let browserRank = try #require(themeOrder.firstIndex(of: "action:browserTheme"))
        #expect(customizeRank > browserRank)

        #expect(Array(rankedIDs(for: "them").prefix(4)) == [
            "setting:appearance.theme",
            "action:space.setTheme",
            "action:workspace.setTheme",
            "action:browserTheme",
        ])
        for query in [
            "default theme", "global theme", "change theme", "set theme",
            "switch theme", "color theme", "choose theme", "pick theme", "select theme",
        ] {
            #expect(rankedIDs(for: query).first == "setting:appearance.theme", "query: \(query)")
        }
        #expect(rankedIDs(for: "space theme").first == "action:space.setTheme")
        #expect(rankedIDs(for: "workspace theme").first == "action:workspace.setTheme")
        #expect(rankedIDs(for: "browser theme").first == "action:browserTheme")
        #expect(rankedIDs(for: "customize").first == "action:appearance.customize")
    }
}
