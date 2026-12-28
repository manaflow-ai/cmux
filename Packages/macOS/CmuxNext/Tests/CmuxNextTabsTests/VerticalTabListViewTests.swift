import AppKit
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// The vertical tab list sends the strip's intents (Leo 2026-10-20): a click selects, Cmd-click adds
/// to the selection, the speaker mutes, a header collapses its group, New Tab opens one, a right-click
/// asks for the strip's menus, and collapsing it reserves the narrow width.
@MainActor @Suite(.serialized, .closesItsWindows) struct VerticalTabListViewTests {
    @MainActor final class Harness {
        let model: TabStripModel
        let list: VerticalTabListView
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
        private(set) var intents: [TabStripIntent] = []
        private(set) var menuTargets: [TabContextTarget] = []

        init() {
            var playing = TabItem(id: TabID("t2"), title: "Music")
            playing.audio = .playing
            model = TabStripModel(tabs: [TabItem(id: TabID("t0"), title: "One"), TabItem(id: TabID("t1"), title: "Two"), playing,
                                         TabItem(id: TabID("g0"), title: "Grouped", groupID: TabGroupID("g"))],
                                  groups: [TabGroupItem(id: TabGroupID("g"), name: "Group", colorToken: .green)],
                                  selectedID: TabID("t0"))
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
            list.contextMenuProvider = { [unowned self] target in
                self.menuTargets.append(target)
                return NSMenu()
            }
        }

        /// A point in window coordinates inside the row of `kind`; `dx` from its leading edge, or its
        /// trailing edge when negative.
        func point(_ kind: VerticalTabListLayout.RowKind, dx: CGFloat = 12) throws -> CGPoint {
            let row = try #require(list.listLayout.rows.first { $0.kind == kind }, "no row \(kind)")
            let frame = list.viewRect(row.frame)
            return list.convert(CGPoint(x: dx >= 0 ? frame.minX + dx : frame.maxX + dx, y: frame.midY), to: nil)
        }

        func event(_ type: NSEvent.EventType, at point: CGPoint, _ modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                            pressure: type == .leftMouseUp ? 0 : 1))
        }

        func click(at point: CGPoint, _ modifiers: NSEvent.ModifierFlags = []) throws {
            list.mouseDown(with: try event(.leftMouseDown, at: point, modifiers))
            list.mouseUp(with: try event(.leftMouseUp, at: point, modifiers))
            list.relayout()
        }
    }

    @Test func clickingARowSelectsItAndCmdClickAddsIt() throws {
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        try harness.click(at: try harness.point(.tab(TabID("t1"))))
        #expect(harness.intents == [.select(TabID("t1"))])
        try harness.click(at: try harness.point(.tab(TabID("t2"))), .command)
        #expect(harness.model.selectedTabIDs == [TabID("t1"), TabID("t2")], "Cmd-click joins the strip's selection")
    }

    @Test func theSpeakerMutesWithoutSelecting() throws {
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        // Hover the row first: the speaker's place follows the close button's.
        let row = try harness.point(.tab(TabID("t2")))
        harness.list.updateHover(at: harness.list.convert(row, from: nil))
        let audioRow = try #require(harness.list.listLayout.rows.first { $0.kind == .tab(TabID("t2")) })
        let speaker = try #require(harness.list.audioFrame(audioRow))
        let at = harness.list.convert(CGPoint(x: speaker.midX, y: harness.list.viewRect(speaker).midY), to: nil)
        try harness.click(at: at)
        #expect(harness.intents == [.toggleAudioMute(TabID("t2"))])
    }

    @Test(arguments: [TabStatus.none, .needsInput, .success, .failure])
    func theHoverCloseReplacesThePaintedStatus(_ status: TabStatus) throws {
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        let id = TabID("t1")
        let index = try #require(harness.model.tabs.firstIndex { $0.id == id })
        let list = harness.list
        let row = try #require(list.listLayout.rows.first { $0.kind == .tab(id) })
        let point = list.convert(try harness.point(row.kind), from: nil)
        let frame = list.viewRect(row.frame)

        // Compare the row with and without the mark under the same pointer. This catches a
        // dot that moves to the favicon corner as well as one that paints behind the cross.
        func image(marked: Bool) throws -> Data {
            harness.model.tabs[index].isUnread = marked && status == .none
            harness.model.tabs[index].status = marked ? status : .none
            list.needsDisplay = true
            list.displayIfNeeded()
            let rep = try #require(list.bitmapImageRepForCachingDisplay(in: frame))
            list.cacheDisplay(in: frame, to: rep)
            return try #require(rep.representation(using: .png, properties: [:]))
        }

        for selected in [false, true] {
            harness.model.selectedID = selected ? id : TabID("t0")
            list.clearHover()
            let resting = try image(marked: true)
            let restingWithoutMark = try image(marked: false)
            #expect(resting != restingWithoutMark)
            list.updateHover(at: point)
            try #require(list.closeFrame(row) != nil)
            let hovered = try image(marked: true)
            let hoveredWithoutMark = try image(marked: false)
            #expect(hovered == hoveredWithoutMark)
            list.clearHover()
            let restored = try image(marked: true)
            #expect(resting == restored)
        }
        harness.model.tabs[index].isClosable = false
        list.updateHover(at: point)
        #expect(list.closeFrame(row) == nil)
        let protected = try image(marked: true)
        let protectedWithoutMark = try image(marked: false)
        #expect(protected != protectedWithoutMark)
    }

    @Test func theHeaderCollapsesItsGroupAndNewTabOpensOne() throws {
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        try harness.click(at: try harness.point(.groupHeader(TabGroupID("g"))))
        try harness.click(at: try harness.point(.newTab))
        #expect(harness.intents == [.toggleGroupCollapsed(TabGroupID("g")), .newTab(after: nil)])
    }

    @Test func rightClicksAskForTheStripsMenus() throws {
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        _ = harness.list.menu(for: try harness.event(.rightMouseDown, at: try harness.point(.tab(TabID("t1")))))
        _ = harness.list.menu(for: try harness.event(.rightMouseDown, at: try harness.point(.groupHeader(TabGroupID("g")))))
        _ = harness.list.menu(for: try harness.event(.rightMouseDown, at: try harness.point(.newTab)))
        _ = harness.list.menu(for: try harness.event(.rightMouseDown, at: harness.list.convert(CGPoint(x: 20, y: 480), to: nil)))
        #expect(harness.menuTargets == [.tab(TabID("t1"), selection: [TabID("t1")]), .group(TabGroupID("g")), .newTabButton, .emptyStrip])
    }

    @Test func collapsingReservesTheNarrowWidthAndHidesTitles() {
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        #expect(harness.list.reservedWidth == VerticalTabListView.expandedWidth)
        harness.list.isCollapsed = true
        #expect(harness.list.reservedWidth == VerticalTabListView.collapsedWidth)
        #expect(harness.list.listLayout.iconsOnly)
        var changes: [Bool] = []
        harness.list.onHoverExpansionChange = { changes.append($0) }
        harness.list.beginHoverExpansion()
        #expect(harness.list.isHoverExpanded && !harness.list.listLayout.iconsOnly, "hovered, it shows titles")
        #expect(harness.list.reservedWidth == VerticalTabListView.collapsedWidth, "hover never changes the reserved width")
        harness.list.endHoverExpansion()
        #expect(changes == [true, false])
    }

    @Test func reorderingPlaysHapticOnEffectiveSlotChangesOnly() throws {
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        var clicks = 0
        harness.list.performReorderHaptic = { _ in clicks += 1 }
        let row0 = try #require(harness.list.listLayout.rows.first { $0.kind == .tab(TabID("t0")) })
        let row1 = try #require(harness.list.listLayout.rows.first { $0.kind == .tab(TabID("t1")) })
        let row2 = try #require(harness.list.listLayout.rows.first { $0.kind == .tab(TabID("t2")) })
        func winPoint(y: CGFloat) -> CGPoint {
            harness.list.convert(CGPoint(x: 20, y: y), to: nil)
        }
        // Start dragging t0 near its top and cross its own midline: still no-op, zero clicks.
        let start = winPoint(y: row0.frame.minY + 4)
        harness.list.mouseDown(with: try harness.event(.leftMouseDown, at: start))
        harness.list.mouseDragged(with: try harness.event(.leftMouseDragged, at: winPoint(y: row0.frame.maxY - 2)))
        #expect(clicks == 0, "crossing dragged tab's own midline should not click")
        // Cross past t1's midline: snaps after t1 -> 1 click.
        harness.list.mouseDragged(with: try harness.event(.leftMouseDragged, at: winPoint(y: row1.frame.maxY - 2)))
        #expect(clicks == 1)
        // Small move within the same drop slot -> still 1 click.
        harness.list.mouseDragged(with: try harness.event(.leftMouseDragged, at: winPoint(y: row2.frame.minY + 2)))
        #expect(clicks == 1)
        // Cross past t2's midline -> 2 clicks.
        harness.list.mouseDragged(with: try harness.event(.leftMouseDragged, at: winPoint(y: row2.frame.maxY - 2)))
        #expect(clicks == 2)
        // Drag back up to home above t1 -> clicks when passing t2 and when snapping back home.
        harness.list.mouseDragged(with: try harness.event(.leftMouseDragged, at: winPoint(y: row1.frame.maxY - 2)))
        #expect(clicks == 3)
        harness.list.mouseDragged(with: try harness.event(.leftMouseDragged, at: winPoint(y: row0.frame.maxY - 2)))
        #expect(clicks == 4)
        // Crossing own midline again at home -> no extra click.
        harness.list.mouseDragged(with: try harness.event(.leftMouseDragged, at: winPoint(y: row0.frame.minY + 4)))
        #expect(clicks == 4)
        harness.list.mouseUp(with: try harness.event(.leftMouseUp, at: winPoint(y: row0.frame.minY + 4)))
        #expect(clicks == 4)
    }

    @Test func hoveringVerticalTabsForwardsToStripOnHoverTabAndClearsOnExitHideAndTabClose() throws {
        let model = TabStripModel(tabs: [TabItem(id: TabID("t0"), title: "One"), TabItem(id: TabID("t1"), title: "Two"),
                                         TabItem(id: TabID("g0"), title: "Grouped", groupID: TabGroupID("g"))],
                                  groups: [TabGroupItem(id: TabGroupID("g"), name: "Group", colorToken: .green)],
                                  selectedID: TabID("t0"))
        let strip = TabStripView(model: model)
        var events: [TabID?] = []
        strip.onHoverTab = { events.append($0) }
        let list = VerticalTabListView(following: strip)
        list.frame = NSRect(x: 0, y: 0, width: VerticalTabListView.expandedWidth, height: 400)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.closeAfterTest() }
        window.contentView = list
        window.orderFrontRegardless()
        list.layoutSubtreeIfNeeded()
        list.relayout()

        func rowPoint(_ kind: VerticalTabListLayout.RowKind, dx: CGFloat = 12) throws -> CGPoint {
            let row = try #require(list.listLayout.rows.first { $0.kind == kind })
            let rect = list.viewRect(row.frame)
            return CGPoint(x: rect.minX + dx, y: rect.midY)
        }

        // Hovering t1 fires once; repeated pointer moves within t1 do not re-fire.
        list.updateHover(at: try rowPoint(.tab(TabID("t1")), dx: 12))
        list.updateHover(at: try rowPoint(.tab(TabID("t1")), dx: 24))
        // Moving onto a non-tab row (group header) clears the hovered tab.
        list.updateHover(at: try rowPoint(.groupHeader(TabGroupID("g"))))
        // Hovering g0 then hiding clears the hovered tab.
        list.updateHover(at: try rowPoint(.tab(TabID("g0"))))
        list.viewDidHide()
        // Hovering t1 then closing t1 shifts rows under the still pointer (now over the group header -> nil).
        list.updateHover(at: try rowPoint(.tab(TabID("t1"))))
        model.tabs.removeAll { $0.id == TabID("t1") }
        list.modelChanged()

        // Selecting an offscreen tab scrolls rows under a still pointer and updates onHoverTab to the newly hovered tab.
        list.frame = NSRect(x: 0, y: 0, width: VerticalTabListView.expandedWidth, height: 120)
        model.groups = []
        model.tabs = (0..<12).map { TabItem(id: TabID("r\($0)"), title: "Row \($0)") }
        model.selectedID = TabID("r0")
        list.modelChanged()
        events.removeAll()
        list.updateHover(at: try rowPoint(.tab(TabID("r1"))))
        #expect(events == [TabID("r1")])
        model.selectedID = TabID("r11")
        list.modelChanged()
        let underPointer = events.last ?? nil
        #expect(underPointer != nil && underPointer != TabID("r1"), "scrolling under a still pointer must re-target onHoverTab")
    }
}
