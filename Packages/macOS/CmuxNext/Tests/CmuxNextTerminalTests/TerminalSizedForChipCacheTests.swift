import AppKit
@testable import CmuxNextTerminal
import Testing

@MainActor
struct TerminalSizedForChipCacheTests {
    @Test func skipsRedundantShowAndLayoutUntilStateOrBoundsChange() {
        let chip = TerminalSizedForChip()
        chip.frame = NSRect(x: 0, y: 0, width: 96, height: 24)

        let stateA = TerminalSizedFor(
            deviceName: "iPhone",
            deviceKind: "iphone",
            sameDevice: false,
            grid: TerminalGridSize(columns: 54, rows: 44),
            symbol: "iphone"
        )
        let stateB = TerminalSizedFor(
            deviceName: "iPhone",
            deviceKind: "iphone",
            sameDevice: false,
            grid: TerminalGridSize(columns: 60, rows: 44),
            symbol: "iphone"
        )

        chip.show(stateA)
        #expect(chip.showApplyCount == 1)

        chip.show(stateA)
        #expect(chip.showApplyCount == 1)

        chip.show(stateB)
        #expect(chip.showApplyCount == 2)

        chip.show(nil)
        #expect(chip.showApplyCount == 3)

        chip.show(nil)
        #expect(chip.showApplyCount == 3)

        chip.layout()
        #expect(chip.layoutApplyCount == 1)

        chip.layout()
        #expect(chip.layoutApplyCount == 1)

        chip.frame = NSRect(x: 0, y: 0, width: 112, height: 24)
        chip.layout()
        #expect(chip.layoutApplyCount == 2)
    }
}
