import AppKit
@testable import CmuxNextApp
import CmuxNextAgentLanes
import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextSettings
@testable import CmuxNextSidebar
import Foundation
import Testing

/// The sidebar a window shows equals a sidebar built again from nothing, after every change (the package half of
/// scripts/cmux-next/sidebar_conformance.py). The window is a real one (`WindowManager.openWindow`: its
/// `SidebarBridge`, its row feed as the app wires it, its list), the changes are the daemon store's own applies, and
/// the oracle is `DebugSidebarConformance.check`: every row of the window mapped again through the app's pass into a
/// feed of the check's own, compared with the model's rows, the list's caches, the shown layout and each realized
/// view. Nothing here knows how rows are kept up to date, so the same file runs on a redesign of that.
///
/// A Debug build of a keyed feed also observes what its rows read (its audit), so a write no writer names still
/// reaches its row here; the audit's miss count is read too (`debug.sidebar_perf` keys that name a miss; none on a
/// build without the audit). The bench build, with no audit, is the app lane's.
///
/// `CMUX_TEST_SIDEBAR_FUZZ_SIZES=200,2000,15000` picks the fuzz sizes (default 200 and 2,000: 15,000 workspaces in a
/// Debug test process take minutes).
@MainActor @Suite(.serialized)
struct SidebarConformanceTests {
    /// A window over `total` workspaces in two spaces (`SpaceSwitchBench`), each with a terminal and a browser tab,
    /// and the tree its store shows, which a test changes and applies again.
    @MainActor final class Fixture {
        let bench: SpaceSwitchBench
        var tree: DaemonTree
        var store: DaemonStore { bench.services.machines.local.store }

        init(total: Int) async throws {
            bench = try await SpaceSwitchBench(total: total, panes: true, registered: true)
            tree = bench.tree
        }

        func close() { bench.close() }

        /// Applies the tree as the daemon's next snapshot.
        func apply() { store.apply(snapshot: tree) }

        /// The diffs that stay once the change's frames ran: the main actor and the run loop turn until the sidebar
        /// equals its rebuild, at most about two seconds.
        func diffs(limit: Int = 8) async -> [String: Any] {
            var report: [String: Any] = [:]
            for round in 0..<80 {
                for _ in 0..<4 {
                    bench.drain()
                    await Task.yield()
                }
                bench.controller.window?.contentView?.layoutSubtreeIfNeeded()
                report = DebugSidebarConformance.check(bench.controller.sidebar, window: bench.state, services: bench.services, limit: limit)
                if (report["diff_count"] as? Int ?? 0) == 0 { break }
                if round > 4 { try? await Task.sleep(for: .milliseconds(25)) }
            }
            return report
        }

        /// The count of `report`'s diffs and their text, for a failure message.
        static func text(_ report: [String: Any]) -> String {
            let diffs = (report["diffs"] as? [[String: Any]] ?? []).map { diff in
                "\(diff["level"] ?? "")/\(diff["key"] ?? "") \(diff["field"] ?? ""): shown \(diff["shown"] ?? "") fresh \(diff["fresh"] ?? "")"
            }
            return "\(report["diff_count"] ?? 0) diffs \(report["levels"] ?? [:]): " + diffs.joined(separator: " || ")
        }

        func tabs(of index: Int) -> [TabSnapshot] { tree.workspaces[index].screens.first?.panes.first?.tabs ?? [] }

        func setTabs(of index: Int, _ tabs: [TabSnapshot]) {
            guard var screen = tree.workspaces[index].screens.first, var pane = screen.panes.first else { return }
            pane.tabs = tabs
            screen.panes[0] = pane
            tree.workspaces[index].screens[0] = screen
        }

        /// The audit's misses so far (a keyed feed that also observes counts a row an observation changed that no
        /// writer named); 0 where no counter names one.
        static var misses: Int {
            SidebarView.perfCounters(reset: false).filter { $0.key.lowercased().contains("miss") }.values.reduce(0, +)
        }
    }

    /// One change of the store, by name.
    enum Change: String, CaseIterable, CustomTestStringConvertible {
        case rename, tabAdded, tabRemoved, tabTitle, pageAddress, tabsReordered, renameInHiddenSpace, sharedTerminal, closed
        var testDescription: String { rawValue }
    }

    @Test func atRestTheSidebarEqualsItsRebuild() async throws {
        let fixture = try await Fixture(total: 40)
        defer { fixture.close() }
        let report = await fixture.diffs()
        #expect(report["diff_count"] as? Int == 0, "\(Fixture.text(report))")
        #expect((report["model_rows"] as? Int ?? 0) >= 20, "the fixture's window lists its space's rows: \(report["model_rows"] ?? "none")")
    }

    /// The comparison is not blind: the window's rows with one title changed, against the rows as they are, is one
    /// stale row, named with its field.
    @Test func theComparisonSeesAStaleRow() async throws {
        let fixture = try await Fixture(total: 40)
        defer { fixture.close() }
        _ = await fixture.diffs()
        let rows = fixture.bench.controller.sidebar.model.sections
        var wrong = try #require(rows.flatMap(\.workspaces).first)
        wrong.title = "a title no store holds"
        let report = SidebarListView.conformanceModelReport(shown: SidebarSection.patching([wrong], in: rows), fresh: rows, limit: 8)
        #expect(report.levels["rows"] == 1 && report.count == 1, "one changed title is \(report.count) diffs: \(report.diffs)")
        #expect(report.diffs.first?["field"] as? String == "title", "the diff does not name the field: \(report.diffs)")
    }

    /// This process's physical footprint, bytes (`task_info` `TASK_VM_INFO`).
    static var footprint: UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    /// A check leaves nothing behind: its feed's observations are removed when it ends, so a run of checks does not
    /// grow the process (the app lane runs thousands; the first one ended in an allocation trap inside
    /// `ObservationRegistrar.registerTracking`, after about 3,000 checks).
    @Test func checksDoNotGrowTheProcess() async throws {
        let fixture = try await Fixture(total: 200)
        defer { fixture.close() }
        _ = await fixture.diffs()
        func run(_ count: Int) {
            for _ in 0..<count {
                _ = DebugSidebarConformance.check(fixture.bench.controller.sidebar, window: fixture.bench.state, services: fixture.bench.services, limit: 4)
            }
        }
        run(100) // caches and pools reach their size
        // Which half grows, were it to: the pass into a feed of its own (with the shared face buffers, and with none,
        // each row then a batch of its own), and the list's report alone.
        let services = fixture.bench.services, sidebar = fixture.bench.controller.sidebar
        func pass(_ faces: SidebarFaceBatch?) {
            let fresh = SidebarRowFeed(schedule: { _ in })
            let (passed, _, _) = SidebarBridge.passSections(services, window: fixture.bench.state, feed: fresh, faces: faces, rows: fresh.laneRowSource(chiefAvatar: { _ in nil }))
            _ = fresh.fill(passed)
            fresh.reset()
        }
        func growth(_ body: () -> Void) -> Int {
            let start = Self.footprint
            for _ in 0..<300 { body() }
            return Int((Double(Self.footprint) - Double(start)) / 1_048_576)
        }
        let shared = growth { pass(sidebar.faceBuffers) }, alone = growth { pass(nil) }
        let list = growth { _ = sidebar.container.sidebarView.debugConformance(limit: 4) }
        print("SIDEBAR-CONFORMANCE checks breakdown over 300 each: a feed made, 100 rows mapped with the window's face buffers, reset \(shared) MiB, the same with no face buffers \(alone) MiB, list report \(list) MiB")
        let before = Self.footprint
        run(600)
        let grew = Double(Self.footprint) - Double(before)
        print("SIDEBAR-CONFORMANCE checks footprint: \(Int(grew / 1_048_576)) MiB over 600 checks of 100 rows (from \(before / 1_048_576) MiB)")
        // Known: a row feed that maps its rows and is reset leaves about 4.8 KB per row behind (the breakdown's first
        // number; product code, found 2026-12-07, with the observation-leaks work). The fix removes this mark: a run
        // that no longer grows fails here until it does.
        withKnownIssue("SidebarRowFeed leaves about 4.8 KB per mapped row behind after reset (observation-leaks)") {
            #expect(grew < 64 * 1_048_576, "600 checks grew the process by \(Int(grew / 1_048_576)) MiB")
        }
    }

    /// The mirror of `checksDoNotGrowTheProcess`: a setting every row shows, toggled through the settings file and its
    /// controller (`sidebar.showTimestamps`), with no conformance check at all. The bench app ended in an allocation
    /// trap inside `ObservationRegistrar.registerTracking` on that toggle (2026-12-07 03:57, cmux15): a tracking armed
    /// again on each settings change whose old registration is neither fired nor cancelled grows a registrar's table
    /// per toggle, or per row per toggle. The process must not grow with the toggles, at 30 workspaces or at 300.
    @Test(arguments: [30, 300])
    func settingsTogglesDoNotGrowTheProcess(_ total: Int) async throws {
        let fixture = try await Fixture(total: total)
        defer { fixture.close() }
        let services = fixture.bench.services
        let directory = FileManager.default.temporaryDirectory.appending(path: "sidebar-conformance-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "cmux.json")
        try Data("{}".utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: services.registry, design: DesignSettings.shared, fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        await settings.reload()
        services.settings = settings
        defer { DesignSettings.shared.sidebarSections.showTimestamps = false }
        func toggle(_ count: Int) async throws {
            for index in 0..<count {
                try await settings.set(.bool(index.isMultiple(of: 2)), at: ["sidebar", "showTimestamps"])
                for _ in 0..<6 {
                    fixture.bench.drain()
                    await Task.yield()
                }
            }
        }
        try await toggle(100) // caches and pools reach their size
        #expect(DesignSettings.shared.sidebarSections.showTimestamps == false, "the toggle did not reach the design settings the sidebar reads")
        let before = Self.footprint, began = ContinuousClock.now
        try await toggle(600)
        let grew = Double(Self.footprint) - Double(before), took = ContinuousClock.now - began
        let maps = SidebarView.perfCounters(reset: false)["row_maps"] ?? 0
        print("SIDEBAR-CONFORMANCE settings toggles n=\(total): footprint \(Int(grew / 1_048_576)) MiB over 600 toggles (from \(before / 1_048_576) MiB), "
              + "\(Int(grew / 600)) bytes per toggle, \(took / 600) per toggle, row_maps so far \(maps)")
        #expect(grew < 64 * 1_048_576, "600 settings toggles at \(total) workspaces grew the process by \(Int(grew / 1_048_576)) MiB")
    }

    @Test(arguments: Change.allCases)
    func afterAChangeTheSidebarEqualsItsRebuild(_ change: Change) async throws {
        let fixture = try await Fixture(total: 40)
        defer { fixture.close() }
        _ = await fixture.diffs()
        let missesBefore = Fixture.misses
        // Workspace 0 is in the shown space (room0), workspace 1 in the hidden one, workspace 38 is far down the shown one.
        switch change {
        case .rename:
            fixture.tree.workspaces[38].name = "renamed far"
        case .tabAdded:
            fixture.setTabs(of: 38, fixture.tabs(of: 38) + [TabSnapshot(surface: SurfaceID(rawValue: 9_001), title: "added")])
        case .tabRemoved:
            fixture.setTabs(of: 38, Array(fixture.tabs(of: 38).prefix(1)))
        case .tabTitle:
            var tabs = fixture.tabs(of: 0)
            tabs[0].title = "vim notes.md"
            fixture.setTabs(of: 0, tabs)
        case .pageAddress:
            var tabs = fixture.tabs(of: 38)
            tabs[1].url = "https://example.org/changed"
            tabs[1].title = "Changed page"
            fixture.setTabs(of: 38, tabs)
        case .tabsReordered:
            fixture.setTabs(of: 38, fixture.tabs(of: 38).reversed())
        case .renameInHiddenSpace:
            fixture.tree.workspaces[1].name = "renamed while hidden"
            fixture.apply()
            let hidden = await fixture.diffs()
            #expect(hidden["diff_count"] as? Int == 0, "with the change's space hidden: \(Fixture.text(hidden))")
            fixture.bench.services.windows.switchProfile(fixture.bench.rooms[1], in: fixture.bench.state)
        case .sharedTerminal:
            // One terminal surface in two workspaces of the shown space: its title's change reaches both rows.
            var shared = fixture.tabs(of: 0)[0]
            shared.title = "shared shell"
            fixture.setTabs(of: 0, [shared] + fixture.tabs(of: 0).dropFirst())
            fixture.setTabs(of: 2, [shared] + fixture.tabs(of: 2).dropFirst())
            fixture.apply()
            _ = await fixture.diffs()
            shared.title = "shared shell, retitled"
            fixture.setTabs(of: 0, [shared] + fixture.tabs(of: 0).dropFirst())
            fixture.setTabs(of: 2, [shared] + fixture.tabs(of: 2).dropFirst())
        case .closed:
            fixture.tree.workspaces.remove(at: 36)
        }
        fixture.apply()
        let report = await fixture.diffs()
        #expect(report["diff_count"] as? Int == 0, "\(change): \(Fixture.text(report))")
        #expect(Fixture.misses == missesBefore, "\(change): \(Fixture.misses - missesBefore) rows changed that no writer named")
    }

    /// The row feed's counted work of one change is that change's, at 40 workspaces as at 400.
    @Test(arguments: [40, 400])
    func oneRenameMapsOneRow(_ total: Int) async throws {
        let fixture = try await Fixture(total: total)
        defer { fixture.close() }
        _ = await fixture.diffs()
        _ = SidebarView.perfCounters(reset: true)
        fixture.tree.workspaces[total - 2].name = "one rename"
        fixture.apply()
        for _ in 0..<40 {
            fixture.bench.drain()
            await Task.yield()
        }
        try? await Task.sleep(for: .milliseconds(120))
        fixture.bench.drain()
        let maps = SidebarView.perfCounters(reset: true)["row_maps"] ?? 0
        print("SIDEBAR-CONFORMANCE one rename n=\(total) row_maps=\(maps)")
        #expect(maps <= 2, "one rename mapped \(maps) rows of \(total)")
        let report = await fixture.diffs()
        #expect(report["diff_count"] as? Int == 0, "\(Fixture.text(report))")
    }

    nonisolated static let fuzzSizes: [Int] = {
        let named = (ProcessInfo.processInfo.environment["CMUX_TEST_SIDEBAR_FUZZ_SIZES"] ?? "").split(separator: ",").compactMap { Int($0) }
        return named.isEmpty ? [200, 2_000] : named
    }()

    /// SplitMix64: the fuzz's walk is the seed's, on every machine.
    struct Random {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(max(1, bound))) }
    }

    /// A seeded random walk of store changes and space switches; the sidebar equals its rebuild after every step.
    @Test(arguments: fuzzSizes)
    func aRandomWalkOfChangesKeepsTheSidebarEqualToItsRebuild(_ total: Int) async throws {
        let fixture = try await Fixture(total: total)
        defer { fixture.close() }
        let first = await fixture.diffs()
        #expect(first["diff_count"] as? Int == 0, "at rest, n=\(total): \(Fixture.text(first))")
        var random = Random(state: 1), room = 0, failed = 0
        let steps = total <= 200 ? 60 : total <= 2_000 ? 24 : 6
        let missesBefore = Fixture.misses
        for step in 0..<steps {
            let move = random.below(8), index = random.below(fixture.tree.workspaces.count)
            switch move {
            case 0: fixture.tree.workspaces[index].name = "fuzz \(step)"
            case 1: fixture.setTabs(of: index, fixture.tabs(of: index) + [TabSnapshot(surface: SurfaceID(rawValue: UInt64(100_000 + step)), title: "fz \(step)")])
            case 2: if fixture.tabs(of: index).count > 1 { fixture.setTabs(of: index, Array(fixture.tabs(of: index).dropLast())) }
            case 3:
                var tabs = fixture.tabs(of: index)
                if !tabs.isEmpty {
                    tabs[0].title = "title \(step)"
                    fixture.setTabs(of: index, tabs)
                }
            case 4: fixture.setTabs(of: index, fixture.tabs(of: index).reversed())
            case 5:
                room = 1 - room
                fixture.bench.services.windows.switchProfile(fixture.bench.rooms[room], in: fixture.bench.state)
            case 6:
                // Several workspaces in one snapshot, as a busy daemon's next tree.
                for _ in 0..<5 { fixture.tree.workspaces[random.below(fixture.tree.workspaces.count)].name = "burst \(step) \(random.below(1_000))" }
            default: if fixture.tree.workspaces.count > total / 2 { fixture.tree.workspaces.remove(at: index) }
            }
            fixture.apply()
            let report = await fixture.diffs()
            if (report["diff_count"] as? Int ?? 0) != 0 {
                failed += 1
                Issue.record("n=\(total) step \(step) move \(move): \(Fixture.text(report))")
                if failed >= 5 { break }
            }
        }
        print("SIDEBAR-CONFORMANCE fuzz n=\(total) steps=\(steps) failed=\(failed) misses=\(Fixture.misses - missesBefore)")
        #expect(Fixture.misses == missesBefore, "n=\(total): \(Fixture.misses - missesBefore) rows changed that no writer named")
    }
}
