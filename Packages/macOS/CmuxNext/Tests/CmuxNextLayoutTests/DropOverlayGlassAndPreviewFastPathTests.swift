import AppKit
import CmuxNextDesign
@testable import CmuxNextLayout
import Foundation
import Testing

@MainActor @Suite struct DropOverlayGlassAndPreviewFastPathTests {
    private static func makeFrame(
        target: CGRect = CGRect(x: 20, y: 20, width: 240, height: 140),
        region: CGRect = CGRect(x: 0, y: 0, width: 480, height: 320),
        zone: DropOverlayZone = .left,
        cornerRadius: CGFloat = 8,
        label: String = "Split Left"
    ) -> DropOverlayFrame {
        DropOverlayFrame(
            target: target,
            finalTarget: target,
            region: region,
            zone: zone,
            bounds: CGRect(x: 0, y: 0, width: 480, height: 320),
            cornerRadius: cornerRadius,
            label: label,
            showsLabel: true
        )
    }

    @Test func glassOutlineReusesRingPathAcrossOriginMoves() {
        let renderer = GlassOutlineRenderer(material: .opaque)
        renderer.applyTheme()
        let firstInk = renderer.appliedLabelColor
        #expect(firstInk != nil)

        let first = Self.makeFrame(target: CGRect(x: 10, y: 15, width: 220, height: 130))
        renderer.update(first)
        let firstPath = renderer.ring.path
        let firstKey = renderer.appliedRingShapeKey
        #expect(firstPath != nil)

        // Origin-only translation keeps the exact same ring CGPath.
        let moved = Self.makeFrame(target: CGRect(x: 90, y: 65, width: 220, height: 130))
        renderer.update(moved)
        #expect(renderer.appliedRingShapeKey == firstKey)
        #expect(renderer.ring.path === firstPath)

        // Resizing rebuilds the ring path.
        let resized = Self.makeFrame(target: CGRect(x: 90, y: 65, width: 280, height: 130))
        renderer.update(resized)
        #expect(renderer.appliedRingShapeKey != firstKey)
        #expect(renderer.ring.path !== firstPath)
    }

    @Test func insetCardSplitPreviewAndTabGhostReusePathsAndColorKeys() {
        let frame = Self.makeFrame()

        let inset = InsetCardRenderer(material: .opaque)
        inset.applyTheme()
        let insetColor = inset.appliedColorKey
        inset.update(frame)
        let insetPath = inset.tint.path
        #expect(insetColor != nil)
        #expect(insetPath != nil)
        inset.update(frame)
        inset.applyTheme()
        #expect(inset.tint.path === insetPath)
        #expect(inset.appliedColorKey == insetColor)

        let split = SplitPreviewRenderer(material: .opaque)
        split.applyTheme()
        let splitColor = split.appliedColorKey
        split.update(frame)
        let existingPath = split.existing.path
        #expect(splitColor != nil)
        #expect(existingPath != nil)
        split.update(frame)
        split.applyTheme()
        #expect(split.existing.path === existingPath)
        #expect(split.appliedColorKey == splitColor)

        let ghost = TabGhostRenderer(material: .opaque)
        ghost.applyTheme()
        let ghostColor = ghost.appliedColorKey
        ghost.update(frame)
        let ghostPath = ghost.tint.path
        #expect(ghostColor != nil)
        #expect(ghostPath != nil)
        ghost.update(frame)
        ghost.applyTheme()
        #expect(ghost.tint.path === ghostPath)
        #expect(ghost.appliedColorKey == ghostColor)
    }
}
