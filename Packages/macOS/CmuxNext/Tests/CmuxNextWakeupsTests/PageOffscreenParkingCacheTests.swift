import AppKit
@testable import CmuxNextWakeups
import Testing

@MainActor @Suite struct PageOffscreenParkingCacheTests {
    @Test func skipsRedundantFrameWritesAndSubtreeLayoutWhenCleanAndRelayoutsOnDirtyDescendant() {
        _ = NSApplication.shared
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        let parking = PageOffscreenParking()
        let page = NSView(frame: .zero)
        let nested = NSView(frame: .zero)
        page.addSubview(nested)
        parking.addSubview(page)
        host.addSubview(parking)

        let targetSize = NSSize(width: 800, height: 600)
        parking.fit(to: targetSize)
        #expect(parking.frameWriteCount == 1)
        #expect(parking.layoutPassCount == 1)
        #expect(parking.counts.fits == 1)
        #expect(parking.counts.resizes == 1)

        // Repeated fit with unchanged size and clean subtree skips both frame writes and layoutSubtreeIfNeeded.
        parking.fit(to: targetSize)
        parking.fit(to: targetSize)
        #expect(parking.frameWriteCount == 1)
        #expect(parking.layoutPassCount == 1)
        #expect(parking.counts.fits == 3)
        #expect(parking.counts.resizes == 1)

        // Marking a nested descendant dirty still runs layoutSubtreeIfNeeded without rewriting parking.frame.
        nested.needsLayout = true
        parking.fit(to: targetSize)
        #expect(parking.frameWriteCount == 1)
        #expect(parking.layoutPassCount == 2)

        // Resizing to a new size writes frame and lays out again.
        parking.fit(to: NSSize(width: 960, height: 640))
        #expect(parking.frameWriteCount == 2)
        #expect(parking.layoutPassCount == 3)
        #expect(parking.counts.resizes == 2)
    }
}
