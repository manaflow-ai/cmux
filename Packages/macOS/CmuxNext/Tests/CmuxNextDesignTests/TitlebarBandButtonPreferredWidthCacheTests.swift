import AppKit
@testable import CmuxNextDesign
import Testing

/// ``TitlebarBandButton/preferredWidth`` caches measured text widths per `(text, font)` so
/// repeated toolbar layout passes avoid redundant CoreText measurements.
@MainActor @Suite struct TitlebarBandButtonPreferredWidthCacheTests {
    @Test func cachesPreferredWidthUntilTextChanges() {
        let button = TitlebarBandButton(symbol: "plus", text: "New")
        var measurements: [String] = []
        button.measureTextWidth = { text, _ in
            measurements.append(text)
            return CGFloat(text.count * 8)
        }

        let first = button.preferredWidth
        let second = button.preferredWidth
        #expect(first == second)
        #expect(measurements == ["New"])

        button.text = "Share"
        let wider = button.preferredWidth
        let widerAgain = button.preferredWidth
        #expect(wider == widerAgain)
        #expect(wider > first)
        #expect(measurements == ["New", "Share"])
    }

    @Test func emptyOrNilTextSkipsMeasurement() {
        let button = TitlebarBandButton(symbol: "plus")
        var measurements = 0
        button.measureTextWidth = { _, _ in
            measurements += 1
            return 20
        }

        _ = button.preferredWidth
        button.text = ""
        _ = button.preferredWidth
        #expect(measurements == 0)
    }
}
