import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct DesignPathCacheTests {
    @Test func plusButtonLookCachesGlyphPathAcrossRepeatedLayouts() throws {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        let look = PlusButtonLook(host: host)
        look.layout(in: host.bounds, scale: 2)
        let firstKey = try #require(look.cachedLayoutKey)
        let firstPath = try #require(look.glyphLayer.path)

        look.layout(in: host.bounds, scale: 2)
        #expect(look.cachedLayoutKey == firstKey)
        #expect(look.glyphLayer.path === firstPath)

        look.showsChevron = true
        look.layout(in: host.bounds, scale: 2)
        #expect(look.cachedLayoutKey?.showsChevron == true)
    }

    @Test func toastCountdownRingCachesPathAcrossRepeatedLayouts() throws {
        let ring = CmuxToastCountdownRing(duration: .seconds(4))
        ring.layoutSubtreeIfNeeded()
        let firstBounds = try #require(ring.cachedPathBounds)
        #expect(firstBounds == ring.bounds)

        ring.needsLayout = true
        ring.layoutSubtreeIfNeeded()
        #expect(ring.cachedPathBounds == firstBounds)
    }

    @Test func launchMarkViewCachesChevronPathAcrossRepeatedLayouts() throws {
        let view = LaunchMarkView(frame: NSRect(x: 0, y: 0, width: 48, height: 36))
        view.layoutSubtreeIfNeeded()
        let firstKey = try #require(view.cachedLayoutKey)
        let firstPath = try #require(view.body.path)

        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        #expect(view.cachedLayoutKey?.bounds == firstKey.bounds)
        #expect(view.body.path === firstPath)

        view.frame = NSRect(x: 0, y: 0, width: 64, height: 48)
        view.layoutSubtreeIfNeeded()
        #expect(view.cachedLayoutKey?.bounds == view.bounds)
    }
}
