import AppKit
@testable import CmuxNextSidebar
import Testing

/// Verifies ``WorkspaceTabHoverCardView`` and ``WorkspaceTabHoverCardRow`` preserve stable subview
/// frames across repeated layout passes and avoid redundant relayout/reconfigure churn.
@MainActor @Suite struct WorkspaceTabHoverCardFastPathTests {
    @Test func hoverCardListAndRowsKeepStableFramesOnRepeatedLayout() {
        let tabs = [
            SidebarTab(id: TabID("t1"), title: "Terminal", kind: .terminal, subtitle: "~/Projects/cmux"),
            SidebarTab(id: TabID("t2"), title: "GitHub PR", kind: .browser, subtitle: "github.com/manaflow-ai/cmux"),
        ]
        let list = WorkspaceTabHoverCardView(style: .standard)
        list.frame = NSRect(x: 0, y: 0, width: 320, height: 140)
        list.configure(title: "Workspace", tabs: tabs)
        list.layout()
        let firstListSize = list.intrinsicContentSize
        let firstRowFrames = list.rowViews.map(\.frame)
        let firstRowChildFrames = list.rowViews.map { $0.subviews.map(\.frame) }

        // Repeat layout at identical bounds keeps row and child frames identical.
        list.layout()
        #expect(list.intrinsicContentSize == firstListSize)
        #expect(list.rowViews.map(\.frame) == firstRowFrames)
        #expect(list.rowViews.map { $0.subviews.map(\.frame) } == firstRowChildFrames)

        // Repeat configure with identical tabs keeps layout geometry stable.
        list.configure(title: "Workspace", tabs: tabs)
        list.layout()
        #expect(list.rowViews.map(\.frame) == firstRowFrames)
    }
}
