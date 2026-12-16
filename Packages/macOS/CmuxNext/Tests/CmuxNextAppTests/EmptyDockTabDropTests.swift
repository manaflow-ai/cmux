import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextLayout
import CmuxNextTestSupport
import Foundation
import Testing

extension WindowDockWindowTests {
    @Test func anEmptyDockAcceptsTheFirstTabAcrossItsPage() async throws {
        try await Self.withDocks {
            var tree = Self.tree()
            tree.workspaces[0].screens = []
            let f = try await Fixture(keys: Self.keys, tree: tree)
            defer { f.close() }
            f.services.windows.show(workspaceID: "k1", in: f.state, from: .thisWindow)
            f.controller.dockWorkspace("k0", at: .right)
            f.frame()
            let dock = try #require(f.controller.onScreenContents.first { $0.workspace.id == "k0" })
            let page = try #require(dock.contentView.emptyView as? DockEmptyView)
            let window = try #require(page.window)
            let frame = window.convertToScreen(page.convert(page.visibleRect, to: nil))
            try #require(!frame.isEmpty)
            let target = LayoutTabDropTarget(window: f.controller)
            let before = page.subviews.count
            for y in [frame.minY + 2, frame.midY, frame.maxY - 2] {
                let point = CGPoint(x: frame.midX, y: y)
                let hit = try #require(target.dropHitTest(screenPoint: point, payload: .tab(id: "incoming", sourceStripID: UUID())))
                #expect(hit.kind == .workspace(id: "k0"))
                #expect(hit.highlightFrame == frame)
            }
            target.dropExited()
            #expect(page.subviews.count == before)
            #expect(f.controller.emptyDockTarget(atScreen: CGPoint(x: frame.minX - 10, y: frame.midY)) == nil)
        }
    }
}
