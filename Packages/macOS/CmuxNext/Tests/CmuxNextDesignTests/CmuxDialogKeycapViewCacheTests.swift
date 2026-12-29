import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
@Suite struct CmuxDialogKeycapViewCacheTests {
    @Test func dialogKeycapCachesNaturalSizeAndPaintColorsAcrossLayoutAndRedraws() {
        _ = NSApplication.shared
        let keycap = CmuxDialogKeycapView("esc", style: .linearKbd)
        keycap.appearance = NSAppearance(named: .aqua)

        var sizeMeasures = 0
        keycap.measureNaturalSize = { label in
            sizeMeasures += 1
            return label.naturalSize
        }
        var paintCalls = 0
        keycap.onPaint = { paintCalls += 1 }

        // width(forHeight:), height(inButton:), and layout() share one cached naturalSize measurement.
        let h = keycap.height(inButton: 28)
        let w = keycap.width(forHeight: h)
        keycap.frame = NSRect(x: 0, y: 0, width: w, height: h)
        keycap.layout()
        _ = keycap.width(forHeight: h)
        #expect(sizeMeasures == 1)

        // Font change invalidates cached naturalSize.
        keycap.label.font = NSFont.systemFont(ofSize: 15, weight: .medium)
        _ = keycap.width(forHeight: h)
        #expect(sizeMeasures == 2)

        // paint(ink:glyph:) caches resolved colors and invalidates on appearance or color change.
        keycap.paint(ink: .labelColor, glyph: .secondaryLabelColor)
        #expect(paintCalls == 1)
        keycap.paint(ink: .labelColor, glyph: .secondaryLabelColor)
        #expect(paintCalls == 1)

        keycap.appearance = NSAppearance(named: .darkAqua)
        keycap.paint(ink: .labelColor, glyph: .secondaryLabelColor)
        #expect(paintCalls == 2)
    }
}
