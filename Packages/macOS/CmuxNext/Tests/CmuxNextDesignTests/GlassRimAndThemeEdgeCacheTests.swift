import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct GlassRimAndThemeEdgeCacheTests {
    @Test func glassRimViewCachesLayoutKeyAcrossRepeatedLayout() throws {
        let look = FloatingGlassLook(
            veil: .init(white: 0.11, alpha: 0.35),
            rimTop: .init(white: 1, alpha: 0.24),
            rimBottom: .init(white: 1, alpha: 0.06)
        )
        let view = GlassRimView(cornerRadius: 12, look: look)
        view.frame = NSRect(x: 0, y: 0, width: 240, height: 120)
        view.layoutSubtreeIfNeeded()
        let first = try #require(view.cachedLayoutKey)
        #expect(first.size == view.bounds.size)

        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        let second = try #require(view.cachedLayoutKey)
        #expect(second.size == first.size)
        #expect(second.radius == first.radius)

        view.cornerRadius = 16
        view.layoutSubtreeIfNeeded()
        let updated = try #require(view.cachedLayoutKey)
        #expect(updated.radius != first.radius)
    }

    @Test func themeEdgeViewCachesLayoutKeyAcrossRepeatedLayout() throws {
        let view = ThemeEdgeView(cornerRadius: 10)
        view.frame = NSRect(x: 0, y: 0, width: 180, height: 90)
        view.layoutSubtreeIfNeeded()
        let first = try #require(view.cachedLayoutKey)
        #expect(first.size == view.bounds.size)

        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        #expect(view.cachedLayoutKey?.radius == first.radius)
    }
}
