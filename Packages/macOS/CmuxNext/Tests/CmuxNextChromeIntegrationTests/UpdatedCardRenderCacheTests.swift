import AppKit
@testable import CmuxNextUpdatedCard
import CmuxNextUpdater
import Testing

/// Verifies ``UpdatedCardView`` reuses its rim mask ``CAShapeLayer`` instances across layouts and
/// reuses its cached title attributed string across unchanged redraws, invalidating on text/width changes.
@MainActor @Suite struct UpdatedCardRenderCacheTests {
    private static func sampleText(line: String = "Faster rendering and zero-alloc caches across sidebar cards") -> UpdatedCardText {
        let highlights = UpdateHighlights(
            version: "1.0.0-nightly.200", build: "200", fromVersion: "1.0.0-nightly.100", fromBuild: "100",
            notes: ReleaseNotes.debugFake(version: "1.0.0-nightly.200", changes: 3), appcast: nil
        )
        var text = UpdatedCardText(highlights, background: false)
        text.line = line
        return text
    }

    @Test func reusesRimMasksAndCachedTitleAcrossRepeatedLayoutAndDraw() throws {
        let view = UpdatedCardView(frame: NSRect(x: 0, y: 0, width: 240, height: 80))
        view.text = Self.sampleText()
        view.setFrameSize(NSSize(width: 240, height: view.fittingHeight(width: 240)))
        view.layout()

        let topMaskBefore = try #require(view.rimTop.mask)
        let bottomMaskBefore = try #require(view.rimBottom.mask)
        view.layout()
        #expect(view.rimTop.mask === topMaskBefore)
        #expect(view.rimBottom.mask === bottomMaskBefore)

        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let firstTitle = try #require(view.renderCache.cachedTitleDraw?.title)

        view.cacheDisplay(in: view.bounds, to: rep)
        let secondTitle = try #require(view.renderCache.cachedTitleDraw?.title)
        #expect(secondTitle === firstTitle)

        view.loading = true
        view.cacheDisplay(in: view.bounds, to: rep)
        #expect(view.renderCache.cachedTitleDraw?.key.loading == true)

        view.loading = false
        view.setFrameSize(NSSize(width: 300, height: view.fittingHeight(width: 300)))
        view.layout()
        #expect(view.rimTop.mask === topMaskBefore)
        let repWide = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: repWide)
        #expect(view.renderCache.cachedTitleDraw?.key.loading == false)
    }
}
