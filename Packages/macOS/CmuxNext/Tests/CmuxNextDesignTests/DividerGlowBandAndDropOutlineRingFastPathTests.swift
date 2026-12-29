import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
@Suite struct DividerGlowBandAndDropOutlineRingFastPathTests {
    @Test func dividerGlowBandCachesPlacementAndAccentTheme() {
        _ = NSApplication.shared
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        host.appearance = NSAppearance(named: .aqua)

        let band = DividerGlowBand()
        let line = CGRect(x: 100, y: 0, width: 1, height: 200)
        band.place(along: line, vertical: true, thickness: 2)
        let firstPlacement = band.appliedPlacement
        #expect(firstPlacement?.frame == CGRect(x: 99.5, y: 0, width: 2, height: 200))
        #expect(firstPlacement?.cornerRadius == 1)

        // Repeat steady-state place keeps cached placement intact.
        band.place(along: line, vertical: true, thickness: 2)
        #expect(band.appliedPlacement == firstPlacement)

        // Moving line updates placement.
        let movedLine = CGRect(x: 120, y: 0, width: 1, height: 200)
        band.place(along: movedLine, vertical: true, thickness: 4)
        #expect(band.appliedPlacement?.frame == CGRect(x: 118.5, y: 0, width: 4, height: 200))
        #expect(band.appliedPlacement?.cornerRadius == 2)

        // Theme caches accent CGColor and updates when appearance flips.
        band.applyTheme(host)
        let aquaAccent = band.appliedAccentColor
        #expect(aquaAccent != nil)

        band.applyTheme(host)
        #expect(band.appliedAccentColor == aquaAccent)

        host.appearance = NSAppearance(named: .darkAqua)
        band.applyTheme(host)
        #expect(band.appliedAccentColor != nil)
    }

    @Test func dropOutlineRingCachesThemeAndSkipsRedundantHideAndBorderWrites() {
        _ = NSApplication.shared
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        host.appearance = NSAppearance(named: .aqua)

        let ring = DropOutlineRing()
        let rect = CGRect(x: 10, y: 10, width: 120, height: 80)
        host.performWithTheme {
            ring.show(rect, cornerRadius: 8, refused: false, animated: false, fillOpacity: 0.25)
        }
        let normalTheme = ring.appliedTheme
        #expect(normalTheme != nil)
        #expect(normalTheme?.background != nil)
        #expect(ring.layer.borderColor == normalTheme?.border)
        #expect(ring.layer.backgroundColor == normalTheme?.background)

        // Repeat show with same rect/state keeps cached theme.
        host.performWithTheme {
            ring.show(rect, cornerRadius: 8, refused: false, animated: false, fillOpacity: 0.25)
        }
        #expect(ring.appliedTheme == normalTheme)

        // Switching to refused updates border & fill colors.
        host.performWithTheme {
            ring.show(rect, cornerRadius: 8, refused: true, animated: false, fillOpacity: 0)
        }
        #expect(ring.appliedTheme != normalTheme)
        #expect(ring.appliedTheme?.background == nil)
        #expect(ring.layer.backgroundColor == nil)

        // Hide clears rect and opacity; repeat hide is a clean no-op.
        ring.hide(animated: false)
        #expect(ring.rect == nil)
        #expect(ring.layer.opacity == 0)
        ring.hide(animated: false)
        #expect(ring.layer.opacity == 0)
    }
}
