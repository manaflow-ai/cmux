import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Testing

@MainActor @Suite(.serialized, .closesItsWindows) struct CEFDevToolsWindowCacheTests {
    @Test func adoptsSameHostWithoutDetachingAndReparentsNewHost() {
        _ = NSApplication.shared
        let window = CEFDevToolsWindow(frame: CGRect(x: 100, y: 100, width: 640, height: 420))
        defer { window.close() }

        final class TrackingHostView: NSView {
            var windowMoveCount = 0
            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                windowMoveCount += 1
            }
        }

        let hostA = TrackingHostView(frame: .zero)
        window.adopt(hostA)
        #expect(window.reparentCount == 1)
        let movesAfterFirstAdopt = hostA.windowMoveCount

        // Re-adopting the already-attached host keeps it mounted (zero detach/reattach churn).
        window.adopt(hostA)
        window.adopt(hostA)
        #expect(window.reparentCount == 1)
        #expect(hostA.windowMoveCount == movesAfterFirstAdopt)

        // Adopting a different host reparents cleanly.
        let hostB = TrackingHostView(frame: .zero)
        window.adopt(hostB)
        #expect(window.reparentCount == 2)
    }
}
