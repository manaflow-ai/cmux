import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Testing

/// Lawrence 2026-10-28 ("pinned tabs not long enough? also they should reuse more code maybe so there is the
/// hover thing"; again: "pinned rows needs hover cards too"): resting on a pinned workspace row showed no card,
/// while a workspace row in the list shows the workspace hover card. A pinned row opens the same card, from the
/// list's one card controller: the same delay, the same contents, beside the pinned row.
@MainActor @Suite(.serialized, .closesItsWindows) struct PinnedRowHoverCardTests {
    private static let pinnedID = WorkspaceID("ws-pinned")
    private static let listedID = WorkspaceID("ws-listed")
    private static let item = LayoutItem(id: LayoutItemID("itm_pin_card"), ref: .workspace("local:ws-pinned"))

    private static var pinned: SidebarWorkspace {
        var workspace = SidebarWorkspace(id: pinnedID, title: "Cloud Chief rebuild", directory: "~/fun/cmux", branch: "feat-cmux-next")
        workspace.workspaceDescription = "Durable runner for the cloud Chief"
        return workspace
    }

    private struct Harness {
        let list: SidebarListView
        let window: NSWindow
        let coordinator: HoverCardCoordinator

        /// The pinned row's view in its block.
        var pinnedRow: SidebarItemRowView? {
            list.blockRegions.lazy.compactMap { $0.itemViews[PinnedRowHoverCardTests.item.id] }.first
        }

        /// The middle of the pinned row, in the window.
        func pinnedRowMiddle() throws -> NSPoint {
            let row = try #require(pinnedRow, "the pinned workspace drew no row")
            return row.convert(NSPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
        }

        func tearDown() {
            coordinator.dismiss(.action)
            // Dismiss only orders the card panel out; close it so the suite's leak check never finds it.
            coordinator.cardWindow?.closeAfterTest()
            window.contentView = nil
            window.close()
        }
    }

    /// A list with a Pinned block holding one open workspace and a machine list holding another.
    private static func sidebar(clock: ManualClock) -> Harness {
        _ = NSApplication.shared
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let pinnedSection = SidebarSection(kind: .custom(SidebarCustomSection(id: SidebarDocStore.pinnedSection)), nodes: [])
        let listed = SidebarSection(kind: .machine(machine), nodes: [.workspace(SidebarWorkspace(id: listedID, title: "api", branch: "main"))])
        let model = SidebarModel(sections: [pinnedSection, listed], activeWorkspaceID: nil)
        let list = SidebarListView(model: model)
        var info = SidebarItemInfo(title: pinned.title, symbol: "textformat")
        info.textOnly = true
        info.workspace = pinnedID
        info.workspaceRow = pinned
        let section = SidebarLayoutDocument.pinnedSection(items: [item])
        list.blocks = SidebarListBlocks(sections: [section.id.rawValue: section], infos: [item.id: info], collapsed: [],
                                        look: .quiet, metrics: .standard, drawsLines: false, appHeights: [:])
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
        list.layoutSubtreeIfNeeded()
        return Harness(list: list, window: window, coordinator: coordinator)
    }

    private static func settle(until done: @escaping () -> Bool) async throws {
        for _ in 0..<20 { await Task.yield() }
        for _ in 0..<300 where !done() { try await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func restingOnAPinnedRowShowsItsWorkspaceCard() async throws {
        let clock = ManualClock()
        let harness = Self.sidebar(clock: clock)
        defer { harness.tearDown() }
        harness.list.updateHover(try harness.pinnedRowMiddle())
        try await clock.waitForSleeper()
        clock.advance(by: DesignSettings.shared.hoverCardDelay + .milliseconds(50))
        try await Self.settle { harness.coordinator.machine.shownTarget != nil }
        let shown = try #require(harness.coordinator.machine.shownTarget, "resting on a pinned row showed no card")
        #expect(shown.id == WorkspaceHoverCardController.targetID(Self.pinnedID))
        #expect(harness.list.hoverCard.shownID == Self.pinnedID)
        // The same card a list row of this workspace shows: the workspace card, with its name and facts.
        let body = try #require(harness.list.hoverCard.hoverCardBody(for: shown.id)?.view as? WorkspaceHoverCardView)
        let expected = WorkspaceHoverCardView()
        expected.configure(.make(Self.pinned, machine: nil, now: Date()))
        body.detailsToggle.performClick(nil)
        expected.detailsToggle.performClick(nil)
        #expect(body.lines.first == expected.lines.first, "\(body.lines)")
        #expect(body.lines.contains { $0.contains("Durable runner for the cloud Chief") }, "\(body.lines)")
    }

    /// Returns once the pending card's delay timer and its settle timer both sleep on the clock: an
    /// advance before the settle timer registers would move its deadline (review F3 of #38872).
    private static func bothTimersAsleep(_ clock: ManualClock) async throws {
        try await clock.waitForSleeper()
        for _ in 0..<10_000 where clock.sleeperCount < 2 { await Task.yield() }
        try #require(clock.sleeperCount >= 2, "the settle timer never slept (\(clock.sleeperCount) sleepers)")
    }

    /// The same wait as a list row: no card until the pointer stops (`HoverCardTiming.settleQuiet`).
    @Test func aPinnedRowWaitsARowsDelay() async throws {
        let clock = ManualClock()
        let harness = Self.sidebar(clock: clock)
        defer { harness.tearDown() }
        harness.list.updateHover(try harness.pinnedRowMiddle())
        try await Self.bothTimersAsleep(clock)
        clock.advance(by: HoverCardTiming.settleQuiet - .milliseconds(10))
        for _ in 0..<20 { await Task.yield() }
        #expect(harness.coordinator.machine.shownTarget == nil, "a sweep over a pinned row opened a card early")
        clock.advance(by: .milliseconds(20))
        try await Self.settle { harness.coordinator.machine.shownTarget != nil }
        #expect(harness.coordinator.machine.shownTarget?.id == WorkspaceHoverCardController.targetID(Self.pinnedID))
    }

    /// The card goes beside the pinned row, its top on the row's top, as a list row's card does.
    @Test func aPinnedRowsCardAnchorsOnThatRow() throws {
        let harness = Self.sidebar(clock: ManualClock())
        defer { harness.tearDown() }
        let row = try #require(harness.pinnedRow)
        let onScreen = harness.window.convertToScreen(row.convert(row.pill.frame, to: nil))
        let anchor = try #require(harness.list.hoverCardAnchor(for: Self.pinnedID), "a pinned row has no card anchor")
        #expect(anchor == onScreen, "placement must anchor on the drawn pill: \(anchor) vs \(onScreen)")
        let band = try #require(harness.list.hoverCardBand(for: Self.pinnedID))
        #expect(abs(band.maxY - onScreen.maxY) < 0.5)
        let pill = harness.window.convertToScreen(row.convert(row.pill.frame, to: nil))
        #expect(band == pill, "a pinned preview must touch its fill rather than its layout cell")
        let target = WorkspaceHoverCardController.targetID(Self.pinnedID)
        #expect(harness.list.hoverCard.hoverCardTargetFrame(for: target) == band,
                "placement and pointer escape must use the same pinned fill")
    }

    /// Check the panel itself when shown and after its pill moves, rather than only the source's hit band. The open
    /// card keeps its place while the layout shifts under it (Leo 2026-11-24: "affected by layout shifts when it
    /// shouldnt be"); it moves only when the pointer takes another target.
    @Test func thePanelStaysPutWhenThePinnedPillMoves() throws {
        let harness = Self.sidebar(clock: ManualClock())
        defer { harness.tearDown() }
        let row = try #require(harness.pinnedRow)
        let cell = harness.window.convertToScreen(row.convert(row.bounds, to: nil))
        let pill = harness.window.convertToScreen(row.convert(row.pill.frame, to: nil))
        try #require(pill.maxX < cell.maxX, "the fixture needs a pill narrower than its layout cell")
        try #require(harness.list.showHoverCard(for: Self.pinnedID))
        let panel = try #require(harness.coordinator.panel)
        let pixel = 1 / max(harness.window.backingScaleFactor, 1)
        #expect(panel.cardFrame.minX <= pill.maxX + 0.001)
        #expect(pill.maxX - panel.cardFrame.minX < pixel + 0.001)
        #expect(panel.escapeGeometry?.anchor == pill)

        row.pill.frame = row.pill.frame.offsetBy(dx: -12, dy: 8)
        harness.coordinator.pointerLocation = { CGPoint(x: panel.cardFrame.midX, y: panel.cardFrame.midY) }
        let opened = panel.cardFrame
        harness.coordinator.geometryChanged(in: harness.window)
        let hold = AnchoredEdgeHold.sample(from: opened, step: { harness.coordinator.geometryChanged(in: harness.window) }) { panel.cardFrame }
        #expect(hold.held, "\(hold)")
        #expect(panel.escapeGeometry?.anchor == pill)
    }

    /// The list row of the other workspace still opens its own card (the pinned lookup takes nothing from it).
    @Test func aListRowStillShowsItsOwnCard() throws {
        let harness = Self.sidebar(clock: ManualClock())
        defer { harness.tearDown() }
        let row = try #require(harness.list.displayed.row(for: .workspace(Self.listedID)))
        let point = NSPoint(x: harness.list.bounds.midX, y: (row.y + row.maxY) / 2)
        #expect(harness.list.hoverCardWorkspace(at: point) == Self.listedID)
        let pinnedPoint = harness.list.convert(try harness.pinnedRowMiddle(), from: nil)
        #expect(harness.list.hoverCardWorkspace(at: pinnedPoint) == Self.pinnedID)
    }

    /// A capture tour's `debug.mouse` `row` and the icon picker find a row by `rowFrameOnScreen`, which looked only
    /// at list rows: every pinned workspace answered nil, so the pin lifecycle tour's hovers, drags and clicks on
    /// pinned rows all failed. A pinned workspace answers with its drawn pill; a list row still answers with its row.
    @Test func aPinnedRowIsFoundOnScreen() throws {
        let harness = Self.sidebar(clock: ManualClock())
        defer { harness.tearDown() }
        let row = try #require(harness.pinnedRow, "the pinned workspace drew no row")
        let pill = harness.window.convertToScreen(row.convert(row.pill.frame, to: nil))
        #expect(harness.list.rowFrameOnScreen(for: Self.pinnedID) == pill)
        let listed = try #require(harness.list.rowFrameOnScreen(for: Self.listedID), "the list row was not found")
        #expect(!listed.intersects(pill), "the list row answered with the pinned pill")
    }
}
