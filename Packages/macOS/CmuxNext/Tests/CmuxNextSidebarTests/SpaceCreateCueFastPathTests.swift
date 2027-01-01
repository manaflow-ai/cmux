import AppKit
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct SpaceCreateCueFastPathTests {
    @Test func cachesPlaceAndLookKeysAndDisablesImplicitLayerActions() {
        let cue = SpaceCreateCue()
        #expect(cue.layer.actions?["frame"] is NSNull)
        #expect(cue.disc.actions?["position"] is NSNull)
        #expect(cue.glow.actions?["opacity"] is NSNull)

        let look = SpaceCreateCue.Look(
            fill: NSColor.systemBlue.cgColor,
            ink: NSColor.secondaryLabelColor.cgColor,
            full: NSColor.labelColor.cgColor,
            cutout: NSColor.windowBackgroundColor.cgColor,
            glow: NSColor.labelColor.cgColor
        )
        let list = CGRect(x: 0, y: 0, width: 240, height: 500)
        cue.place(list: list, flipped: true, edge: list, look: look)
        let firstKey = cue.appliedPlaceKey
        let firstLook = cue.appliedLook
        #expect(firstKey?.list == list)
        #expect(firstLook == look)

        // Repeat steady-state place keeps cached PlaceKey and Look.
        cue.place(list: list, flipped: true, edge: list, look: look)
        #expect(cue.appliedPlaceKey == firstKey)
        #expect(cue.appliedLook == firstLook)

        // Geometry-only change updates PlaceKey while keeping Look unchanged.
        let wider = CGRect(x: 0, y: 0, width: 280, height: 500)
        cue.place(list: wider, flipped: true, edge: wider, look: look)
        #expect(cue.appliedPlaceKey != firstKey)
        #expect(cue.appliedLook == firstLook)

        // Show fill transitions through full threshold cleanly and handles steady clamped values.
        #expect(cue.show(fill: 0.5) == nil)
        #expect(!cue.isFull)
        #expect(cue.show(fill: 1.0) == .filled)
        #expect(cue.isFull)
        #expect(cue.show(fill: 1.0) == nil)
        #expect(cue.isFull)
    }
}
