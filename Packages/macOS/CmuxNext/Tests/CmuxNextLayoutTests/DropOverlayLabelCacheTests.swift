import AppKit
@testable import CmuxNextLayout
import Testing

@MainActor @Suite struct DropOverlayLabelCacheTests {
    @Test func cachesNaturalSizePlacementAndThemeColorAcrossDragSpringFrames() {
        let label = DropOverlayLabel()
        var sizeMeasures = 0
        var placements = 0
        var themeApplies = 0
        label.onMeasureNaturalSize = { sizeMeasures += 1 }
        label.onPlaceFrame = { placements += 1 }
        label.onApplyTheme = { themeApplies += 1 }

        let rect1 = CGRect(x: 0, y: 0, width: 320, height: 180)
        let frame1 = DropOverlayFrame(
            target: rect1, region: rect1, zone: .right, bounds: CGRect(x: 0, y: 0, width: 640, height: 400),
            cornerRadius: 8, label: "Split Right", showsLabel: true
        )
        label.place(in: rect1, frame: frame1)
        #expect(sizeMeasures == 1)
        #expect(placements == 1)

        // Identical rect and label hits placement cache without measuring or framing.
        label.place(in: rect1, frame: frame1)
        #expect(sizeMeasures == 1)
        #expect(placements == 1)

        // Moving rect during spring animation updates frame while reusing cached naturalSize.
        let rect2 = CGRect(x: 24, y: 12, width: 310, height: 180)
        let frame2 = DropOverlayFrame(
            target: rect2, finalTarget: rect1, region: rect1, zone: .right, bounds: CGRect(x: 0, y: 0, width: 640, height: 400),
            cornerRadius: 8, label: "Split Right", showsLabel: true
        )
        label.place(in: rect2, frame: frame2)
        #expect(sizeMeasures == 1)
        #expect(placements == 2)

        // Changing label invalidates naturalSize cache.
        let frame3 = DropOverlayFrame(
            target: rect2, finalTarget: rect1, region: rect1, zone: .left, bounds: CGRect(x: 0, y: 0, width: 640, height: 400),
            cornerRadius: 8, label: "Split Left", showsLabel: true
        )
        label.place(in: rect2, frame: frame3)
        #expect(sizeMeasures == 2)
        #expect(placements == 3)

        // Theme color caches identical sRGB values and invalidates on color change.
        label.applyTheme(NSColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1))
        label.applyTheme(NSColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1))
        #expect(themeApplies == 1)

        label.applyTheme(NSColor(srgbRed: 0.9, green: 0.9, blue: 0.9, alpha: 1))
        #expect(themeApplies == 2)
    }
}
