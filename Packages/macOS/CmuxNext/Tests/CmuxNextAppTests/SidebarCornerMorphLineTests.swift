import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor
struct SidebarCornerMorphLineTests {
    @Test func cornerMorphSuppressesAndRestoresAConfiguredRestingBorder() {
        let handle = SidebarResizeHandle(frame: NSRect(x: 0, y: 0, width: 8, height: 240))
        handle.restingLineWidth = 1
        #expect(handle.isLineVisible)
        #expect(handle.resolvedLineFrame.minY == 0)

        handle.setHovered(true)
        #expect(handle.glow.state == .hovered)

        handle.lineSuppressed = true
        #expect(!handle.isLineVisible)
        #expect(handle.resolvedLineFrame.minY == handle.bounds.height)
        #expect(handle.glow.state == .rest)
        #expect(handle.layer?.sublayers?.compactMap { $0 as? WallpaperRimLayer }.first?.suppressed == true)

        handle.lineSuppressed = false
        #expect(handle.isLineVisible)
        #expect(handle.resolvedLineFrame.minY == 0)
        #expect(handle.glow.state == .hovered)
        #expect(handle.layer?.sublayers?.compactMap { $0 as? WallpaperRimLayer }.first?.suppressed == false)
    }
}
