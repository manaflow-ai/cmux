import AppKit
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// Control-click on macOS opens a context menu rather than activating, selecting, or closing a tab.
@MainActor @Suite(.serialized, .closesItsWindows) struct TabControlClickTests {
    private static func mouse(_ type: NSEvent.EventType, at point: CGPoint, in window: NSWindow,
                              modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers,
                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil,
                                        eventNumber: 0, clickCount: 1, pressure: 1))
    }

    @Test func tabStripControlClickDoesNotSelectTab() throws {
        _ = NSApplication.shared
        let model = TabStripModel(tabs: [TabItem(id: TabID("t0"), title: "One"), TabItem(id: TabID("t1"), title: "Two")],
                                  selectedID: TabID("t0"))
        var intents: [TabStripIntent] = []
        model.intentHandler = { intents.append($0) }
        let strip = TabStripView(model: model)
        strip.dragsWindowFromEmptySpace = false
        strip.contextMenuProvider = { _ in nil }
        strip.frame = NSRect(x: 0, y: 0, width: 600, height: TabStripView.preferredHeight)
        let window = NSWindow(contentRect: strip.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = strip
        strip.layoutSubtreeIfNeeded()

        let cell = try #require(strip.cells[TabID("t1")])
        let pt = strip.convert(strip.convert(CGPoint(x: cell.frame.midX, y: cell.frame.midY), from: strip.tabsClip), to: nil)
        strip.mouseDown(with: try Self.mouse(.leftMouseDown, at: pt, in: window, modifiers: [.control]))
        strip.mouseUp(with: try Self.mouse(.leftMouseUp, at: pt, in: window, modifiers: [.control]))

        #expect(intents.isEmpty, "Control-click must not select or mutate the tab")
        #expect(model.selectedID == TabID("t0"))
    }

    @Test func verticalTabListControlClickDoesNotSelectTab() throws {
        _ = NSApplication.shared
        let model = TabStripModel(tabs: [TabItem(id: TabID("t0"), title: "One"), TabItem(id: TabID("t1"), title: "Two")],
                                  selectedID: TabID("t0"))
        var intents: [TabStripIntent] = []
        model.intentHandler = { intents.append($0) }
        let list = VerticalTabListView(model: model)
        list.contextMenuProvider = { _ in nil }
        list.frame = NSRect(x: 0, y: 0, width: VerticalTabListView.expandedWidth, height: 400)
        let window = NSWindow(contentRect: list.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = list
        list.layoutSubtreeIfNeeded()
        list.relayout()

        let row = try #require(list.listLayout.rows.first { $0.kind == .tab(TabID("t1")) })
        let frame = list.viewRect(row.frame)
        let pt = list.convert(CGPoint(x: frame.midX, y: frame.midY), to: nil)
        list.mouseDown(with: try Self.mouse(.leftMouseDown, at: pt, in: window, modifiers: [.control]))
        list.mouseUp(with: try Self.mouse(.leftMouseUp, at: pt, in: window, modifiers: [.control]))

        #expect(intents.isEmpty, "Control-click on vertical tab must not select or mutate it")
        #expect(model.selectedID == TabID("t0"))

        // Plain click at the same point confirms the coordinate hits t1.
        list.mouseDown(with: try Self.mouse(.leftMouseDown, at: pt, in: window))
        list.mouseUp(with: try Self.mouse(.leftMouseUp, at: pt, in: window))
        #expect(intents == [.select(TabID("t1"))])
    }
}
