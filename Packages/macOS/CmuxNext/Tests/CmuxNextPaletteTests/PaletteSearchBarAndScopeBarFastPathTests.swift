import AppKit
@testable import CmuxNextPalette
import Testing

/// Verifies ``PaletteScopeBarView``, ``PaletteSearchBar``, and ``PalettePreviewPaneView`` preserve
/// layout geometry and draw cleanly via CoreGraphics across repeated layout passes.
@MainActor @Suite struct PaletteSearchBarAndScopeBarFastPathTests {
    @Test func scopeBarDrawsTrackAndSkipsRedundantRelayout() throws {
        let bar = PaletteScopeBarView(frame: NSRect(x: 0, y: 0, width: 420, height: 40))
        bar.update(selected: .all)
        bar.layout()
        let firstFrames = bar.subviews.map(\.frame)
        #expect(firstFrames.allSatisfy { $0.width > 0 && $0.height > 0 })

        // Repeat layout at identical bounds keeps exact subview frames.
        bar.layout()
        #expect(bar.subviews.map(\.frame) == firstFrames)

        // Render via direct CGContext path without error.
        let rep = try #require(bar.bitmapImageRepForCachingDisplay(in: bar.bounds))
        bar.cacheDisplay(in: bar.bounds, to: rep)
        #expect(rep.cgImage != nil)
    }

    @Test func searchBarAndPreviewPaneKeepStableFramesAcrossRepeatedLayout() {
        let searchBar = PaletteSearchBar(frame: NSRect(x: 0, y: 0, width: 520, height: 58))
        searchBar.layout()
        let firstFieldFrame = searchBar.field.frame
        searchBar.layout()
        #expect(searchBar.field.frame == firstFieldFrame)

        let preview = PalettePreviewPaneView(frame: NSRect(x: 0, y: 0, width: 260, height: 300))
        preview.show(nil, version: 1)
        preview.layout()
        let before = preview.subviews.map(\.frame)
        preview.layout()
        #expect(preview.subviews.map(\.frame) == before)
    }
}
