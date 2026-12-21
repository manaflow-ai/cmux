import AppKit
import CmuxNextDesign
@testable import CmuxNextApp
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

    /// A page tool is the web header's pill square (``PaneToolbarHeaderGlyph/side``), not the tab row's
    /// ``Metrics/tabBarControlSide``: the room for `slots` of them.
    private func room(_ slots: Int) -> CGFloat {
        PaneToolbarView.trailingGap + CGFloat(slots) * PaneToolbarHeaderGlyph.side + CGFloat(max(0, slots - 1)) * PaneToolbarView.toolGap
    }

    @Test func toolsFoldBrowserThenTerminalThenChangesThenSessionInfoNeverMore() {
        #expect(shown(at: room(5)).ids == ["inspector", "changes", "terminal", "browser", "chat-menu"])
        #expect(shown(at: room(4)).ids == ["inspector", "changes", "terminal", "chat-menu"])
        #expect(shown(at: room(3)).ids == ["inspector", "changes", "chat-menu"])
        #expect(shown(at: room(2)).ids == ["inspector", "chat-menu"])
        #expect(shown(at: room(1)).ids == ["chat-menu"])
        // With no room at all (a 1 pt bar) More hides rather than draw over the tabs (`PaneToolbarView.layout()`).
        #expect(shown(at: 1).ids == [], "More draws outside a bar with no room")
    }

    /// The folded tools are the ones the chat's "..." lists, in the row's order.
    @Test func foldedToolsAreUnderMore() {
        let (view, _) = shown(at: room(3))
        #expect(view.nativeOverflowItems().map(\.title) == ["Terminal", "Browser"])
    }

    /// Between whole slots the next button in the fold narrows by exactly the overflow, so the row fills its room at
    /// every width and the last button stays on the pane's edge.
    @Test func theEdgeButtonNarrowsPointByPoint() {
        let side = PaneToolbarHeaderGlyph.side, gap = PaneToolbarView.toolGap
        // More keeps its center on the pane's trailing control column, the tab row's square's center.
        let edge = PaneToolbarView.trailingGap - max(0, (Metrics.tabBarControlSide - side) / 2)
        var lastBrowser = side
        for step in stride(from: CGFloat(1), to: side + gap, by: 3) {
            let width = room(5) - step
            let (view, _) = shown(at: width)
            let browser = view.nativeButtons[3], more = view.nativeButtons[4]
            #expect(abs(more.frame.maxX - (width - edge)) < 0.01, "More keeps the trailing slot")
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
        #expect(shown(at: room(2), pins: [pin]).ids == ["splitRight", "chat-menu"])
        #expect(shown(at: room(3), pins: [pin]).ids == ["splitRight", "inspector", "chat-menu"])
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

    @Test func switchingBetweenGuiChatsReusesNativeButtonsInPlace() {
        let bar = PaneToolbarView(frame: NSRect(x: 0, y: 0, width: 320, height: 32))
        let chatATools = [
            PaneTabRowTool(id: "session-info", symbol: "sidebar.right", label: "Session Info", enabled: true, toggled: true),
            PaneTabRowTool(id: "terminal", symbol: "terminal", label: "Terminal", enabled: true, toggled: false),
            PaneTabRowTool(id: "browser", symbol: "globe", label: "Browser", enabled: true, toggled: false),
            PaneTabRowTool(id: "chat-menu", symbol: "ellipsis", label: "Chat Menu", enabled: true, toggled: false),
        ]
        bar.show([], nativeItems: chatATools)
        let firstButtons = bar.nativeButtons
        #expect(firstButtons.count == 4)
        #expect(firstButtons[0].state == .on)

        // Switching to chat B with matching tool slots updates buttons in-place without recreating views.
        let chatBTools = [
            PaneTabRowTool(id: "session-info", symbol: "sidebar.right", label: "Session Info", enabled: true, toggled: false),
            PaneTabRowTool(id: "terminal", symbol: "terminal", label: "Terminal", enabled: true, toggled: true),
            PaneTabRowTool(id: "browser", symbol: "globe", label: "Browser", enabled: true, toggled: false),
            PaneTabRowTool(id: "chat-menu", symbol: "ellipsis", label: "Chat Menu", enabled: true, toggled: false),
        ]
        bar.show([], nativeItems: chatBTools)
        #expect(bar.nativeButtons.count == 4)
        for (a, b) in zip(firstButtons, bar.nativeButtons) {
            #expect(a === b, "matching native buttons should be updated in-place, never unloaded")
        }
        #expect(bar.nativeButtons[0].state == .off)
        #expect(bar.nativeButtons[1].state == .on)
    }

    @Test func paneToolbarCarriesChatToolsWhileAwaitingNextGuiChatPublish() {
        let toolbar = PaneToolbar(registry: { nil })
        let chatTools = [
            PaneTabRowTool(id: "session-info", symbol: "sidebar.right", label: "Session Info", enabled: true, toggled: true),
            PaneTabRowTool(id: "terminal", symbol: "terminal", label: "Terminal", enabled: true, toggled: false),
            PaneTabRowTool(id: "chat-menu", symbol: "ellipsis", label: "Chat Menu", enabled: true, toggled: false),
        ]
        toolbar.update(target: "chat-a", kind: nil, nativeItems: chatTools, nativeEnabled: true, awaitingNativeTools: false)
        let buttonsBefore = toolbar.view.nativeButtons
        #expect(buttonsBefore.count == 3)

        // Switching to chat B before chat B publishes its tools holds the same button slots (disabled, untoggled).
        toolbar.update(target: "chat-b", kind: nil, nativeItems: [], nativeEnabled: true, awaitingNativeTools: true)
        #expect(toolbar.view.nativeButtons.count == 3)
        for (a, b) in zip(buttonsBefore, toolbar.view.nativeButtons) {
            #expect(a === b, "carried buttons stay mounted in-place while next chat loads")
            #expect(b.isEnabled == false)
            #expect(b.state == .off)
        }

        // Once chat B publishes, they re-enable in-place without recreating views.
        toolbar.update(target: "chat-b", kind: nil, nativeItems: chatTools, nativeEnabled: true, awaitingNativeTools: false)
        for (a, b) in zip(buttonsBefore, toolbar.view.nativeButtons) {
            #expect(a === b)
            #expect(b.isEnabled == true)
        }

        // Switching to a browser tab clears native tools cleanly.
        toolbar.update(target: "browser-1", kind: .browser, nativeItems: [], nativeEnabled: false, awaitingNativeTools: false)
        #expect(toolbar.view.nativeButtons.isEmpty)
    }
}
