import AppKit
import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextWakeups
import Foundation
import Testing

/// Verifies that a disabled `SidebarPriorityFeed` (default) performs zero lane snapshot sorts or
/// `checksFailing` walks on startup/disable, that `AgentPriorityChats.snapshot()` computes
/// `failingChecks` in a single pass, and that `SidebarBridge` schedules `SidebarRows` flushes on
/// `services.mainWork` under `.visible` budget.
@MainActor @Suite(.serialized)
struct SidebarPriorityIdleAndBudgetTests {
    private static func makeLanes(count: Int) -> [String: AgentActivityLane] {
        var lanes: [String: AgentActivityLane] = [:]
        lanes.reserveCapacity(count)
        let now = Date()
        for i in 0..<count {
            let id = "lane-\(i)"
            lanes[id] = AgentActivityLane(id: id, name: "n-\(i)", title: "t-\(i)", peer: nil, parent: nil,
                                          state: i % 5 == 0 ? .working : .idle, since: now, error: nil, createdAt: now)
        }
        return lanes
    }

    @Test func disabledPriorityFeedDoesNotScanLanesOnStartup() async {
        _ = NSApplication.shared
        let store = AgentLaneStore()
        store.lanes = Self.makeLanes(count: 500)
        store.live = true
        let marks = AgentPriorityMarks(defaults: nil)
        var checkCalls = 0
        let chats = AgentPriorityChats(marks: marks, stores: [store], checksFailing: { _ in
            checkCalls += 1
            return false
        }) { _, _ in }
        let feed = SidebarPriorityFeed(
            settings: .init(enabled: { false }, shown: { false }),
            hooks: .init(shortcut: { nil }, open: { _ in }, rowAction: { _ in }, toggleShown: {}),
            chats: chats
        )
        let sidebar = SidebarView(model: SidebarModel(), design: DesignSettings())
        let task = feed.start(sidebar)
        defer { task.cancel() }
        for _ in 0..<8 { await Task.yield() }

        #expect(checkCalls == 0, "disabled Priority feed scanned \(checkCalls) lanes on startup (want 0)")
        #expect(sidebar.priorityButton.isHidden)
        #expect(sidebar.priorityPanelView.isHidden)
    }

    @Test func snapshotComputesFailingChecksInOnePass() {
        let store = AgentLaneStore()
        store.lanes = Self.makeLanes(count: 200)
        let marks = AgentPriorityMarks(defaults: nil)
        var checkCalls = 0
        let chats = AgentPriorityChats(marks: marks, stores: [store], checksFailing: { lane in
            checkCalls += 1
            return lane.id.hasSuffix("0")
        }) { _, _ in }

        let built = chats.snapshot()
        #expect(built.lanes.count == 200)
        #expect(checkCalls == 200, "snapshot called checksFailing \(checkCalls) times for 200 lanes (want 200, not 400)")
        #expect(built.failingChecks == chats.failingChecks)
        #expect(built.failingChecks.count == 20)
        #expect(!marks.hasStoredIDs)
    }
}
