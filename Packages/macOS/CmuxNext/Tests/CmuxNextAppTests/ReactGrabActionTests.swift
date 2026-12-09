import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import Testing

/// Toggle React Grab stays a working action until the app FFI re-pin takes it out of the catalog: it
/// toggles Annotate Page, which took over react-grab's hover and menu.
@MainActor @Suite(.serialized)
struct ReactGrabActionTests {
    @Test func toggleReactGrabIsAvailable() {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        #expect(services.registry.unavailableReason(for: "toggleReactGrab") == nil)
    }
}
