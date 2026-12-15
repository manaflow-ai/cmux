import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import Testing

/// The pane's native top right buttons fold as the web header's did, in the same layout pass as a divider or pane
/// resize (Leo 2026-12-08: "get them to resize and move faster and be more responsive when i move the dividers"):
/// Browser, then Terminal, then the panel toggle, never the chat's "..."; the person's pinned buttons last (#77345).
@MainActor @Suite struct PaneToolbarFoldOrderTests {
    private static let chatTools = [
        PaneTabRowTool(id: "inspector", symbol: "view.list.short", label: "Session Info"),
        PaneTabRowTool(id: "changes", symbol: "plusminus", label: "Changes"),
        PaneTabRowTool(id: "terminal", symbol: "terminal", label: "Terminal"),
        PaneTabRowTool(id: "browser", symbol: "globe", label: "Browser"),
        PaneTabRowTool(id: "chat-menu", symbol: "action.more.vertical", label: "Chat menu",
                       menu: [PaneTabRowMenuItem(id: "rename", label: "Rename")]),
    ]

    private func shown(at width: CGFloat, pins: [PaneToolbarItem] = []) -> (view: PaneToolbarView, ids: [String]) {
        let view = PaneToolbarView(frame: NSRect(x: 0, y: 0, width: width, height: 30))
        view.show(pins, nativeItems: Self.chatTools)
        view.layoutSubtreeIfNeeded()
        let ids = zip(pins.map(\.id) + Self.chatTools.map(\.id), view.buttons + view.nativeButtons)
            .filter { !$0.1.isHidden }.map(\.0)
        return (view, ids)
    }

    /// A page tool's square, smaller than the tab row's (``PaneToolbarHeaderGlyph/side``); a pin keeps the row's.
    private var tool: CGFloat { PaneToolbarHeaderGlyph.side }

    /// The width that fits `slots` page tools and `pins` pinned buttons.
    private func room(_ slots: Int, pins: Int = 0) -> CGFloat {
        PaneToolbarView.trailingGap + CGFloat(slots) * tool + CGFloat(pins) * Metrics.tabBarControlSide
            + CGFloat(max(0, slots + pins - 1)) * PaneToolbarView.toolGap
    }

    /// The trailing page tool keeps its center on the pane's trailing control column (``PaneToolbarHeaderGlyph/nudge``).
    private func trailingEdge(_ width: CGFloat) -> CGFloat {
        width - PaneToolbarView.trailingGap + max(0, (Metrics.tabBarControlSide - tool) / 2)
    }

    @Test func toolsFoldBrowserThenTerminalThenChangesThenSessionInfoNeverMore() {
        #expect(shown(at: room(5)).ids == ["inspector", "changes", "terminal", "browser", "chat-menu"])
        #expect(shown(at: room(4)).ids == ["inspector", "changes", "terminal", "chat-menu"])
        #expect(shown(at: room(3)).ids == ["inspector", "changes", "chat-menu"])
        #expect(shown(at: room(2)).ids == ["inspector", "chat-menu"])
        #expect(shown(at: room(1)).ids == ["chat-menu"])
        #expect(shown(at: 1).view.nativeButtons.allSatisfy { $0.isHidden || $0.frame.minX >= 0 },
                "with no room at all a button hides rather than draw outside the pane")
    }

    /// The folded tools are the ones the chat's "..." lists, in the row's order.
    @Test func foldedToolsAreUnderMore() {
        let (view, _) = shown(at: room(3))
        #expect(view.nativeOverflowItems().map(\.title) == ["Terminal", "Browser"])
    }

    /// Between whole slots the next button in the fold narrows by exactly the overflow, so the row fills its room at
    /// every width and the last button stays on the pane's edge.
    @Test func theEdgeButtonNarrowsPointByPoint() {
        let side = tool, gap = PaneToolbarView.toolGap
        var lastBrowser = side
        for step in stride(from: CGFloat(1), to: side + gap, by: 3) {
            let width = room(5) - step
            let (view, _) = shown(at: width)
            let browser = view.nativeButtons[3], more = view.nativeButtons[4]
            #expect(abs(more.frame.maxX - trailingEdge(width)) < 0.01, "More keeps the trailing slot")
            if !browser.isHidden {
                #expect(browser.frame.width <= lastBrowser)
                lastBrowser = browser.frame.width
            }
            #expect(view.nativeButtons[0...2].allSatisfy { !$0.isHidden && $0.frame.width == side })
            #expect(view.tabRowWidth(fitting: width) <= width)
        }
    }

    /// Pins fold after every chat tool but More.
    @Test func pinnedButtonsFoldLast() {
        let pin = PaneToolbarItem(id: "splitRight", title: "Split Right", symbol: "square.split.2x1", shortcut: nil)
        #expect(shown(at: room(1, pins: 1), pins: [pin]).ids == ["splitRight", "chat-menu"])
        #expect(shown(at: room(2, pins: 1), pins: [pin]).ids == ["splitRight", "inspector", "chat-menu"])
        #expect(shown(at: room(1), pins: [pin]).ids == ["chat-menu"])
    }

    @Test func planIsExactAtEveryWidth() {
        let widths: [CGFloat] = [24, 24, 24, 24]
        for room in stride(from: CGFloat(0), through: 110, by: 0.5) {
            let plan = PaneToolbarView.foldPlan(widths: widths, order: [3, 2, 1], gap: 2, fixed: 0, room: room)
            let natural: CGFloat = 24 * 4 + 2 * 3
            if room >= natural { #expect(plan.folded.isEmpty && plan.shrinking == nil) }
            else if plan.folded.count < 3 { #expect(abs(plan.drawnWidth - room) < 0.25) }
            #expect(!plan.folded.contains(0), "an item outside the order never folds")
        }
    }
}
