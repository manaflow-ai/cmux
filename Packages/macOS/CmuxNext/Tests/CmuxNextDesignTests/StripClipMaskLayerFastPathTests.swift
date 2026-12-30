@testable import CmuxNextDesign
import QuartzCore
import Testing

@Suite struct StripClipMaskLayerFastPathTests {
    @Test func steadyStatePlacementCachesMaskAndSkipsRedundantPathRebuilds() throws {
        let mask = StripClipMaskLayer()
        let frame = CGRect(x: 10, y: 20, width: 300, height: 200)
        let cutout = CGRect(x: 200, y: 20, width: 110, height: 100)

        // Plain opaque mask when cutouts are empty.
        mask.place(frame, cutouts: [], scale: 2)
        #expect(mask.frame == frame)
        #expect(mask.backgroundColor != nil)
        #expect(mask.sublayers?.isEmpty ?? true)
        #expect(mask.appliedPlacement == StripClipMaskLayer.PlacementKey(frame: frame, cutouts: [], scale: 2))

        // Adding a cutout switches to a CAShapeLayer hole mask.
        mask.place(frame, cutouts: [cutout], scale: 2)
        #expect(mask.backgroundColor == nil)
        let shape = try #require(mask.sublayers?.first as? CAShapeLayer)
        let firstPath = try #require(shape.path)
        #expect(!firstPath.contains(CGPoint(x: 250, y: 50)))
        #expect(firstPath.contains(CGPoint(x: 50, y: 50)))

        // Repeating the exact same placement preserves the existing CGPath without CSG rebuild.
        mask.place(frame, cutouts: [cutout], scale: 2)
        #expect(shape.path === firstPath)

        // Changing cutouts rebuilds the path; removing cutouts restores plain opaque mask.
        let shifted = CGRect(x: 150, y: 20, width: 100, height: 100)
        mask.place(frame, cutouts: [shifted], scale: 2)
        #expect(shape.path !== firstPath)

        mask.place(frame, cutouts: [], scale: 2)
        #expect(mask.backgroundColor != nil)
        #expect(mask.sublayers?.isEmpty ?? true)
    }
}
