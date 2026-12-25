import AppKit
@testable import CmuxNextApp
import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// An open collapsed band that has settled is wholly present, though its driver is not exactly as wide as the band:
/// Auto Layout puts the driver on the display's pixel grid (80 pt for an 80.25 pt band at 1x), and the band's width can
/// move after the open (its glyphs measure at their first draw, a density change). Both read 0.9969 and left the band
/// faded and short of its Forward button. Motion is reduced, so an open lands in its own turn.
@MainActor @Suite(.closesItsWindows, .serialized) struct CollapsedBandRevealPresenceTests {
    /// A window that reports `scale`, as a display of that density does.
    private final class ScaledWindow: NSWindow {
        var scale: CGFloat = 2
        override var backingScaleFactor: CGFloat { scale }
    }

    private func withReducedMotion(_ body: () throws -> Void) rethrows {
        let saved = Motion.reduceMotionOverride
        defer { Motion.reduceMotionOverride = saved }
        Motion.reduceMotionOverride = true
        try body()
    }

    /// A band installed in `root` over a hidden sidebar, as wide as `width` says.
    private func band(in root: NSView, width: @escaping () -> CGFloat) -> CollapsedBandReveal {
        let band = CollapsedBandReveal()
        band.fullWidth = width
        band.install(in: root)
        band.setSidebarHidden(true)
        return band
    }

    @Test(arguments: [(1, 80.25), (2, 80.25), (1, 80.5), (2, 80.5), (1, 80.75), (2, 80.75)] as [(CGFloat, CGFloat)])
    func anOpenBandOfAFractionalWidthIsWhollyPresent(scale: CGFloat, width: CGFloat) {
        withReducedMotion {
            let window = ScaledWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.borderless],
                                      backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.scale = scale
            defer { window.close() }
            let root = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
            window.contentView = root
            let band = band(in: root) { width }
            band.setEngaged(true)
            root.layoutSubtreeIfNeeded()
            print("collapsed-band: scale \(scale), \(band.widths)")
            #expect(band.presence == 1, "\(band.widths)")
            band.setSidebarHidden(false)
        }
    }

    @Test func aSettledOpenBandWhoseFullWidthMovedIsWhollyPresent() {
        withReducedMotion {
            var width: CGFloat = 320
            let root = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
            let band = band(in: root) { width }
            band.setEngaged(true)
            root.layoutSubtreeIfNeeded()
            #expect(band.isOpen)
            #expect(!band.lastChangeAnimated)
            #expect(band.presence == 1)
            // The band's width moves after the open: the driver still rests at the width the open went to.
            width = 321
            #expect(band.driver.frame.width == 320)
            #expect(band.presence == 1, "\(band.widths)")
        }
    }

    @Test func aClosedBandIsNotPresentAndADriverShortOfTheOpenWidthIsPartial() {
        withReducedMotion {
            let root = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
            let band = band(in: root) { 600 }
            root.layoutSubtreeIfNeeded()
            #expect(band.presence == 0)
            band.setEngaged(true)
            root.layoutSubtreeIfNeeded()
            #expect(band.presence == 1)
            // Halfway through an open: the driver is not yet at the width the open went to.
            band.driver.setFrameSize(NSSize(width: 300, height: 0))
            #expect(band.presence == 0.5)
        }
    }
}

extension CollapsedBandReveal {
    /// The two widths the open share is made of.
    var widths: String { "the driver is \(driver.frame.width) pt wide, the open band \(fullWidth()) pt" }
}
