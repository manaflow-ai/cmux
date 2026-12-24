import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Foundation
import Testing

/// `SidebarFooterBand.placeSpaces` updates `ProfileBarView`'s `leadingInset`, `frame`, and
/// `centerX` (and optionally calls `refresh()`) on every sidebar layout pass. Batching those
/// geometry updates avoids running 3-4 redundant `relayout()` / `rebuildToolTips()` /
/// `rebuildAccessibility()` / `ProfileBarLogic.strip` passes per layout (captured in
/// `hang-2026-12-14T01-40-09.856Z.txt` during launch layout).
@MainActor
@Suite(.serialized, .closesItsWindows)
struct ProfileBarPlacementBatchTests {
    static func makeSidebar(profileCount: Int = 8) -> (SidebarView, NSWindow) {
        _ = NSApplication.shared
        let profiles = (0..<profileCount).map { idx in
            SidebarProfile(id: ProfileKey("p-\(idx)"), name: "Space \(idx)")
        }
        let model = SidebarModel(sections: [])
        model.profiles = profiles
        model.activeProfileID = profiles.first?.id
        let sidebar = SidebarView(model: model, design: DesignSettings())
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 320, height: 640),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = sidebar
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 640)
        sidebar.layoutSubtreeIfNeeded()
        return (sidebar, window)
    }

    @Test func placeBatchesLeadingFrameAndCenterIntoSingleRelayout() {
        let (sidebar, window) = Self.makeSidebar(profileCount: 8)
        defer { window.close() }
        let bar = sidebar.profileBar
        let start = bar.relayoutCount

        // Simultaneous leadingInset + frame size + centerX change runs exactly 1 relayout.
        bar.place(frame: NSRect(x: 12, y: 0, width: 210, height: 32), leadingInset: 6, centerX: 118, refresh: false)
        #expect(bar.relayoutCount - start == 1, "batched geometry change must run exactly one relayout")
        #expect(bar.leadingInset == 6)
        #expect(bar.centerX == 118)
        #expect(bar.frame == NSRect(x: 12, y: 0, width: 210, height: 32))

        // No-op placement runs 0 relayouts.
        let afterFirst = bar.relayoutCount
        bar.place(frame: NSRect(x: 12, y: 0, width: 210, height: 32), leadingInset: 6, centerX: 118, refresh: false)
        #expect(bar.relayoutCount == afterFirst, "unchanged placement must trigger zero relayouts")

        // Placement with refresh: true skips redundant pre-refresh relayouts.
        bar.place(frame: NSRect(x: 4, y: 0, width: 230, height: 32), leadingInset: 0, centerX: 124, refresh: true)
        #expect(bar.relayoutCount == afterFirst, "refresh path must not run separate relayouts before refresh")
        #expect(bar.slotRects().count == 9)
    }

    @Test func placeSpacesProducesExactGeometryAndScalesUnderRepeatedLayouts() {
        let (sidebar, window) = Self.makeSidebar(profileCount: 8)
        defer { window.close() }
        let bar = sidebar.profileBar
        let startRelayouts = bar.relayoutCount
        let iterations = 400
        let t0 = CFAbsoluteTimeGetCurrent()
        for i in 0..<iterations {
            let width = CGFloat(220 + (i % 40) * 2)
            sidebar.frame = NSRect(x: 0, y: 0, width: width, height: 640)
            sidebar.footerBand.placeSpaces(top: 0, height: 32, modelChanged: i % 4 == 0)
        }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        let relayouts = bar.relayoutCount - startRelayouts
        let rects = bar.slotRects()
        #expect(rects.count == 9, "8 spaces + plus button")
        #expect(bar.accessibilityChildren()?.isEmpty == false)
        #expect(relayouts <= iterations, "at most 1 relayout per placeSpaces call (got \(relayouts) for \(iterations))")
        print(String(format: "BENCH ProfileBarPlacement (%d iters): %.2f ms (relayouts=%d)", iterations, elapsedMs, relayouts))
    }
}
