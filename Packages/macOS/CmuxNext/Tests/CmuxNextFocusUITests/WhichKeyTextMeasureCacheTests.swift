import AppKit
@testable import CmuxNextFocusUI
import Testing

/// ``WhichKeyView`` caches `(text, font)` measurements across `update`, `size(fitting:)`, and
/// `draw(_:)` so keycaps and titles are not re-measured repeatedly.
@MainActor @Suite struct WhichKeyTextMeasureCacheTests {
    @Test func cachesMeasurementsAcrossUpdateAndRepeatedSizingPasses() {
        let view = WhichKeyView(frame: .zero)
        var measured: [String] = []
        view.measureTextSize = { text, _ in
            measured.append(text)
            return NSSize(width: CGFloat(text.count * 7), height: 14)
        }

        let rows = [
            WhichKeyRow(key: "n", title: "New Tab", isEnabled: true),
            WhichKeyRow(key: "w", title: "Close Tab", isEnabled: true),
        ]
        view.update(prefix: ["⌘", "K"], rows: rows)
        let firstSize = view.size(fitting: 600)
        let secondSize = view.size(fitting: 600)
        #expect(firstSize == secondSize)

        let afterFirstSizing = measured.count
        _ = view.size(fitting: 480)
        _ = view.size(fitting: 360)
        #expect(measured.count == afterFirstSizing)

        // Updating with the same prefix and rows reuses every cached measurement.
        view.update(prefix: ["⌘", "K"], rows: rows)
        _ = view.size(fitting: 600)
        #expect(measured.count == afterFirstSizing)
    }
}
