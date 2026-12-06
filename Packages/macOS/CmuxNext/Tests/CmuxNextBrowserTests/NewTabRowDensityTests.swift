import AppKit
@testable import CmuxNextBrowser
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// https://github.com/manaflow-ai/cmux/issues/73119: the New Tab page's omnibar stood a tab strip's height below the
/// tabs, and drew Default's sizes at every density. Its row is now a browser tab's own (``NewTabOmnibarRow``,
/// `navigation: false`): at every density preset (Ultra Compact to Spacious) it is exactly as tall as a browser tab's row,
/// its field sits where that row's does, at the row's top (right under the tab strip), and no denser preset's row is
/// larger. A density change after the row was made resizes it.
@MainActor @Suite(.serialized, .closesItsWindows) struct NewTabRowDensityTests {
    struct Row: Equatable {
        var height: CGFloat
        var toolbar: CGFloat
        var fieldMinY: CGFloat
        var fieldHeight: CGFloat
    }

    /// `reapply`: apply the chrome's own token values now (a row just made); without it, only what the views' own
    /// density observations applied so far (a live change).
    static func row(_ chrome: BrowserChromeView, reapply: Bool = true) -> Row {
        if reapply { chrome.density.reapply() }
        chrome.layoutSubtreeIfNeeded()
        let field = chrome.addressBar.convert(chrome.addressBar.bounds, to: chrome)
        let top = chrome.isFlipped ? field.minY : chrome.bounds.maxY - field.maxY
        return Row(height: chrome.toolbarRowHeight, toolbar: chrome.toolbarHeight.constant, fieldMinY: top, fieldHeight: field.height)
    }

    /// Applies `preset`'s tokens, as the Density setting does (`appearance.density`).
    static func use(_ preset: DensityPreset) { DesignSettings.shared.densityTokens = preset.tokens }

    /// `scale`: the New Tab row's window's backing scale (the row's sizes are on its pixel grid).
    static func rows(_ preset: DensityPreset) -> (newTab: Row, browser: Row, scale: CGFloat) {
        use(preset)
        let (newTab, newTabWindow) = BrowserNavigationRowTests.chrome(navigation: false)
        defer { newTabWindow.close() }
        let (browser, browserWindow) = BrowserNavigationRowTests.chrome(navigation: true)
        defer { browserWindow.close() }
        return (row(newTab), row(browser), newTabWindow.backingScaleFactor)
    }

    @Test(arguments: DensityPreset.allCases)
    func theNewTabRowIsABrowserTabsRow(_ preset: DensityPreset) {
        let saved = DesignSettings.shared.densityTokens
        defer { DesignSettings.shared.densityTokens = saved }
        let (newTab, browser, scale) = Self.rows(preset)
        #expect(newTab.height > 0, "setup: the New Tab row shows")
        #expect(newTab == browser, "\(preset): the New Tab row is not a browser tab's row: \(newTab) \(browser)")
        #expect(newTab.toolbar == newTab.height, "\(preset): the row's toolbar is not its height")
        #expect(newTab.height == OmnibarStyle.toolbarHeight(scale: scale), "\(preset): the row is not the density's toolbar")
        #expect(newTab.fieldMinY == OmnibarStyle.barTop(scale: scale), "\(preset): the field is not at the row's top: \(newTab)")
    }

    /// Ultra Compact, Compact, Default, Comfortable, Spacious: no row or field is smaller than a denser preset's, and
    /// Ultra Compact < Compact < Default < Spacious. Default and Comfortable share one omnibar size by design
    /// (cmux-design-core `omnibar_scale_factor`: Default's omnibar is Compact's factor, which lands it on Comfortable's
    /// 34 pt; `HeliumDensityGeometryTests`), so their rows may be equal.
    @Test func noPresetsRowIsSmallerThanADenserOnes() {
        let saved = DesignSettings.shared.densityTokens
        defer { DesignSettings.shared.densityTokens = saved }
        let rows = DensityPreset.allCases.map { Self.rows($0).newTab }
        for (denser, roomier) in zip(rows, rows.dropFirst()) {
            #expect(denser.height <= roomier.height && denser.fieldHeight <= roomier.fieldHeight,
                    "a denser preset's New Tab row is larger: \(rows)")
        }
        let (ultra, compact, cozy, spacious) = (rows[0], rows[1], rows[2], rows[4])
        #expect(ultra.height < compact.height && compact.height < cozy.height && cozy.height < spacious.height,
                "the New Tab row does not follow the density: \(rows)")
        #expect(ultra.fieldHeight < compact.fieldHeight && compact.fieldHeight < cozy.fieldHeight && cozy.fieldHeight < spacious.fieldHeight,
                "the New Tab field does not follow the density: \(rows)")
    }

    /// A density change resizes a row that already shows, as on a browser tab: each view's own density observation
    /// (``DensityBinding``, a main-actor turn after the change) applies Compact's values, with no call from the test.
    @Test func aLiveDensityChangeResizesTheRow() async throws {
        let saved = DesignSettings.shared.densityTokens
        defer { DesignSettings.shared.densityTokens = saved }
        let compact = Self.rows(.compact).newTab
        Self.use(.cozy)
        let (chrome, window) = BrowserNavigationRowTests.chrome(navigation: false)
        defer { window.close() }
        let before = Self.row(chrome)
        try #require(before != compact, "setup: Default's row is Compact's")
        Self.use(.compact)
        var after = Self.row(chrome, reapply: false)
        var waits = 0
        while after != compact, waits < 200 { // up to 2 s
            waits += 1
            try await Task.sleep(for: .milliseconds(10))
            after = Self.row(chrome, reapply: false)
        }
        #expect(after.height < before.height && after.toolbar == after.height, "the row kept Default's height: \(before) \(after)")
        #expect(after == compact, "the changed row is not a row made at Compact: \(after) \(compact)")
    }
}
