import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing
import CmuxNextWakeupsTestSupport

/// Lawrence 2026-10-19 (u3320): "If I open a card, move my mouse over, and start scrolling, the
/// card just disappears." A wheel scroll with the pointer on the shown workspace card belongs to
/// the card: it stays, and the scroll never reaches the sidebar under it. A scroll off the card
/// still ends it, as before.
@MainActor @Suite(.serialized, .closesItsWindows) struct WorkspaceHoverCardScrollTests {
    private static func sidebar(clock: ManualClock) -> (SidebarListView, NSWindow, HoverCardCoordinator, [SidebarRow]) {
        _ = NSApplication.shared
        let workspaces = (1...3).map {
            SidebarWorkspace(id: WorkspaceID("ws-\($0)"), title: "workspace-\($0)", directory: "~/Projects/site-\($0)", branch: "main")
        }
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: workspaces.map { .workspace($0) })],
                                 activeWorkspaceID: nil)
        let list = SidebarListView(model: model)
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 240, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let coordinator = HoverCardCoordinator(clock: clock)
        coordinator.appIsActive = { true }
        coordinator.mouseButtonDown = { false }
        coordinator.windowNumberAt = { [weak window] _ in window?.windowNumber }
        coordinator.pointerLocation = { .zero }
        list.hoverCards = coordinator
        window.contentView = list
        list.frame = NSRect(x: 0, y: 0, width: 240, height: 600)
        window.orderFrontRegardless()
        list.reload(animated: false)
        let rows = list.displayed.rows.filter { if case .workspace = $0.key { true } else { false } }
        return (list, window, coordinator, rows)
    }

    private static func settle(until done: @escaping () -> Bool) async throws {
        for _ in 0..<20 { await Task.yield() }
        for _ in 0..<500 where !done() { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// Ends the card and waits out its fade before the window goes: a fade that finishes after
    /// its parent window is released crashed the test process on the fleet (2cc91dfc4b6e).
    static func tearDown(_ window: NSWindow, _ coordinator: HoverCardCoordinator) async throws {
        coordinator.dismiss(.action)
        let start = ContinuousClock.now
        while let panel = coordinator.panel, panel.isVisible, ContinuousClock.now - start < .seconds(3) {
            try await Task.sleep(for: .milliseconds(10))
        }
        window.contentView = nil
        window.close()
    }

    static func scrollEvent(dy: Int32) throws -> NSEvent {
        let cg = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0)?.withoutHeldKeys())
        return try #require(NSEvent(cgEvent: cg))
    }

    /// Rests on the first row until its card shows; returns the card's frame on screen.
    static func showCard(_ list: SidebarListView, _ coordinator: HoverCardCoordinator, _ clock: ManualClock,
                         row: SidebarRow) async throws -> CGRect {
        list.updateHover(list.convert(NSPoint(x: list.bounds.midX, y: (row.y + row.maxY) / 2), to: nil))
        try await clock.waitForSleeper()
        clock.advance(by: DesignSettings.shared.hoverCardDelay + .milliseconds(100))
        try await settle(until: { coordinator.machine.shownTarget != nil })
        try #require(coordinator.machine.shownTarget != nil, "resting on the row showed no card")
        return try #require(coordinator.panel).cardFrame
    }

    /// The pointer left the shown card's row and the card: moves `clock` past the card's leave grace
    /// until the card hides. A workspace card lingers (#39684, Leo 2026-11-07): it stays for the grace
    /// armed when the pointer left its row (the aim window when it headed into the card), and a deadline
    /// that found the pointer on the card starts one more full grace once it finds the pointer gone. So
    /// two graces at most: a card still shown after them is a card that stays.
    static func waitOutLeaveGrace(_ coordinator: HoverCardCoordinator, _ clock: ManualClock) async throws {
        let grace = max(coordinator.machine.leaveWindow, coordinator.machine.aimWindow) + .milliseconds(50)
        for _ in 0..<2 where coordinator.machine.shownTarget != nil {
            let armed = coordinator.machine.armedToken
            // The grace timer must be asleep before the clock moves past it, and its deadline must land.
            try await clock.waitForSleeper()
            clock.advance(by: grace)
            try await settle(until: { coordinator.machine.armedToken != armed })
        }
    }

    @Test func aScrollOnTheCardKeepsItAndNeverReachesTheSidebar() async throws {
        let clock = ManualClock()
        let (list, window, coordinator, rows) = Self.sidebar(clock: clock)
        let card = try await Self.showCard(list, coordinator, clock, row: try #require(rows.first))
        let shown = try #require(coordinator.machine.shownTarget)

        // The pointer moves from the row onto the card, then the wheel turns.
        coordinator.pointerMoved(to: CGPoint(x: card.midX, y: card.midY))
        let delivered = coordinator.handleMonitoredEvent(try Self.scrollEvent(dy: -40))
        #expect(delivered == nil, "the scroll on the card went on to the sidebar under it")
        #expect(coordinator.isShowing(shown.id), "a scroll on the card dismissed it (\(coordinator.machine.phase))")
        try await Self.tearDown(window, coordinator)
    }

    /// The history is longer than the card: the wheel on it scrolls the history, and the card stays.
    @Test func aScrollOnALongHistoryScrollsTheHistory() async throws {
        let clock = ManualClock()
        let (list, window, coordinator, rows) = Self.sidebar(clock: clock)
        let now = Date()
        list.hoverCard.timelineSource = { _, limit in
            (0..<min(limit, 40)).map { SidebarTimelineEntry(kind: .prompt, date: now.addingTimeInterval(-Double($0) * 60), text: "Prompt \($0)") }
        }
        _ = try await Self.showCard(list, coordinator, clock, row: try #require(rows.first))
        let shown = try #require(coordinator.machine.shownTarget)
        let panel = try #require(coordinator.panel)
        let body = try #require(panel.glass.contentView.subviews.compactMap { $0 as? WorkspaceHoverCardView }.first)
        if let entrance = panel.activeMorph { panel.finishMorph(entrance.generation) }
        // The card opens tabs-first; Show details reveals the history and refits the card in place.
        body.detailsToggle.performClick(nil)
        body.runPendingDetailsPresses()
        if let expansion = panel.activeMorph { panel.finishMorph(expansion.generation) }
        panel.glass.layoutSubtreeIfNeeded()
        try #require(!body.timeline.isHidden, "the card shows no history")
        #expect(body.timeline.scrollOffset == 0)
        let history = body.timeline.scrollView
        let document = try #require(history.documentView)
        try #require(document.frame.height > history.contentView.bounds.height, "the history fixture must overflow")
        // The card's height is bounded and its details scroll inside it (#86445), so part of the history can be below
        // the card's edge: the pointer goes on the part that shows.
        try #require(!history.visibleRect.isEmpty, "no part of the history shows")
        let frame = try #require(history.window).convertToScreen(history.convert(history.visibleRect, to: nil))
        let pointer = CGPoint(x: frame.midX, y: frame.midY)
        try #require(panel.cardFrame.contains(pointer), "the history is outside the expanded card")
        coordinator.pointerMoved(to: pointer)
        for _ in 0..<5 {
            #expect(coordinator.handleMonitoredEvent(try Self.scrollEvent(dy: -40)) == nil)
        }
        #expect(body.timeline.scrollOffset > 0, "the wheel did not scroll the history")
        #expect(coordinator.isShowing(shown.id), "scrolling the history dismissed the card")
        try await Self.tearDown(window, coordinator)
    }

    /// Show details is a press the card accepts; its release never reaches the monitor, so the
    /// card stays and expands in place.
    @Test func pressingShowDetailsKeepsTheCardAndItsReleaseIsNeverMonitored() async throws {
        #expect(!HoverCardCoordinator.monitoredEvents.contains(.leftMouseUp), "the card's monitor would dismiss on a release")
        let clock = ManualClock()
        let (list, window, coordinator, rows) = Self.sidebar(clock: clock)
        list.hoverCard.timelineSource = { _, _ in [SidebarTimelineEntry(kind: .prompt, date: Date(), text: "Prompt")] }
        _ = try await Self.showCard(list, coordinator, clock, row: try #require(rows.first))
        let shown = try #require(coordinator.machine.shownTarget)
        let panel = try #require(coordinator.panel)
        let body = try #require(panel.glass.contentView.subviews.compactMap { $0 as? WorkspaceHoverCardView }.first)
        let toggle = body.detailsToggle
        let point = try #require(toggle.window).convertPoint(toScreen: toggle.convert(NSPoint(x: toggle.bounds.midX, y: toggle.bounds.midY), to: nil))
        coordinator.pointerMoved(to: point)
        let press = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                    windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        #expect(coordinator.handleMonitoredEvent(press) != nil, "the press on Show details was swallowed")
        #expect(coordinator.isShowing(shown.id), "pressing Show details dismissed the card (\(coordinator.machine.phase))")
        toggle.performClick(nil)
        body.runPendingDetailsPresses()
        #expect(body.isDetailsExpanded)
        #expect(coordinator.isShowing(shown.id), "Show details did not expand the card in place")
        try await Self.tearDown(window, coordinator)
    }

    @Test func aScrollOffTheCardStillEndsIt() async throws {
        let clock = ManualClock()
        let (list, window, coordinator, rows) = Self.sidebar(clock: clock)
        let row = try #require(rows.first)
        _ = try await Self.showCard(list, coordinator, clock, row: row)
        // The pointer still on the row: the sidebar scrolls and the card goes.
        let delivered = coordinator.handleMonitoredEvent(try Self.scrollEvent(dy: -40))
        #expect(delivered != nil, "a scroll on the row was swallowed")
        #expect(coordinator.machine.shownTarget == nil, "a scroll on the row kept the card")
        try await Self.tearDown(window, coordinator)
    }
}
