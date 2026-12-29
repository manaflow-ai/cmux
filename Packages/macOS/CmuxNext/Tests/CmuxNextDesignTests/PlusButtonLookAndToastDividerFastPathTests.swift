import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct PlusButtonLookAndToastDividerFastPathTests {
    @Test func plusButtonLookCachesPaintStateAndRestoresLayerDrift() throws {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
        let look = PlusButtonLook(host: host)

        look.refresh(animated: false)
        let resting = try #require(look.appliedPaintState)
        #expect(look.fillLayer.backgroundColor == resting.fillColor)
        #expect(look.glyphLayer.strokeColor == resting.strokeColor)
        #expect(look.glyphLayer.lineWidth == resting.lineWidth)

        // Repeat refresh keeps paint state stable.
        look.refresh(animated: false)
        #expect(look.appliedPaintState == resting)

        // External layer drift is repaired on next refresh().
        look.glyphLayer.strokeColor = nil
        look.refresh(animated: false)
        #expect(look.glyphLayer.strokeColor == resting.strokeColor)

        // Hover state updates fill and ink cleanly.
        look.apply(.init(hovering: true), animated: false)
        let hovered = try #require(look.appliedPaintState)
        #expect(hovered != resting)
        #expect(look.fillLayer.backgroundColor == hovered.fillColor)
        #expect(look.glyphLayer.strokeColor == hovered.strokeColor)
    }

    @Test func toastDividerCachesBackgroundColorAndRestoresLayerDrift() throws {
        let rt = ReduceTransparency(system: { false }, changes: NotificationCenter())
        let divider = CmuxToastDivider(reduceTransparency: rt)

        divider.updateLayer()
        let color = try #require(divider.appliedBackgroundColor)
        #expect(divider.layer?.backgroundColor == color)

        divider.updateLayer()
        #expect(divider.appliedBackgroundColor == color)

        divider.layer?.backgroundColor = nil
        divider.updateLayer()
        #expect(divider.layer?.backgroundColor == color)
    }
}
