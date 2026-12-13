import AppKit
@testable import CmuxNextSidebar
import Testing

@MainActor
struct SidebarCornerMorphLineTests {
    @Test func cornerMorphSuppressesAndRestoresAConfiguredRestingBorder() {
        let handle = SidebarResizeHandle(frame: NSRect(x: 0, y: 0, width: 8, height: 240))
        handle.restingLineWidth = 1
        #expect(handle.isLineVisible)
        #expect(handle.resolvedLineFrame.minY == 0)

        handle.lineSuppressed = true
        #expect(!handle.isLineVisible)
        #expect(handle.resolvedLineFrame.minY == handle.bounds.height)

        handle.lineSuppressed = false
        #expect(handle.isLineVisible)
        #expect(handle.resolvedLineFrame.minY == 0)
    }
}
