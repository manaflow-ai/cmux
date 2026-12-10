#if os(iOS)
import CoreGraphics
import Testing
@testable import CmuxMobileBrowserStream

/// The simulator tab's swipe up and its room above the keyboard.
@Suite struct SimulatorGestureTests {
    /// A finger down in the home indicator's strip starts on the screen's very edge, so iOS takes the
    /// swipe up (home, unlock, the App Switcher when held); higher up a touch stays where it lands.
    @Test func aFingerInTheBottomStripStartsOnTheEdge() {
        #expect(SimulatorStreamView.edgeSnapped(CGPoint(x: 0.5, y: 0.98)) == CGPoint(x: 0.5, y: 1))
        #expect(SimulatorStreamView.edgeSnapped(CGPoint(x: 0.3, y: 0.9)) == CGPoint(x: 0.3, y: 0.9))
    }

    /// With the keyboard up the screen ends above the accessory bar riding on it, not under the keyboard.
    @Test func theScreenFitsAboveTheKeyboard() {
        #expect(StreamedSimulatorPage.bottomInset(rest: 90, keyboard: 0) == 90)
        #expect(StreamedSimulatorPage.bottomInset(rest: 90, keyboard: 336) == 336 + StreamedSimulatorAccessory.height)
    }
}
#endif
