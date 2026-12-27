import AppKit
@testable import CmuxNextPalette
import Testing

/// ``PaletteSearchBar`` caches placeholder truncation across unchanged appearance/layout passes,
/// and ``PaletteActionsMenuView`` caches its filter caret measurement while `filterText` is steady.
@MainActor @Suite struct PaletteSearchAndActionsCacheTests {
    @Test func searchBarCachesPlaceholderFitAcrossUnchangedAppearanceRefreshes() {
        let bar = PaletteSearchBar(frame: NSRect(x: 0, y: 0, width: 480, height: 58))
        var fits: [String] = []
        bar.fitPlaceholder = { text, _, _ in
            fits.append(text)
            return text
        }

        bar.update(query: "", placeholder: "Search commands…", chips: [], rootTitle: "All",
                   style: .token, keywordHint: nil, isLoading: false)
        bar.layout()
        let afterFirstLayout = fits.count
        #expect(afterFirstLayout >= 1)

        // Repeat layouts and effective-appearance notifications with unchanged inputs reuse the cache.
        bar.layout()
        bar.viewDidChangeEffectiveAppearance()
        bar.update(query: "ab", placeholder: "Search commands…", chips: [], rootTitle: "All",
                   style: .token, keywordHint: nil, isLoading: false)
        bar.layout()
        #expect(fits.count == afterFirstLayout)

        // Changing placeholder invalidates and refits once.
        bar.update(query: "", placeholder: "Search tabs…", chips: [], rootTitle: "All",
                   style: .token, keywordHint: nil, isLoading: false)
        bar.layout()
        #expect(fits.count == afterFirstLayout + 1)
        #expect(fits.last == "Search tabs…")
    }

    @Test func actionsMenuCachesFilterWidthAcrossRepeatedLayouts() {
        let menu = PaletteActionsMenuView(frame: NSRect(x: 0, y: 0, width: 350, height: 220))
        var measured: [String] = []
        menu.measureFilterWidth = { text, _ in
            measured.append(text)
            return CGFloat(text.count * 8)
        }

        let state1 = PaletteActionsMenuState(itemID: "row-1", itemTitle: "Tab", commands: [], filter: "copy")
        menu.update(state1, alternateID: nil)
        menu.layout()
        menu.layout()
        menu.layout()
        #expect(measured == ["copy"])

        let state2 = PaletteActionsMenuState(itemID: "row-1", itemTitle: "Tab", commands: [], filter: "copy link")
        menu.update(state2, alternateID: nil)
        menu.layout()
        menu.layout()
        #expect(measured == ["copy", "copy link"])
    }
}
