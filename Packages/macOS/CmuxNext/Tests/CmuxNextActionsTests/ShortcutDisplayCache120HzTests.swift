@testable import CmuxNextActions
import Foundation
import Observation
import Testing

@MainActor
@Suite struct ShortcutDisplayCache120HzTests {
    private static func percentiles(_ samplesNs: [Double]) -> (p50: Double, p95: Double, p99: Double, max: Double) {
        let sorted = samplesNs.sorted()
        func at(_ p: Double) -> Double {
            let idx = min(sorted.count - 1, Int(Double(sorted.count - 1) * p))
            return sorted[idx] / 1_000_000.0
        }
        return (at(0.50), at(0.95), at(0.99), (sorted.last ?? 0) / 1_000_000.0)
    }

    @Test func cachedShortcutDisplayInvalidatesOnOverridesAndPreservesObservation() throws {
        let registry = ActionRegistry.standard()
        let id = try #require(registry.descriptors.map(\.id).first { registry.shortcutDisplay(for: $0) != nil })
        let initial = registry.shortcutDisplay(for: id)
        #expect(registry.shortcutDisplay(for: id) == initial)

        // Cached hit still registers Observation tracking so override edits notify observers.
        nonisolated(unsafe) var observed = false
        withObservationTracking {
            _ = registry.shortcutDisplay(for: id)
        } onChange: {
            observed = true
        }
        registry.setShortcutOverride(Shortcut("k", modifiers: [.command, .option, .control]), for: id)
        #expect(observed)
        #expect(registry.shortcutDisplay(for: id) == "⌃⌥⌘K")

        // Chord override replaces display text and invalidates cache.
        let chord = ShortcutChord(Shortcut("j", modifiers: .command), Shortcut("x"))
        registry.setChordOverride(chord, for: id)
        #expect(registry.shortcutDisplay(for: id) == registry.shortcutDisplay(chord, for: id))
        #expect(registry.shortcutDisplay(for: id) != "⌃⌥⌘K")

        // Unbinding returns nil and caches nil accurately.
        registry.setShortcutOverride(nil, for: id)
        #expect(registry.shortcutDisplay(for: id) == nil)
        #expect(registry.shortcutDisplay(for: id) == nil)
    }

    @Test func cachedShortcutDisplayStaysWellWithin120HzBudget() {
        let registry = ActionRegistry.standard()
        let ids = registry.descriptors.map(\.id)
        let builtIns = Array(ids.prefix(30))
        for id in ids { _ = registry.shortcutDisplay(for: id) }

        let clock = ContinuousClock()
        var builtInSamples: [Double] = []
        builtInSamples.reserveCapacity(120)
        for _ in 0..<120 {
            let d = clock.measure {
                for id in builtIns { _ = registry.shortcutDisplay(for: id) }
            }
            builtInSamples.append(Double(d.components.seconds) * 1e9 + Double(d.components.attoseconds) / 1e9)
        }
        let b = Self.percentiles(builtInSamples)

        var catalogSamples: [Double] = []
        catalogSamples.reserveCapacity(30)
        for _ in 0..<30 {
            let d = clock.measure {
                for id in ids { _ = registry.shortcutDisplay(for: id) }
            }
            catalogSamples.append(Double(d.components.seconds) * 1e9 + Double(d.components.attoseconds) / 1e9)
        }
        let c = Self.percentiles(catalogSamples)

        print(String(format: "AFTER shortcut_display_30_builtins (catalog=%d): p50=%.4f p95=%.4f p99=%.4f max=%.4f ms", ids.count, b.p50, b.p95, b.p99, b.max))
        print(String(format: "AFTER shortcut_display_full_catalog (catalog=%d): p50=%.4f p95=%.4f p99=%.4f max=%.4f ms", ids.count, c.p50, c.p95, c.p99, c.max))

        #expect(b.p95 < 0.05, "30 built-in shortcutDisplay reads p95=\(b.p95) ms")
        #expect(c.p95 < 2.0, "full catalog shortcutDisplay reads p95=\(c.p95) ms")
    }
}
