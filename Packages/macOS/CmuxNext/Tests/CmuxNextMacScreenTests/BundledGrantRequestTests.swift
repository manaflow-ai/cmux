@testable import CmuxNextMacScreen
import Testing

/// Allow Bluetooth in a build without cmux Remote (every fleet DEV build, NIGHTLY, Release) asked the bundled helper
/// for Accessibility (2026-12-12, `iphone-use-preview6`): `requestBundledGrant` read anything but Screen Recording as
/// Accessibility. Bluetooth is asked by the Computer Use worker when the HID link starts.
@Suite struct BundledGrantRequestTests {
    @Test func onlyTheHelpersOwnGrantsRunItsRequestCommand() {
        #expect(MacScreenHelper.bundledGrantIsScreenRecording("screen-recording") == true)
        #expect(MacScreenHelper.bundledGrantIsScreenRecording("accessibility") == false)
        #expect(MacScreenHelper.bundledGrantIsScreenRecording("bluetooth") == nil)
        #expect(MacScreenHelper.bundledGrantIsScreenRecording("camera") == nil)
    }
}
