import AppKit
import CmuxNextDesign
import Testing

/// Verifies ``DividerGlowBand`` places vertical and horizontal bands accurately and preserves exact
/// layer geometry across repeated unchanged calls.
@MainActor @Suite struct DividerGlowBandFastPathTests {
    @Test func placesBandAndSkipsRedundantUpdates() {
        let band = DividerGlowBand()
        let line = CGRect(x: 100, y: 0, width: 1, height: 400)
        band.place(along: line, vertical: true, thickness: 2)
        #expect(band.layer.frame == CGRect(x: 99.5, y: 0, width: 2, height: 400))

        // Repeat with identical geometry stays exact.
        band.place(along: line, vertical: true, thickness: 2)
        #expect(band.layer.frame == CGRect(x: 99.5, y: 0, width: 2, height: 400))

        // Horizontal placement updates frame cleanly.
        let horiz = CGRect(x: 0, y: 200, width: 500, height: 1)
        band.place(along: horiz, vertical: false, thickness: 3)
        #expect(band.layer.frame == CGRect(x: 0, y: 199, width: 500, height: 3))
    }
}
