import AppKit
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

@MainActor @Suite(.serialized, .closesItsWindows) struct VerticalTabDragCancellationTests {
    @MainActor final class Harness {
        let model: TabStripModel
        let list: VerticalTabListView
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
        private(set) var intents: [TabStripIntent] = []

        init() {
            window.isReleasedWhenClosed = false
            model = TabStripModel(
                tabs: [TabItem(id: TabID("t0"), title: "One"), TabItem(id: TabID("t1"), title: "Two"), TabItem(id: TabID("t2"), title: "Three")],
                selectedID: TabID("t0")
            )
            list = VerticalTabListView(model: model)
            list.frame = NSRect(x: 0, y: 0, width: VerticalTabListView.expandedWidth, height: 500)
            window.contentView = list
            window.orderFrontRegardless()
            list.layoutSubtreeIfNeeded()
            list.relayout()
            model.intentHandler = { [unowned self] intent in
                self.intents.append(intent)
                if case .select(let id) = intent { self.model.selectedID = id }
            }
        }

        func point(_ kind: VerticalTabListLayout.RowKind) throws -> CGPoint {
            let row = try #require(list.listLayout.rows.first { $0.kind == kind })
            let frame = list.viewRect(row.frame)
            return list.convert(CGPoint(x: frame.midX, y: frame.midY), to: nil)
        }

        func mouse(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                            pressure: type == .leftMouseUp ? 0 : 1))
        }

        func startDrag(from source: TabID, over target: TabID) throws {
            let start = try point(.tab(source))
            let over = try point(.tab(target))
            list.mouseDown(with: try mouse(.leftMouseDown, at: start))
            list.mouseDragged(with: try mouse(.leftMouseDragged, at: over))
            try #require(list.drag != nil, "drag did not start")
        }
    }

    @Test func escapeCancelsActiveDragWithoutReorderingAndUnblocksHover() throws {
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        try harness.startDrag(from: TabID("t0"), over: TabID("t2"))
        #expect(harness.list.dragGuard.localMonitor != nil)
        #expect(harness.list.dragGuard.followedWindow === harness.window)

        let esc = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                windowNumber: harness.window.windowNumber, context: nil,
                                                characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                                isARepeat: false, keyCode: 53))
        #expect(harness.list.dragGuard.handle(esc) == nil, "Escape must be consumed while cancelling a drag")
        #expect(harness.list.drag == nil)
        #expect(harness.list.press == nil)
        #expect(harness.list.dragGuard.localMonitor == nil)
        #expect(harness.list.dragGuard.followedWindow == nil)
        #expect(!harness.intents.contains(where: { if case .reorder = $0 { return true }; return false }))

        // Hover is unblocked immediately after cancellation.
        let p = try harness.point(.tab(TabID("t1")))
        harness.list.updateHover(at: harness.list.convert(p, from: nil))
        #expect(harness.list.hovered == .tab(TabID("t1")))
    }

    @Test func appDeactivationCancelsActiveDragEvenWhileButtonRemainsPressed() throws {
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        harness.list.dragGuard.leftButtonIsDown = { true }
        harness.list.dragGuard.isAppActive = { false }
        try harness.startDrag(from: TabID("t0"), over: TabID("t2"))
        #expect(harness.list.dragGuard.followedWindow === harness.window)

        harness.list.dragGuard.keyFamilyChanged(inactive: true)
        #expect(harness.list.drag == nil && harness.list.press == nil)
        #expect(harness.list.dragGuard.followedWindow == nil)
        #expect(!harness.intents.contains(where: { if case .reorder = $0 { return true }; return false }))
    }

    @Test func globalOrOrphanedMouseUpCancelsStuckDrag() throws {
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        harness.list.dragGuard.leftButtonIsDown = { false }

        try harness.startDrag(from: TabID("t0"), over: TabID("t2"))
        harness.list.dragGuard.handleGlobalMouseUp()
        #expect(harness.list.drag == nil && harness.list.press == nil)
        #expect(harness.list.dragGuard.localMonitor == nil)

        // Orphaned local mouseUp (never delivered to list.mouseUp) clears on cancelIfUnresolved.
        try harness.startDrag(from: TabID("t0"), over: TabID("t2"))
        harness.list.dragGuard.cancelIfUnresolved()
        #expect(harness.list.drag == nil && harness.list.press == nil)
    }

    @Test func normalDragAndMouseUpStillCommitsReorder() throws {
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        try harness.startDrag(from: TabID("t0"), over: TabID("t2"))
        let dropPoint = try harness.point(.tab(TabID("t2")))
        harness.list.mouseUp(with: try harness.mouse(.leftMouseUp, at: dropPoint))
        #expect(harness.list.drag == nil && harness.list.press == nil)
        #expect(harness.list.dragGuard.localMonitor == nil)
        #expect(harness.intents.contains(where: { if case .reorder = $0 { return true }; return false }))
    }

    @Test func hidingOrDetachingViewCancelsActiveDrag() throws {
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        try harness.startDrag(from: TabID("t0"), over: TabID("t2"))
        harness.list.viewDidHide()
        #expect(harness.list.drag == nil && harness.list.press == nil)
        #expect(harness.list.dragGuard.localMonitor == nil)
    }
}
