import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import Testing

@MainActor @Suite struct VerticalTabGlassGradientCacheTests {
    @Test func reusesTabGlassGradientPerSwatchAndAlphaAndInvalidatesAcrossChanges() {
        var cache = VerticalTabGlassGradientCache()
        let tokens = ThemeScope.app.tokens

        let first = cache.tabGlass(for: .blue, tokens: tokens, alpha: 0.16)
        let second = cache.tabGlass(for: .blue, tokens: tokens, alpha: 0.16)
        #expect(cache.tabGlassEntries.count == 1)
        #expect(first.gradient === second.gradient)
        #expect(first.stroke == second.stroke)

        let hovered = cache.tabGlass(for: .blue, tokens: tokens, alpha: 0.16 * 1.3)
        let otherColor = cache.tabGlass(for: .green, tokens: tokens, alpha: 0.16)
        #expect(cache.tabGlassEntries.count == 3)
        #expect(first.gradient !== hovered.gradient)
        #expect(first.gradient !== otherColor.gradient)
    }

    @Test func boundsTabGlassCacheSize() {
        var cache = VerticalTabGlassGradientCache()
        let tokens = ThemeScope.app.tokens
        for step in 0 ..< (VerticalTabGlassGradientCache.maxTabGlassEntries + 5) {
            _ = cache.tabGlass(for: .blue, tokens: tokens, alpha: CGFloat(step + 1) * 0.005)
        }
        #expect(cache.tabGlassEntries.count <= VerticalTabGlassGradientCache.maxTabGlassEntries)
    }

    @Test func reusesGroupRimGradientPerThemeMode() {
        var cache = VerticalTabGlassGradientCache()
        let dark1 = cache.groupRimGradient(isDark: true)
        let dark2 = cache.groupRimGradient(isDark: true)
        let light = cache.groupRimGradient(isDark: false)
        #expect(dark1 != nil)
        #expect(dark1 === dark2)
        #expect(light != nil)
        #expect(dark1 !== light)
        #expect(cache.rimGradientEntries.count == 2)
    }

    @Test func verticalTabListPopulatesAndReusesGlassCacheAcrossRepaints() throws {
        let group = TabGroupItem(id: TabGroupID("g1"), name: "Agents", colorToken: .blue)
        let tab = TabItem(id: TabID("t1"), title: "One", groupID: group.id, tint: .blue)
        let model = TabStripModel(tabs: [tab], groups: [group], selectedID: tab.id)
        let view = VerticalTabListView(model: model)
        view.frame = NSRect(x: 0, y: 0, width: 220, height: 240)
        view.layoutSubtreeIfNeeded()

        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 220, pixelsHigh: 240,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let ctx = try #require(NSGraphicsContext(bitmapImageRep: rep))
        for _ in 0 ..< 3 {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            view.draw(view.bounds)
            NSGraphicsContext.restoreGraphicsState()
        }
        #expect(view.glassGradientCache.tabGlassEntries.count == 1)
    }
}
