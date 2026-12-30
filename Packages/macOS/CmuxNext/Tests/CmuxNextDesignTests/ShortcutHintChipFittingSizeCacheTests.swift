import AppKit
@testable import CmuxNextDesign
import Testing

/// ``ShortcutHintChipView/fittingSize`` caches CoreText size measurements per `(text, size, font)`.
@MainActor @Suite struct ShortcutHintChipFittingSizeCacheTests {
    @Test func cachesFittingSizeAndInvalidatesOnTextOrSizeChange() {
        let chip = ShortcutHintChipView()
        var measurements: [String] = []
        chip.measureTextSize = { text, _ in
            measurements.append(text)
            return NSSize(width: CGFloat(text.count * 6), height: 12)
        }

        chip.text = "1"
        let first = chip.fittingSize
        let second = chip.fittingSize
        #expect(first == second)
        #expect(measurements == ["1"])

        chip.text = "12"
        let wider = chip.fittingSize
        let widerAgain = chip.fittingSize
        #expect(wider == widerAgain)
        #expect(wider.width > first.width)
        #expect(measurements == ["1", "12"])

        chip.size = .titlebarTight
        let tight = chip.fittingSize
        let tightAgain = chip.fittingSize
        #expect(tight == tightAgain)
        #expect(measurements == ["1", "12", "12"])
    }
}
