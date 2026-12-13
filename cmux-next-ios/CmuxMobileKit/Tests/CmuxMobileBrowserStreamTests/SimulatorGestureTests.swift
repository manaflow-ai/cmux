#if os(iOS)
import CoreGraphics
import Testing
@testable import CmuxMobileBrowserStream

/// The simulator tab's room above the keyboard (the swipe up's edge snap is the Mac's, `PhoneEdgeSnap`).
@Suite struct SimulatorGestureTests {
    /// With the keyboard up the screen ends above the accessory bar riding on it, not under the keyboard.
    @Test func theScreenFitsAboveTheKeyboard() {
        #expect(StreamedSimulatorPage.bottomInset(rest: 90, keyboard: 0) == 90)
        #expect(StreamedSimulatorPage.bottomInset(rest: 90, keyboard: 336) == 336 + StreamedSimulatorAccessory.height)
    }
}
#endif
