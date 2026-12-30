import AppKit
@testable import CmuxNextSidebar
import Testing

@MainActor
@Suite struct SidebarEditBarFastPathTests {
    @Test func cachesLayoutAndPaintKeysAcrossRepeatPasses() {
        _ = NSApplication.shared
        let bar = SidebarEditBar()
        bar.frame = NSRect(x: 0, y: 0, width: 220, height: 36)
        bar.layout()
        let firstLayout = bar.appliedLayoutKey
        #expect(firstLayout != nil)
        let firstAddFrame = bar.add.frame
        let firstDoneFrame = bar.done.frame

        bar.layout()
        #expect(bar.appliedLayoutKey == firstLayout)
        #expect(bar.add.frame == firstAddFrame)
        #expect(bar.done.frame == firstDoneFrame)

        bar.updateLayer()
        let firstPaint = bar.appliedPaintKey
        #expect(firstPaint != nil)
        bar.updateLayer()
        #expect(bar.appliedPaintKey == firstPaint)

        bar.frame = NSRect(x: 0, y: 0, width: 260, height: 36)
        bar.layout()
        #expect(bar.appliedLayoutKey != firstLayout)
        #expect(bar.done.frame.maxX > firstDoneFrame.maxX)
    }
}
