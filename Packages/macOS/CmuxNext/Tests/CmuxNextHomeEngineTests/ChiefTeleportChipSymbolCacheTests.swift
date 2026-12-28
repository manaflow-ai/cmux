import AppKit
@testable import CmuxNextHomeEngine
import Testing

/// ``ChiefTeleportChip`` caches resolved SF Symbol images per `(name, scale, pointSize)` across
/// repeat `show()` refreshes and style switches without permanently caching `nil` misses.
@MainActor @Suite struct ChiefTeleportChipSymbolCacheTests {
    @Test func cachesSymbolsAcrossStyleSwitchesAndDoesNotCacheNilMisses() {
        let model = ChiefTeleportModel(showing: .thisMac, phase: .idle, destinations: [])
        let chip = ChiefTeleportChip(model: model, style: .plain)
        var lookups: [String] = []
        var allowFieldChevron = false
        let icon = NSImage(size: NSSize(width: 12, height: 12))
        chip.resolveSymbol = { name, _, _ in
            lookups.append(name)
            if name == "chevron.up.chevron.down" { return allowFieldChevron ? icon : nil }
            return icon
        }

        // First switch to .field misses on chevron.up.chevron.down (returns nil -> not cached).
        chip.style = .field
        #expect(lookups == ["chevron.up.chevron.down"])

        // Back to .plain reuses the already-cached chevron.down and glyph symbols.
        chip.style = .plain
        #expect(lookups == ["chevron.up.chevron.down"])

        // Once available, switching to .field resolves once and caches for future toggles.
        allowFieldChevron = true
        chip.style = .field
        chip.style = .plain
        chip.style = .field
        chip.show()
        #expect(lookups == ["chevron.up.chevron.down", "chevron.up.chevron.down"])
    }
}
