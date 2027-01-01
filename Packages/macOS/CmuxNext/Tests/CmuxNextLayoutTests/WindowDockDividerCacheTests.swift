import AppKit
@testable import CmuxNextLayout
import Testing

@MainActor
@Suite(.serialized)
struct WindowDockDividerCacheTests {
    private final class CountingView: NSView {
        var frameWrites = 0
        override var frame: NSRect {
            didSet { frameWrites += 1 }
        }
    }

    @Test func arrangeSkipsRedundantWorkspaceAndDividerFrameWrites() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 600))
        let stage = CountingView(frame: .zero)
        let dock = CountingView(frame: .zero)
        let views: [String: NSView] = ["stage": stage, "dock": dock]

        let placement = WindowFrameGeometry.Placement(
            stage: CGRect(x: 0, y: 0, width: 700, height: 600),
            docks: [WindowFrameGeometry.PlacedDock(
                workspace: "dock",
                edge: .right,
                frame: CGRect(x: 708, y: 0, width: 292, height: 600),
                floating: false
            )]
        )

        placement.arrange(views, stageID: "stage", stageFrames: nil, host: host, gap: 8, availableWidth: 1000) { _, _ in }
        #expect(stage.frameWrites == 1)
        #expect(dock.frameWrites == 1)
        let divider = host.subviews.first { $0.identifier == NSUserInterfaceItemIdentifier("cmux.window.rightDock.divider") }
        #expect(divider != nil)
        let initialDividerFrame = divider?.frame

        // Repeat arrange at identical placement performs zero frame writes on unchanged views.
        placement.arrange(views, stageID: "stage", stageFrames: nil, host: host, gap: 8, availableWidth: 1000) { _, _ in }
        #expect(stage.frameWrites == 1)
        #expect(dock.frameWrites == 1)
        #expect(divider?.frame == initialDividerFrame)

        // External frame drift on stage or divider is detected and repaired.
        stage.frame = .zero
        divider?.frame = .zero
        placement.arrange(views, stageID: "stage", stageFrames: nil, host: host, gap: 8, availableWidth: 1000) { _, _ in }
        #expect(stage.frameWrites == 3)
        #expect(dock.frameWrites == 1)
        #expect(divider?.frame == initialDividerFrame)
    }
}
