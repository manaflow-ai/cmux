import AppKit
@testable import CmuxNextLayout
import Testing

@MainActor
struct DockBackdropViewFastPathTests {
    @Test func placeSkipsUnchangedGeometryAndCachesColorsAcrossResize() {
        let view = DockBackdropView(frame: .zero)
        var placeCount = 0
        var colorCount = 0
        view.onPlaceGeometry = { placeCount += 1 }
        view.onApplyColors = { colorCount += 1 }

        let cover = CGRect(x: 400, y: 0, width: 320, height: 600)
        let column = CGRect(x: 408, y: 8, width: 304, height: 584)
        view.place(cover: cover, column: column, paneCornerRadius: 12)
        #expect(placeCount == 1)
        #expect(colorCount == 1)

        // Identical placement skips both geometry and color work.
        view.place(cover: cover, column: column, paneCornerRadius: 12)
        #expect(placeCount == 1)
        #expect(colorCount == 1)

        // Moving/resizing updates geometry without rewriting unchanged theme colors.
        let resizedCover = CGRect(x: 380, y: 0, width: 340, height: 600)
        let resizedColumn = CGRect(x: 388, y: 8, width: 324, height: 584)
        view.place(cover: resizedCover, column: resizedColumn, paneCornerRadius: 12)
        #expect(placeCount == 2)
        #expect(colorCount == 1)

        // Repeated appearance callback with unchanged appearance skips color writes.
        view.viewDidChangeEffectiveAppearance()
        #expect(colorCount == 1)
    }
}
