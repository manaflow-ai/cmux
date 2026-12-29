import AppKit
@testable import CmuxNextFileGrid
import Testing

@MainActor @Suite struct FileGridViewCacheTests {
    @Test func cachesAppearanceAndLayoutPassesAcrossRepeatedUpdates() {
        let grid = FileGridView(cache: ThumbnailCache())
        var appearanceApplies = 0
        var layoutPasses = 0
        grid.onApplyAppearance = { appearanceApplies += 1 }
        grid.onLayoutFrames = { layoutPasses += 1 }

        // Assigning an identical appearance value hits the AppliedAppearanceKey cache.
        let same = grid.appearanceValues
        grid.appearanceValues = same
        #expect(appearanceApplies == 0)

        // Changing tileSide invalidates appearance cache.
        var wider = grid.appearanceValues
        wider.tileSide += 24
        grid.appearanceValues = wider
        #expect(appearanceApplies == 1)

        grid.appearanceValues = wider
        #expect(appearanceApplies == 1)

        // Changing a color invalidates appearance cache.
        var tinted = wider
        tinted.secondaryText = .systemGreen
        grid.appearanceValues = tinted
        #expect(appearanceApplies == 2)

        // Layout caches frames at identical bounds and emptyText, and invalidates on change.
        grid.emptyText = "No screenshots yet"
        grid.frame = NSRect(x: 0, y: 0, width: 480, height: 320)
        grid.layout()
        #expect(layoutPasses == 1)

        grid.layout()
        grid.layout()
        #expect(layoutPasses == 1)

        grid.emptyText = "Drop screenshots here"
        grid.layout()
        #expect(layoutPasses == 2)

        grid.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        grid.layout()
        #expect(layoutPasses == 3)
    }
}
