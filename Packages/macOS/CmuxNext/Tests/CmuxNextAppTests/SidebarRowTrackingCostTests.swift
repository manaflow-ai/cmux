import AppKit
@testable import CmuxNextAgentLanes
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDaemon
@testable import CmuxNextSidebar
import Foundation
import Testing

/// What a sidebar row's own observation costs, apart from mapping the row: every listed row of a real window
/// (`SidebarConformanceTests.Fixture`) mapped by the app's pass three ways, in main-thread CPU time.
///
/// - tracked: into a feed of the test's own (`SidebarRowFeed.fill`), each row under its observation, as the app maps it;
/// - cancel: that feed's `reset`, which ends every one of those observations;
/// - plain: the same mappings (the lane merge included) run with no observation at all.
///
/// tracked minus plain is what registering costs a row; cancel is what ending it costs. The window's own feed holds
/// one observation per listed row throughout, as in the app, so shared values have every row's observers on them.
/// The numbers are printed (`SIDEBAR-ROW-TRACKING`); the test asserts only that the three passes mapped the same rows.
@MainActor @Suite(.serialized)
struct SidebarRowTrackingCostTests {
    /// The listed rows are half of `total` (the fixture's two spaces).
    @Test(arguments: [400, 3_000, 12_000])
    func whatARowsObservationCosts(_ total: Int) async throws {
        let fixture = try await SidebarConformanceTests.Fixture(total: total)
        defer { fixture.close() }
        _ = await fixture.diffs()
        let services = fixture.bench.services, state = fixture.bench.state, sidebar = fixture.bench.controller.sidebar
        var tracked: [Double] = [], cancel: [Double] = [], plain: [Double] = [], pass: [Double] = [], listed = 0
        func ms(_ body: () -> Void) -> Double {
            let start = SpaceSwitchBench.threadCPU()
            body()
            return (SpaceSwitchBench.threadCPU() - start) * 1_000
        }
        for round in 0..<9 {
            autoreleasepool {
                let fresh = SidebarRowFeed(schedule: { _ in })
                var passed: [SidebarRowSection] = []
                let passMs = ms {
                    passed = SidebarBridge.passSections(services, window: state, feed: fresh, faces: sidebar.faceBuffers,
                                                        rows: fresh.laneRowSource(chiefAvatar: { _ in nil })).0
                }
                var filled: [SidebarRowSection] = []
                let trackedMs = ms { filled = fresh.fill(passed) }
                let cancelMs = ms { fresh.reset() }
                var makes: [SidebarRowFeed.Make] = []
                let collect: SidebarMapping.RowSource = { workspace, machine, make in
                    makes.append(make)
                    return SidebarWorkspace(id: SidebarWorkspaceID(workspace.id), machineID: machine, title: "")
                }
                _ = SidebarBridge.passSections(services, window: state, faces: sidebar.faceBuffers,
                                               rows: SidebarLaneStatus.applying(collect, lanes: .shared, turns: .shared, marks: .shared,
                                                                                chiefAvatar: { _ in nil }))
                var rows: [SidebarWorkspace?] = []
                let plainMs = ms { rows = SidebarRowFeed.Make.rows(makes) }
                let mapped = filled.flatMap(\.workspaces)
                #expect(mapped.count == rows.count, "the feed listed \(mapped.count) rows, the plain pass \(rows.count)")
                #expect(mapped.map(\.title) == rows.map { $0?.title ?? "" }, "the two passes mapped different rows")
                listed = rows.count
                // The first rounds warm caches and pools.
                guard round >= 2 else { return }
                tracked.append(trackedMs)
                cancel.append(cancelMs)
                plain.append(plainMs)
                pass.append(passMs)
            }
        }
        func median(_ values: [Double]) -> Double { SpaceSwitchBench.percentile(values, 0.5) }
        func text(_ values: [Double]) -> String {
            String(format: "%.2f ms (min %.2f, max %.2f)", median(values), values.min() ?? 0, values.max() ?? 0)
        }
        let rows = Double(max(listed, 1))
        let register = (median(tracked) - median(plain)) / rows * 1_000, end = median(cancel) / rows * 1_000, map = median(plain) / rows * 1_000
        print("SIDEBAR-ROW-TRACKING rows=\(listed) of total=\(total) runs=\(tracked.count): pass (names rows, maps none) \(text(pass)); "
            + "tracked map \(text(tracked)); plain map \(text(plain)); cancel \(text(cancel)); "
            + String(format: "per row: map %.1f us, register %.1f us, cancel %.1f us", map, register, end))
    }
}
