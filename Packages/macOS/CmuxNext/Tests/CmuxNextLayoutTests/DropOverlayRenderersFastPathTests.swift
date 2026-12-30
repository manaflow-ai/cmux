import AppKit
import CmuxNextDesign
@testable import CmuxNextLayout
import Foundation
import Testing

@MainActor @Suite struct DropOverlayRenderersFastPathTests {
    private static func makeFrame(
        target: CGRect = CGRect(x: 20, y: 20, width: 240, height: 140),
        zone: DropOverlayZone = .left,
        cornerRadius: CGFloat = 8,
        label: String = "Split Left",
        showsLabel: Bool = true,
        refused: Bool = false,
        companions: [CGRect] = []
    ) -> DropOverlayFrame {
        DropOverlayFrame(
            target: target,
            finalTarget: target,
            region: CGRect(x: 0, y: 0, width: 480, height: 320),
            zone: zone,
            bounds: CGRect(x: 0, y: 0, width: 480, height: 320),
            cornerRadius: cornerRadius,
            label: label,
            showsLabel: showsLabel,
            refused: refused,
            animated: false,
            fills: true,
            companions: companions
        )
    }

    @Test func outlineRendererCachesCompanionsChipAndColors() {
        let renderer = OutlineRenderer()
        let companionRect = CGRect(x: 260, y: 20, width: 200, height: 140)
        let frame = Self.makeFrame(refused: false, companions: [companionRect])

        renderer.update(frame)
        let companionsKey = renderer.appliedCompanionsKey
        let chipKey = renderer.appliedChipKey
        let colorKey = renderer.appliedColorKey
        #expect(companionsKey?.rects == [companionRect])
        #expect(chipKey?.scale == 2)
        #expect(colorKey?.companionCount == 1)
        #expect(!renderer.showsChip)

        // Steady-state repeat preserves cached keys.
        renderer.update(frame)
        renderer.applyTheme()
        #expect(renderer.appliedCompanionsKey == companionsKey)
        #expect(renderer.appliedChipKey == chipKey)
        #expect(renderer.appliedColorKey == colorKey)

        // Refused target shows chip and updates cached keys.
        let refusedFrame = Self.makeFrame(label: "Locked", refused: true, companions: [companionRect])
        renderer.update(refusedFrame)
        #expect(renderer.showsChip)
        #expect(renderer.appliedCompanionsKey?.rects.isEmpty == true)
        #expect(renderer.appliedChipKey != chipKey)

        renderer.hide(animated: false)
        #expect(!renderer.showsChip)
        #expect(renderer.appliedChipKey == nil)
    }

    @Test func edgeGlowRendererReusesClipMaskPathAcrossOriginMoves() {
        let renderer = EdgeGlowRenderer()
        renderer.applyTheme()
        let colorKey = renderer.appliedColorKey
        #expect(colorKey != nil)

        let first = Self.makeFrame(target: CGRect(x: 10, y: 20, width: 200, height: 120), zone: .left)
        renderer.update(first)
        let firstPath = renderer.clipMask.path
        let firstShapeKey = renderer.appliedClipShapeKey
        #expect(firstPath != nil)

        // Pure translation keeps the exact same CGPath object on clipMask.
        let moved = Self.makeFrame(target: CGRect(x: 80, y: 60, width: 200, height: 120), zone: .right)
        renderer.update(moved)
        #expect(renderer.appliedClipShapeKey == firstShapeKey)
        #expect(renderer.clipMask.path === firstPath)

        // Resizing rebuilds clipMask.path and updates ClipShapeKey.
        let resized = Self.makeFrame(target: CGRect(x: 80, y: 60, width: 260, height: 120), zone: .right)
        renderer.update(resized)
        #expect(renderer.appliedClipShapeKey != firstShapeKey)
        #expect(renderer.clipMask.path !== firstPath)
    }

    @Test func dimOthersAndLineRenderersReusePathsAcrossSteadyStateFrames() {
        let dim = DimOthersRenderer()
        let frame = Self.makeFrame()
        dim.applyTheme()
        dim.update(frame)
        let scrimPath = dim.scrim.path
        let outlinePath = dim.outline.path
        #expect(scrimPath != nil)
        #expect(outlinePath != nil)
        dim.update(frame)
        #expect(dim.scrim.path === scrimPath)
        #expect(dim.outline.path === outlinePath)

        let insertion = InsertionLineRenderer()
        insertion.applyTheme()
        insertion.update(frame)
        let tintPath = insertion.tint.path
        let linePath = insertion.line.path
        #expect(tintPath != nil)
        #expect(linePath != nil)
        insertion.update(frame)
        #expect(insertion.tint.path === tintPath)
        #expect(insertion.line.path === linePath)

        let dashed = StrokeRenderer(style: .dashed)
        dashed.applyTheme()
        dashed.update(frame)
        let strokePath = dashed.stroke.path
        let dashKey = dashed.appliedDashKey
        #expect(strokePath != nil)
        #expect(dashKey != nil)
        dashed.update(frame)
        #expect(dashed.stroke.path === strokePath)
        #expect(dashed.appliedDashKey == dashKey)
    }
}
