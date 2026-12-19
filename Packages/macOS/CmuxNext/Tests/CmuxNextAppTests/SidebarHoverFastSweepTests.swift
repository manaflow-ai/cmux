import AppKit
@testable import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import CoreGraphics
import Foundation
import Testing

/// Verifies Chrome/Edge-speed sidebar hover card tracking when sweeping across rows:
/// 1. Vertical sweeps with slight rightward drift or 1px horizontal jitter switch rows immediately
///    (0ms delay) instead of getting trapped in the 300ms safe-triangle `aimWindow`.
/// 2. Sweeping across collapsed workspace cards never triggers eager 100-entry timeline reads
///    (loaded lazily on Show details) and keeps the single panel's `ignoresMouseEvents` steady.
/// 3. Rapidly switching workspaces cancels stale async thumbnail refresh tasks via generation tokens.
/// 4. Sweeping inside an active key window coalesces WindowServer top-window queries per frame.
private nonisolated final class SweepCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    nonisolated func set() { lock.withLock { value = true } }
    nonisolated func get() -> Bool { lock.withLock { value } }
}

@MainActor @Suite(.serialized, .closesItsWindows)
struct SidebarHoverFastSweepTests {
    private struct Rig {
        let list: SidebarListView
        let window: NSWindow
        let coordinator: HoverCardCoordinator
        let rows: [SidebarRow]
        let clock: ManualClock
    }

    private static func makeRig(count: Int, onTimelineRead: @escaping SidebarTimelineSource) -> Rig {
        _ = NSApplication.shared
        let now = Date()
        let workspaces = (0..<count).map { i in
            var ws = SidebarWorkspace(
                id: WorkspaceID("sweep-\(i)"),
                title: "Workspace \(i)",
                directory: "~/Projects/cmux-\(i)",
                branch: "lane/sweep-\(i)",
                lastActivity: now.addingTimeInterval(-Double((i + 1) * 120)),
                kind: .harness,
                activity: i % 2 == 0 ? .working(progress: nil) : .idle,
                agentBrand: "claude",
                agentName: "Claude Code"
            )
            ws.tabs = [SidebarTab(id: TabID("tab-\(i)"), title: "Agent \(i)")]
            return ws
        }
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: workspaces.map { .workspace($0) })],
                                 activeWorkspaceID: nil)
        let list = SidebarListView(model: model)
        let window = NSWindow(contentRect: NSRect(x: 200, y: 100, width: 260, height: 900), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let clock = ManualClock()
        let coordinator = HoverCardCoordinator(clock: clock)
        coordinator.appIsActive = { true }
        coordinator.mouseButtonDown = { false }
        coordinator.hoverCardsEnabled = { true }
        coordinator.windowNumberAt = { [weak window] _ in window?.windowNumber }
        coordinator.pointerLocation = { .zero }
        list.hoverCards = coordinator
        list.hoverCard.timelineSource = onTimelineRead
        window.contentView = list
        list.frame = NSRect(x: 0, y: 0, width: 260, height: 900)
        window.orderFrontRegardless()
        list.reload(animated: false)
        let rows = list.displayed.rows.filter { if case .workspace = $0.key { true } else { false } }
        return Rig(list: list, window: window, coordinator: coordinator, rows: rows, clock: clock)
    }

    private static func openFirstCard(_ rig: Rig) async throws {
        let first = try #require(rig.rows.first)
        let pt = rig.list.convert(NSPoint(x: rig.list.bounds.midX, y: (first.y + first.maxY) / 2), to: nil)
        rig.list.updateHover(pt)
        try await rig.clock.waitForSleeper()
        rig.clock.advance(by: DesignSettings.shared.hoverCardDelay + .milliseconds(100))
        for _ in 0..<20 { await Task.yield() }
        for _ in 0..<300 where rig.coordinator.machine.shownTarget == nil { try await Task.sleep(for: .milliseconds(10)) }
        try #require(rig.coordinator.machine.shownTarget != nil, "first row hover did not open card")
    }

    private static func tearDown(_ rig: Rig) {
        rig.coordinator.dismiss(.action)
        rig.coordinator.cardWindow?.closeAfterTest()
        rig.window.contentView = nil
        rig.window.close()
    }

    @Test func verticalSweepWithSlightRightwardDriftIsNotAiming() {
        // Card sits immediately right of a 240pt sidebar, spanning 300pt vertically (several rows).
        let card = CGRect(x: 240, y: 400, width: 280, height: 300)
        // Downward sweep with slight rightward drift (dx = +1, dy = -2 and dx = +2, dy = -3) must NOT trigger aim.
        #expect(!card.isAimedAt(from: CGPoint(x: 120, y: 685), to: CGPoint(x: 121, y: 683)))
        #expect(!card.isAimedAt(from: CGPoint(x: 120, y: 685), to: CGPoint(x: 122, y: 682)))
        #expect(!card.isAimedAt(from: CGPoint(x: 120, y: 685), to: CGPoint(x: 121, y: 684)))
        // Genuine horizontal / shallow-diagonal motion toward the card MUST still register as aiming.
        #expect(card.isAimedAt(from: CGPoint(x: 120, y: 685), to: CGPoint(x: 126, y: 685)))
        #expect(card.isAimedAt(from: CGPoint(x: 120, y: 685), to: CGPoint(x: 126, y: 682)))
    }

    @Test func sweepingDownWithRightwardDriftSwitchesImmediatelyWithZeroTimelineReads() async throws {
        @MainActor final class ReadLog {
            var entries: [(WorkspaceID, Int)] = []
        }
        let reads = ReadLog()
        let now = Date()
        let rig = Self.makeRig(count: 10) { id, limit in
            reads.entries.append((id, limit))
            return [SidebarTimelineEntry(kind: .prompt, date: now.addingTimeInterval(-30), text: "Run checks", agent: "Claude Code")]
        }
        defer { Self.tearDown(rig) }

        try await Self.openFirstCard(rig)
        let panel = try #require(rig.coordinator.panel)
        #expect(reads.entries.isEmpty, "opening a collapsed card eagerly read timelines: \(reads.entries)")

        // Sweep down rows 1..<10 with steady rightward drift (+2pt right per row, ~30pt down per row).
        for (idx, row) in rig.rows.dropFirst().enumerated() {
            guard case let .workspace(wsID) = row.key else { continue }
            let x = min(rig.list.bounds.maxX - 24, rig.list.bounds.midX + CGFloat(idx + 1) * 2)
            let y = (row.y + row.maxY) / 2
            let pt = rig.list.convert(NSPoint(x: x, y: y), to: nil)
            rig.list.updateHover(pt)
            let expected = WorkspaceHoverCardController.targetID(wsID)
            #expect(rig.coordinator.machine.shownTarget?.id == expected,
                    "row \(idx + 1): card lagged behind cursor (shown=\(String(describing: rig.coordinator.machine.shownTarget?.id)), phase=\(rig.coordinator.machine.phase))")
            #expect(rig.coordinator.panel === panel, "retarget replaced the existing hover panel")
            #expect(panel.ignoresMouseEvents, "off-card sweep flipped panel.ignoresMouseEvents to false")
        }
        #expect(reads.entries.isEmpty, "sweeping 10 collapsed rows triggered \(reads.entries.count) timeline reads")

        // Expanding details lazily loads the full timeline for the currently shown workspace.
        let body = try #require(panel.body as? WorkspaceHoverCardView)
        body.expandDetails()
        #expect(reads.entries.count == 1, "expanding details did not lazily read the timeline once: \(reads.entries)")
        #expect(reads.entries.first?.1 == WorkspaceHoverCardController.timelineReadLimit)
    }

    @Test func staleThumbnailRefreshIsCancelledOnRetarget() async throws {
        @MainActor final class State {
            var continuations: [TabID: CheckedContinuation<CGImage?, Never>] = [:]
        }
        let tabA = TabID("tab-a")
        let tabB = TabID("tab-b")
        let state = State()
        let cancelledA = SweepCancelFlag()
        let thumbnails = SidebarTabThumbnails { tab, _ in
            await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    state.continuations[tab] = cont
                }
            } onCancel: {
                if tab == tabA { cancelledA.set() }
            }
        }
        let shapeA = SidebarPaneShape.pane(.init(kind: .terminal, tab: tabA, focused: true))
        let shapeB = SidebarPaneShape.pane(.init(kind: .browser, tab: tabB, focused: true))

        let view = WorkspacePaneShapeView()
        view.thumbnails = thumbnails
        view.shape = shapeA
        view.refreshThumbnails()
        for _ in 0..<10 where state.continuations[tabA] == nil { await Task.yield() }

        // Retarget to workspace B while A's capture is still in flight.
        view.shape = shapeB
        view.refreshThumbnails()
        for _ in 0..<10 where !cancelledA.get() { await Task.yield() }
        #expect(cancelledA.get(), "retargeting WorkspacePaneShapeView did not cancel the stale workspace's thumbnail task")

        state.continuations[tabA]?.resume(returning: nil)
        state.continuations[tabB]?.resume(returning: nil)
    }

    @Test func keyWindowSweepCoalescesTopWindowQueriesWithinOneFrame() {
        _ = NSApplication.shared
        final class KeyWindow: NSWindow {
            override var isKeyWindow: Bool { true }
        }
        let window = KeyWindow(contentRect: CGRect(x: 200, y: 200, width: 300, height: 400), styleMask: [.borderless],
                               backing: .buffered, defer: false)
        window.orderFrontRegardless()
        defer { window.closeAfterTest() }

        var queries = 0
        var now: CFTimeInterval = 100
        let coordinator = HoverCardCoordinator()
        coordinator.appIsActive = { true }
        coordinator.hoverCardsEnabled = { true }
        coordinator.mouseButtonDown = { false }
        coordinator.now = { now }
        coordinator.windowNumberAt = { _ in queries += 1; return window.windowNumber }
        coordinator.pointerLocation = { .zero }

        // 10 pointer moves within one display frame inside the active key window: 1 WindowServer query, not 10.
        for step in 0..<10 {
            let screen = CGPoint(x: window.frame.midX, y: window.frame.maxY - 20 - CGFloat(step * 4))
            coordinator.pointerMoved(to: screen, in: window)
        }
        #expect(queries == 1, "expected 1 WindowServer query in one frame of a key-window sweep, got \(queries)")

        // Next frame asks again.
        now += 1.0 / 60
        coordinator.pointerMoved(to: CGPoint(x: window.frame.midX, y: window.frame.midY), in: window)
        #expect(queries == 2)
    }
}
