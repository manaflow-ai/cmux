import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
@Suite struct ChromeLabelMetricsFIFOTests {
    @Test func metricsCacheRetainsRecentWidthsAcrossCapOverflow() {
        let label = ChromeLabel(labelWithString: "Command Palette Label")
        var baseline: [CGFloat: LabelText.Metrics] = [:]
        for i in 1...12 {
            let width = CGFloat(80 + i * 10)
            baseline[width] = label.metrics(width: width)
        }
        // Recent widths stay cached and return identical metrics.
        for i in 5...12 {
            let width = CGFloat(80 + i * 10)
            #expect(label.metrics(width: width) == baseline[width])
        }
    }
}
