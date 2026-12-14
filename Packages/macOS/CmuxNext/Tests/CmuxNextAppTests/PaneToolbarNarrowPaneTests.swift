import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import Testing

/// A narrow pane folds the chat's tools into its "..." before its tabs lose their titles (Leo 2026-12-14: "what if we
/// had the terminal/browser icon, maybe even session info, gradually shrink into the ellipsis at narrower widths?").
@MainActor @Suite struct PaneToolbarNarrowPaneTests {
    private static let chatTools = [
        PaneTabRowTool(id: "inspector", symbol: "view.list.short", label: "Session Info"),
        PaneTabRowTool(id: "changes", symbol: "plusminus", label: "Changes"),
        PaneTabRowTool(id: "terminal", symbol: "terminal", label: "Terminal"),
        PaneTabRowTool(id: "browser", symbol: "globe", label: "Browser"),
        PaneTabRowTool(id: "chat-menu", symbol: "action.more.vertical", label: "Chat menu",
                       menu: [PaneTabRowMenuItem(id: "rename", label: "Rename")]),
    ]

    private func toolbar() -> PaneToolbarView {
        let view = PaneToolbarView(frame: NSRect(x: 0, y: 0, width: 400, height: 30))
        view.show(nativeItems: Self.chatTools)
        return view
    }

    /// The bar in a pane `width` wide beside tabs whose readable floor is `floor`, laid out as the pane lays it.
    private func shown(_ view: PaneToolbarView, pane width: CGFloat, floor: CGFloat) -> [String] {
        let cap = PaneToolbarView.cap(width: width, tabsFloor: floor, keep: view.unfoldableWidth)
        view.frame.size.width = view.tabRowWidth(fitting: cap)
        view.layoutSubtreeIfNeeded()
        return zip(Self.chatTools.map(\.id), view.nativeButtons).filter { !$0.1.isHidden }.map(\.0)
    }

    @Test func capLeavesTheTabsTheirFloorButKeepsTheMenu() {
        #expect(PaneToolbarView.cap(width: 400, tabsFloor: 0, keep: 30) == 200)
        #expect(PaneToolbarView.cap(width: 400, tabsFloor: 330, keep: 30) == 70)
        #expect(PaneToolbarView.cap(width: 400, tabsFloor: 390, keep: 30) == 30, "the \"...\" always stays")
        #expect(PaneToolbarView.cap(width: 40, tabsFloor: 390, keep: 30) == 20, "never past half the pane")
    }

    @Test func narrowingFoldsBrowserThenTerminalThenChangesThenSessionInfoNeverMore() {
        let view = toolbar(), floor: CGFloat = 300
        var order: [String] = [], last = Self.chatTools.map(\.id)
        for width in stride(from: CGFloat(700), through: 280, by: -1) {
            let ids = shown(view, pane: width, floor: floor)
            #expect(ids.contains("chat-menu"), "the \"...\" never folds (\(width) pt)")
            #expect(Set(ids).isSubset(of: Set(last)), "a narrower pane never brings a button back (\(width) pt)")
            order += last.filter { !ids.contains($0) }
            last = ids
        }
        #expect(order == ["browser", "terminal", "changes", "inspector"])
    }

    @Test func sameWidthSameRowAndWideningNeverFolds() {
        // The plan reads the pane's width and the tabs' count, never its own last answer: the same width gives the same
        // row whichever way the divider came, and a wider pane never folds more.
        let view = toolbar(), floor: CGFloat = 300
        var previous = shown(view, pane: 380, floor: floor)
        for width in stride(from: CGFloat(380), through: 520, by: 0.5) {
            let ids = shown(view, pane: width, floor: floor)
            #expect(ids.count >= previous.count, "widening to \(width) pt folded a button")
            #expect(shown(view, pane: width - 0.5, floor: floor) == shown(view, pane: width - 0.5, floor: floor))
            previous = ids
        }
        let down = shown(view, pane: 431, floor: floor)
        _ = shown(view, pane: 600, floor: floor)
        #expect(shown(view, pane: 431, floor: floor) == down)
    }

    @Test func aStripNotYetLaidOutStillKeepsItsTabsReadable() {
        // The ui-proof shot of PR 83014 showed every icon beside tabs cut to "Kunlun": the floor read a layout result
        // that a strip has only once it lays out in a window. It reads the model now.
        let tabs = ["a", "b", "c", "d"].map { TabItem(id: TabID($0), title: $0) }
        let strip = TabStripView(model: TabStripModel(tabs: tabs, selectedID: TabID("a")))
        #expect(strip.readableFloor >= CGFloat(TabStripView.readableTabCount) * min(strip.metrics.maxTabWidth, TabStripView.readableTabWidth))
        let view = toolbar()
        view.strip = strip
        let narrow = view.paneWidth(in: 300, sharing: true)
        #expect(narrow <= view.unfoldableWidth + 0.5, "a 300 pt pane folds every tool but the \"...\" (\(narrow) pt)")
    }

    @Test func foldedToolsAreReportedInRowOrderForTheMenu() {
        let view = toolbar()
        let two = PaneToolbarView.trailingGap + 2 * Metrics.tabBarControlSide + PaneToolbarView.toolGap
        view.frame.size.width = two
        view.layoutSubtreeIfNeeded()
        #expect(view.foldedNativeToolIDs == ["changes", "terminal", "browser"])
        view.frame.size.width = 400
        view.layoutSubtreeIfNeeded()
        #expect(view.foldedNativeToolIDs.isEmpty)
    }
}
