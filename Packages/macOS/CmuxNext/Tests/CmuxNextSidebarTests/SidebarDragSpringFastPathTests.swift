import AppKit
@testable import CmuxNextSidebar
import Testing

@MainActor
struct SidebarDragSpringFastPathTests {
    private final class FrameTrackingView: NSView {
        var frameWriteCount = 0

        override var frame: NSRect {
            get { super.frame }
            set {
                frameWriteCount += 1
                super.frame = newValue
            }
        }
    }

    @Test func batchMoveSkipsAnimatorWritesWhenFramesAlreadyMatch() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 200))
        let rowA = FrameTrackingView(frame: NSRect(x: 0, y: 0, width: 240, height: 32))
        let rowB = FrameTrackingView(frame: NSRect(x: 0, y: 32, width: 240, height: 32))
        host.addSubview(rowA)
        host.addSubview(rowB)
        let beforeA = rowA.frameWriteCount
        let beforeB = rowB.frameWriteCount

        SidebarDragSpring.move([(rowA, rowA.frame), (rowB, rowB.frame)], in: host)
        #expect(rowA.frameWriteCount == beforeA)
        #expect(rowB.frameWriteCount == beforeB)

        let nextB = NSRect(x: 0, y: 64, width: 240, height: 32)
        SidebarDragSpring.move([(rowA, rowA.frame), (rowB, nextB)], in: host)
        #expect(rowA.frameWriteCount == beforeA)
        #expect(rowB.frame == nextB)
    }
}
