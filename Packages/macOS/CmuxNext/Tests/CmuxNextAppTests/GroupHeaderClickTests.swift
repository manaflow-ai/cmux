import AppKit
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// Lawrence 2026-10-20: "A plain click on a group header must only expand or collapse it." A
/// click on the name, the chip or the bar toggles the group and opens no editor or menu; the
/// more button and a right-click still open them.
@MainActor @Suite(.serialized, .closesItsWindows) struct GroupHeaderClickTests {
    /// A sidebar in a window with one group, and every intent the list sends.
    final class Harness {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        let sidebar: SidebarView
        let id: GroupID
        private(set) var intents: [SidebarIntent] = []

        init() throws {
            let (sidebar, ids) = try GroupPaletteDefaultTests.sidebar([.blue])
            (self.sidebar, id) = (sidebar, ids[0])
            window.isReleasedWhenClosed = false
            window.contentView?.addSubview(sidebar)
            sidebar.list.reload(animated: false)
            sidebar.layoutSubtreeIfNeeded()
            sidebar.list.model.onIntent = { [unowned self] intent in intents.append(intent) }
        }

        var header: GroupHeaderRowView {
            get throws { try #require(sidebar.list.rowViews[.group(id)] as? GroupHeaderRowView) }
        }

        /// A plain left click at `point` in the header.
        func click(at point: NSPoint) throws {
            let header = try header
            let location = header.convert(point, to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                                           windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                           clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
                if type == .leftMouseDown { sidebar.list.mouseDown(with: event) } else { sidebar.list.mouseUp(with: event) }
            }
        }

        var toggles: Int {
            intents.filter { if case .toggleCollapse(.group(id)) = $0 { true } else { false } }.count
        }
    }

    /// The fold of a click on the name waits out the double-click interval (a double-click
    /// renames in place, `SidebarRenameInPlaceTests`), then runs.
    @Test func aClickOnTheNameOnlyTogglesTheGroup() throws {
        let harness = try Harness()
        defer { harness.sidebar.list.groupEditor.hide(); harness.window.close() }
        let header = try harness.header
        header.layoutSubtreeIfNeeded()
        let name = header.titleFrame
        try harness.click(at: NSPoint(x: name.midX, y: name.midY))
        #expect(harness.toggles == 0, "the name's click folded before the double-click interval ended")
        #expect(harness.sidebar.list.groupNameClick.isWaiting)
        harness.sidebar.list.groupNameClick.flush()
        #expect(!harness.sidebar.list.groupEditor.isVisible, "a plain click on the group's name opened the group editor")
        #expect(harness.toggles == 1, "a plain click on the group's name did not toggle it: \(harness.intents)")
    }

    @Test func aClickOnTheBarTogglesTheGroup() throws {
        let harness = try Harness()
        defer { harness.sidebar.list.groupEditor.hide(); harness.window.close() }
        let header = try harness.header
        header.layoutSubtreeIfNeeded()
        // Between the name and the chevron.
        let x = (header.titleFrame.maxX + (header.debugDisclosure?.frame.minX ?? header.bounds.maxX)) / 2
        try harness.click(at: NSPoint(x: x, y: header.bounds.midY))
        #expect(!harness.sidebar.list.groupEditor.isVisible)
        #expect(harness.toggles == 1, "\(harness.intents)")
    }

    @Test func movingPointerAwayAfterClickingNameFlushesFoldImmediately() throws {
        let harness = try Harness()
        defer { harness.sidebar.list.groupEditor.hide(); harness.window.close() }
        let header = try harness.header
        header.layoutSubtreeIfNeeded()
        let name = header.titleFrame
        let clickPoint = NSPoint(x: name.midX, y: name.midY)
        try harness.click(at: clickPoint)
        #expect(harness.toggles == 0)
        #expect(harness.sidebar.list.groupNameClick.isWaiting)

        // Sub-threshold jitter keeps waiting so double-click rename is not disrupted.
        let jitterLocation = header.convert(NSPoint(x: clickPoint.x + 2, y: clickPoint.y), to: nil)
        let jitter = try #require(NSEvent.mouseEvent(
            with: .mouseMoved, location: jitterLocation, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: harness.window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0
        ))
        harness.sidebar.list.mouseMoved(with: jitter)
        #expect(harness.toggles == 0)
        #expect(harness.sidebar.list.groupNameClick.isWaiting)

        // Moving away past the drag threshold flushes the fold immediately.
        let awayLocation = header.convert(NSPoint(x: clickPoint.x + SidebarPress.dragThreshold + 4, y: clickPoint.y), to: nil)
        let moved = try #require(NSEvent.mouseEvent(
            with: .mouseMoved, location: awayLocation, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: harness.window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0
        ))
        harness.sidebar.list.mouseMoved(with: moved)
        #expect(harness.toggles == 1)
        #expect(!harness.sidebar.list.groupNameClick.isWaiting)
    }

    @Test func lateDoubleClickWithinSystemIntervalRevertsEarlyFoldAndRenames() throws {
        let harness = try Harness()
        defer {
            harness.sidebar.list.inlineRename.end(commit: false)
            harness.sidebar.list.groupEditor.hide()
            harness.window.close()
        }
        let header = try harness.header
        header.layoutSubtreeIfNeeded()
        let name = header.titleFrame
        let location = header.convert(NSPoint(x: name.midX, y: name.midY), to: nil)
        let t0 = ProcessInfo.processInfo.systemUptime
        let down1 = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: location, modifierFlags: [], timestamp: t0,
            windowNumber: harness.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        let up1 = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp, location: location, modifierFlags: [], timestamp: t0 + 0.05,
            windowNumber: harness.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0
        ))
        harness.sidebar.list.mouseDown(with: down1)
        harness.sidebar.list.mouseUp(with: up1)
        // Simulate fast cap expiring (250 ms after click 1, still inside macOS 500 ms double-click interval).
        harness.sidebar.list.groupNameClick.flush(now: t0 + 0.25)
        #expect(harness.toggles == 1)

        // Click 2 arrives at 300 ms: reverts the early fold and enters inline rename.
        let down2 = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: location, modifierFlags: [], timestamp: t0 + 0.30,
            windowNumber: harness.window.windowNumber, context: nil, eventNumber: 0, clickCount: 2, pressure: 1
        ))
        harness.sidebar.list.mouseDown(with: down2)
        #expect(harness.toggles == 2, "late double-click must revert the early fold")
        #expect(harness.sidebar.list.inlineRename.isActive, "late double-click must still open inline rename")
    }

    @Test func slowPressPastFastCapFoldsImmediatelyOnMouseUp() throws {
        let harness = try Harness()
        defer { harness.sidebar.list.groupEditor.hide(); harness.window.close() }
        let header = try harness.header
        header.layoutSubtreeIfNeeded()
        let name = header.titleFrame
        let location = header.convert(NSPoint(x: name.midX, y: name.midY), to: nil)
        let t0 = ProcessInfo.processInfo.systemUptime
        let down = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: location, modifierFlags: [], timestamp: t0,
            windowNumber: harness.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        let up = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp, location: location, modifierFlags: [],
            timestamp: t0 + SidebarGroupNameClick.fastDisambiguationCap + 0.02,
            windowNumber: harness.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0
        ))
        harness.sidebar.list.mouseDown(with: down)
        harness.sidebar.list.mouseUp(with: up)
        #expect(harness.toggles == 1, "a press already past the fast cap must fold immediately on mouse-up")
        #expect(!harness.sidebar.list.groupNameClick.isWaiting)
    }

    @Test func clickingBeforeNameTextFoldsImmediatelyWithoutDelay() throws {
        let harness = try Harness()
        defer { harness.sidebar.list.groupEditor.hide(); harness.window.close() }
        let header = try harness.header
        header.layoutSubtreeIfNeeded()
        let leadingX = max(2, header.name.frame.minX - 4)
        try harness.click(at: NSPoint(x: leadingX, y: header.bounds.midY))
        #expect(harness.toggles == 1, "clicking leading icon/padding before the name text must fold immediately")
        #expect(!harness.sidebar.list.groupNameClick.isWaiting)
    }
}
