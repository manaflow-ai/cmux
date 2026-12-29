import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import Testing

@MainActor
@Suite struct TabGroupEditorControlsFastPathTests {
    @Test func swatchViewCachesGeometryPaintAndAccessibilityAcrossLayoutPasses() {
        _ = NSApplication.shared
        let swatch = TabGroupSwatchView(color: .blue)
        swatch.appearance = NSAppearance(named: .aqua)
        swatch.frame = NSRect(x: 0, y: 0, width: 24, height: 24)
        swatch.layout()

        let firstGeometry = swatch.appliedSwatchGeometry
        let unchosenPaint = swatch.appliedPaintState
        #expect(firstGeometry == TabGroupSwatchView.SwatchGeometryKey(bounds: NSRect(x: 0, y: 0, width: 24, height: 24), inset: Metrics.space1 + 1))
        #expect(unchosenPaint != nil)
        #expect(swatch.appliedAccessibilityChosen == false)

        // Steady-state layout keeps geometry and paint caches.
        swatch.layout()
        #expect(swatch.appliedSwatchGeometry == firstGeometry)
        #expect(swatch.appliedPaintState == unchosenPaint)

        // Toggling isChosen refreshes ring border and accessibility value.
        swatch.isChosen = true
        #expect(swatch.appliedAccessibilityChosen == true)
        #expect(swatch.appliedPaintState != unchosenPaint)
    }

    @Test func editorRowCachesInkHoverFillAndCornerRadius() {
        _ = NSApplication.shared
        let row = TabGroupEditorRow(title: "Rename")
        row.appearance = NSAppearance(named: .aqua)
        row.frame = NSRect(x: 0, y: 0, width: 180, height: 28)
        row.layout()

        let aquaInk = row.appliedTextColor
        let restFill = row.appliedFillPaintState
        let radius = row.layer?.cornerRadius
        #expect(aquaInk != nil)
        #expect(restFill?.hovered == false)
        #expect((radius ?? 0) > 0)

        // Steady-state repeat title + layout preserves state.
        row.title = "Rename"
        row.layout()
        #expect(row.appliedTextColor == aquaInk)
        #expect(row.layer?.cornerRadius == radius)

        // Title change updates label and accessibility label; appearance flip refreshes ink.
        row.title = "Delete"
        #expect(row.title == "Delete")
        #expect(row.accessibilityLabel() == "Delete")

        row.appearance = NSAppearance(named: .darkAqua)
        row.viewDidChangeEffectiveAppearance()
        #expect(row.appliedTextColor != nil)
        #expect(row.appliedTextColor != aquaInk)
    }
}
