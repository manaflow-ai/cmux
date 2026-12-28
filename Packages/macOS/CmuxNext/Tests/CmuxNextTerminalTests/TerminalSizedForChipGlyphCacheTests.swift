import AppKit
@testable import CmuxNextTerminal
import Testing

/// ``TerminalSizedForChip/show(_:)`` caches resolved SF Symbol images so live terminal resizes with
/// an unchanged owner symbol do not re-query CoreUI on every grid tick.
@MainActor @Suite struct TerminalSizedForChipGlyphCacheTests {
    @Test func cachesSymbolAcrossContinuousGridResizesAndRequeriesOnSymbolChange() {
        let chip = TerminalSizedForChip()
        var lookups: [String] = []
        let phoneIcon = NSImage(size: NSSize(width: 10, height: 10))
        let lockIcon = NSImage(size: NSSize(width: 10, height: 10))
        chip.resolveSymbol = { name in
            lookups.append(name)
            return name == "iphone" ? phoneIcon : lockIcon
        }

        chip.show(TerminalSizedFor(deviceName: "iPhone", deviceKind: "iphone", sameDevice: false,
                                   grid: TerminalGridSize(columns: 54, rows: 44), symbol: "iphone"))
        chip.show(TerminalSizedFor(deviceName: "iPhone", deviceKind: "iphone", sameDevice: false,
                                   grid: TerminalGridSize(columns: 55, rows: 44), symbol: "iphone"))
        chip.show(TerminalSizedFor(deviceName: "iPhone", deviceKind: "iphone", sameDevice: false,
                                   grid: TerminalGridSize(columns: 56, rows: 45), symbol: "iphone"))
        #expect(lookups == ["iphone"])

        chip.show(TerminalSizedFor(deviceName: nil, deviceKind: nil, sameDevice: false,
                                   grid: TerminalGridSize(columns: 80, rows: 24), fixedSize: true, symbol: "lock"))
        chip.show(TerminalSizedFor(deviceName: nil, deviceKind: nil, sameDevice: false,
                                   grid: TerminalGridSize(columns: 82, rows: 24), fixedSize: true, symbol: "lock"))
        #expect(lookups == ["iphone", "lock"])
    }

    @Test func cachesFallbackGenericSymbolWithoutCachingMissingPrimarySymbol() {
        let chip = TerminalSizedForChip()
        var lookups: [String] = []
        let genericIcon = NSImage(size: NSSize(width: 10, height: 10))
        chip.resolveSymbol = { name in
            lookups.append(name)
            return name == TerminalSizedFor.genericSymbol ? genericIcon : nil
        }

        let state = TerminalSizedFor(deviceName: "Unknown", deviceKind: "unknown", sameDevice: false,
                                     grid: TerminalGridSize(columns: 60, rows: 20), symbol: "missing.device")
        chip.show(state)
        chip.show(state)
        #expect(lookups == ["missing.device", TerminalSizedFor.genericSymbol, "missing.device"])
    }
}
