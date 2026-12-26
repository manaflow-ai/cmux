#if os(iOS)
import Testing
import UIKit
@testable import CmuxMobileModel

/// The app runs on iPad too (TARGETED_DEVICE_FAMILY 1,2), but a Mac that had not approved an iPad told it
/// "Studio hasn't approved this iPhone". Sentences about this device carry an iPad variant in the catalog
/// (as `mobile.device.name` does), which iOS picks by the device's idiom.
@MainActor @Suite struct IPadNamesThisDeviceTests {
    @Test func theRefusalNamesThisDevice() {
        let title = MacWorkspacesRefusal.needsPairing.title(macName: "Studio")
        let message = MacWorkspacesRefusal.needsPairing.message(macName: "Studio")
        if UIDevice.current.userInterfaceIdiom == .pad {
            #expect(title == "Studio hasn't approved this iPad")
            #expect(message.contains("this iPad") && !message.contains("iPhone"))
        } else {
            #expect(title == "Studio hasn't approved this iPhone")
            #expect(message.contains("this iPhone"))
        }
    }
}
#endif
