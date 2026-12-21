import AppKit
@testable import CmuxNextApp
import Testing

/// An open collapsed band that has settled is wholly present even when its full width moved after the open (its
/// glyphs measure at their first draw, a density change): 320 of 321 pt read 0.9969 and left the band faded and short
/// of its Forward button (the failing run behind CornerHoverBandTests).
@MainActor struct CollapsedBandRevealPresenceTests {
    @Test func aSettledOpenBandWhoseFullWidthMovedIsWhollyPresent() {
        var width: CGFloat = 320
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let band = CollapsedBandReveal()
        band.fullWidth = { width }
        band.install(in: root)
        band.setSidebarHidden(true)
        band.setEngaged(true)
        root.layoutSubtreeIfNeeded()
        #expect(band.isOpen)
        #expect(!band.lastChangeAnimated)
        #expect(band.presence == 1)
        // The band's width moves after the open: the driver still rests at the width the open went to.
        width = 321
        #expect(band.driver.frame.width == 320)
        #expect(band.presence == 1)
    }

    @Test func aClosedBandIsNotPresentAndAWidthFarFromTheOpenOneIsPartial() {
        var width: CGFloat = 300
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let band = CollapsedBandReveal()
        band.fullWidth = { width }
        band.install(in: root)
        root.layoutSubtreeIfNeeded()
        #expect(band.presence == 0)
        band.setSidebarHidden(true)
        band.setEngaged(true)
        root.layoutSubtreeIfNeeded()
        width = 600
        #expect(band.presence == 0.5)
    }
}
