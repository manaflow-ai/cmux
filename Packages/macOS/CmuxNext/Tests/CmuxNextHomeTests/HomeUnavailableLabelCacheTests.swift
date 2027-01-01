import AppKit
@testable import CmuxNextHome
import Testing

@Suite("HomeUnavailableLabel cache")
@MainActor
struct HomeUnavailableLabelCacheTests {
    @Test func cachesMeasurementAcrossSameWidthAndReMeasuresOnWidthOrTextChange() {
        let label = HomeUnavailableLabel.make("Home requires a newer daemon.")
        label.isHidden = false

        label.place(in: NSRect(x: 0, y: 0, width: 400, height: 300))
        #expect(label.measures == 1)

        label.place(in: NSRect(x: 0, y: 0, width: 400, height: 300))
        #expect(label.measures == 1)

        label.place(in: NSRect(x: 0, y: 0, width: 400, height: 420))
        #expect(label.measures == 1)
        #expect(abs(label.frame.midY - 210) < 0.5)

        label.place(in: NSRect(x: 0, y: 0, width: 280, height: 420))
        #expect(label.measures == 2)

        label.stringValue = "Updated unavailability notice."
        label.place(in: NSRect(x: 0, y: 0, width: 280, height: 420))
        #expect(label.measures == 3)
    }
}
