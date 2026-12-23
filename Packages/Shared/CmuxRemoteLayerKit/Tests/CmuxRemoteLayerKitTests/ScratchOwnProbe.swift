import AppKit
@testable import CmuxRemoteLayerKit
import Testing

final class KeyWindow: NSWindow { override var canBecomeKey: Bool { true } }

@MainActor @Suite("Scratch own window probe") struct OwnWindowProbeScratchTests {
    /// The same views, menu and requests in an app of its own: a plain application and window, none of the SDK.
    @Test func theProbe() async throws {
        let app = NSApplication.shared, probe = MenuProbe()
        app.setActivationPolicy(.accessory)
        RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated {
            let window = KeyWindow(contentRect: NSRect(x: 100, y: 100, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.makeKeyAndOrderFront(nil)
            app.activate()
            probe.own = window
            print("PROBE own window, application \(NSStringFromClass(object_getClass(NSApp)!))")
            probe.begin()
            app.run()
        } }
        try await Task.sleep(for: .seconds(400))
        withExtendedLifetime(probe) {}
    }
}
