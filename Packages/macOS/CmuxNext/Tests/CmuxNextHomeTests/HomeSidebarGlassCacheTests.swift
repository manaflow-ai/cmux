import AppKit
@testable import CmuxNextHome
import Testing

/// Caches rim `CGPath` and gradient stops on ``HomePanelRimView`` and shadow path state on ``HomePanelShadowView``.
@MainActor @Suite struct HomeSidebarGlassCacheTests {
    @Test func homePanelRimViewCachesCGPathAndSkipsRedundantGlassApply() {
        let rim = HomePanelRimView()
        rim.frame = NSRect(x: 0, y: 0, width: 240, height: 500)
        var pathBuilds = 0
        rim.makeRimPath = { rect, r in
            pathBuilds += 1
            return CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
        }
        let darkGlass = HomeSidebarGlass(surface: .windowBackgroundColor, cover: 1, dark: true)
        rim.apply(darkGlass)
        rim.layoutSubtreeIfNeeded()
        #expect(pathBuilds == 1)

        // Repeat apply with identical glass does not dirty layout; repeat layout reuses cached CGPath.
        rim.apply(darkGlass)
        #expect(!rim.needsLayout)
        rim.needsLayout = true
        rim.layoutSubtreeIfNeeded()
        #expect(pathBuilds == 1)

        // Resizing invalidates the rim path once.
        rim.frame = NSRect(x: 0, y: 0, width: 260, height: 520)
        rim.layoutSubtreeIfNeeded()
        #expect(pathBuilds == 2)

        // Shadow view handles repeated apply/layout cleanly.
        let shadow = HomePanelShadowView()
        shadow.frame = NSRect(x: 0, y: 0, width: 240, height: 500)
        let lightGlass = HomeSidebarGlass(surface: .windowBackgroundColor, cover: 1, dark: false)
        shadow.apply(lightGlass)
        shadow.apply(lightGlass)
        shadow.layoutSubtreeIfNeeded()
        shadow.layoutSubtreeIfNeeded()
    }
}
