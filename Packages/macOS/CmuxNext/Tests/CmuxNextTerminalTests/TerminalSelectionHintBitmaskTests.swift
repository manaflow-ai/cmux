import AppKit
@testable import CmuxNextTerminal
import Testing

@MainActor
@Suite struct TerminalSelectionHintBitmaskTests {
    @Test func keysAndFlagsRoundTripAndStripDeviceSideBitsForClearedModifiers() {
        let rightOption = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | UInt(NX_DEVICERALTKEYMASK) | NSEvent.ModifierFlags.capsLock.rawValue)
        let bits = TerminalSelectionHint.keys(rightOption)
        #expect(bits == (1 << 2))

        // Clearing option strips NX_DEVICERALTKEYMASK while preserving capsLock.
        let cleared = TerminalSelectionHint.flags(0, keeping: rightOption)
        #expect(!cleared.contains(.option))
        #expect(cleared.rawValue & UInt(NX_DEVICERALTKEYMASK) == 0)
        #expect(cleared.contains(.capsLock))

        // Keeping option preserves NX_DEVICERALTKEYMASK and capsLock; adding shift sets shift.
        let withShift = TerminalSelectionHint.flags((1 << 1) | (1 << 2), keeping: rightOption)
        #expect(withShift.contains(.option))
        #expect(withShift.contains(.shift))
        #expect(withShift.contains(.capsLock))
        #expect(withShift.rawValue & UInt(NX_DEVICERALTKEYMASK) != 0)
    }
}
