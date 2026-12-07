import AppKit
import CmuxNextBridge
@testable import CmuxNextApp
import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextRemote
import Foundation
import Observation
import CmuxNextSidebar
import Testing

/// hang-watch 0f505ea121 (cmuxterm-hq#42807): Leo's NIGHTLY spent 2.5-3.4 s of one main-thread turn in the sidebar
/// rows pass's re-arm (`SidebarSameTurn.observe` -> `SingleArmedTracking.track` -> `withObservationTracking` ->
/// `ObservationRegistrar.registerTracking`). This measures one rows pass (`SidebarBridge.passSections`) untracked and
/// tracked, at 0, 176 and 650 remote machines, so the cost of arming its observation is the difference. The fix observes
/// each remote machine's sections on their own (`RemoteSectionCache`): after a change on one machine the pass maps and
/// re-arms that machine, not all of them. The regression below holds that at 65 and 650 machines.
@MainActor @Suite(.serialized)
struct SidebarRowsPassArmCostTests {
    static let localWorkspaces = 48

    struct Cost: CustomStringConvertible {
        var machines = 0, untrackedMs = 0.0, trackedMs = 0.0
        var armMs: Double { max(0, trackedMs - untrackedMs) }
        var description: String {
            String(format: "ROWSARM machines=%d untracked_ms=%.2f tracked_ms=%.2f arm_ms=%.2f", machines, untrackedMs, trackedMs, armMs)
        }
    }

    private static func drainMain() async { for _ in 0..<80 { await Task.yield() } }

    static func tree(_ name: String, workspaces count: Int) -> DaemonTree {
        let workspaces = (0..<count).map { index -> WorkspaceSnapshot in
            let pane = PaneSnapshot(id: PaneID(rawValue: UInt64(index + 1)), tabs: [TabSnapshot(surface: SurfaceID(rawValue: UInt64(index + 1)), title: "zsh")])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(index + 1)), layout: .leaf(pane.id), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(index + 1)), key: WorkspaceKey(rawValue: "\(name)-ws-\(index)"),
                                     name: "\(name) \(index)", screens: [screen])
        }
        var tree = DaemonTree(registryID: "s-\(name)", workspaces: workspaces)
        tree.personal = PersonalState(workspaces: (0..<count).map {
            PersonalWorkspace(sessionID: "s-\(name)", workspaceKey: WorkspaceKey(rawValue: "\(name)-ws-\($0)"), index: $0)
        })
        return tree
    }

    static func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
    static func ms(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    static func cost(machines: Int, runs: Int = 7) async throws -> Cost {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        for machine in 0..<machines {
            let destination = try SSHHost(destination: SSHDestination(parsing: "test@arm-\(machine).invalid")).named("Arm \(machine)")
            let remote = SSHMachineSession(host: destination, binary: URL(fileURLWithPath: "/usr/bin/false"),
                                           paths: SSHPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("cn-arm-unused-\(UUID().uuidString)")),
                                           environment: { [:] }, mainWork: services.mainWork)
            services.machines.add(remote)
            remote.daemon.store.apply(snapshot: tree("vm-\(machine)", workspaces: 2))
        }
        let store = services.machines.local.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: tree("local", workspaces: localWorkspaces))
        let controller = try #require(services.windows.openWindow(workspaces: (0..<localWorkspaces).map { "local-ws-\($0)" },
                                                                  frame: CGRect(x: 200, y: 200, width: 1600, height: 900)))
        defer { controller.teardown(); controller.window?.close() }
        for _ in 0..<50 where controller.workspaceContent == nil { await drainMain() }
        for _ in 0..<5 { await drainMain() }
        let window = controller.state
        func pass() { _ = SidebarBridge.passSections(services, window: window) }
        pass() // warm
        var untracked: [Double] = [], tracked: [Double] = []
        for _ in 0..<runs {
            var start = ContinuousClock.now
            pass()
            untracked.append(ms(.now - start))
            start = .now
            withObservationTracking { pass() } onChange: {}
            tracked.append(ms(.now - start))
        }
        return Cost(machines: machines, untrackedMs: median(untracked), trackedMs: median(tracked))
    }

    @Test(.timeLimit(.minutes(6)))
    func armingTheRowsPassMeasured() async throws {
        for machines in [0, 176, 650] { print(try await Self.cost(machines: machines)) }
    }

    /// A window's machines as the rows pass maps them: the local session and `machines` SSH machines of 2 workspaces.
    struct Fixture {
        let services: AppServices, remotes: [SSHMachineSession], window: WindowState
        let feed = SidebarRowFeed()
        var cache: RemoteSectionCache { feed.remoteSections }
        let controller: WindowController

        /// One rows pass over every machine's sections, tracked as `SidebarSameTurn` tracks it (the stale machines
        /// mapped first, outside the tracking: its `prepare`), then the feed's fill (outside the tracking, as the app runs it).
        func pass(cached: Bool = true, context: Int = 0, onChange: @escaping @Sendable () -> Void = {}) -> [SidebarRowSection] {
            timedPass(cached: cached, context: context, onChange: onChange).sections
        }

        /// The pass with its two halves timed: the tracked sections walk, and the fill (a walk of every row, by design).
        func timedPass(cached: Bool = true, context: Int = 0, tracked: Bool = true, onChange: @escaping @Sendable () -> Void = {}) -> (sections: [SidebarRowSection], sectionsMs: Double, fillMs: Double) {
            let start = ContinuousClock.now
            if cached { feed.refreshRemoteSections(passTracked: tracked) }
            let body = {
                feed.beginPass(inputs: [0] as [AnyHashable])
                return SidebarBridge.sections(services.machines, doc: services.sidebarDoc, profile: window.profileID,
                                              rows: feed.rowSource, listing: feed.listingSource,
                                              remote: cached ? RemoteSectionCache.Use(feed: feed, context: context) : nil)
            }
            // Untracked: a run while the pass's registration is armed (`syncNow`), as `SingleArmedTracking` runs it.
            let mapped = tracked ? withObservationTracking(body, onChange: onChange) : body()
            let filled = ContinuousClock.now
            let sections = feed.fill(mapped)
            return (sections, SidebarRowsPassArmCostTests.ms(filled - start), SidebarRowsPassArmCostTests.ms(.now - filled))
        }
    }

    static func fixture(machines: Int) async throws -> Fixture {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        var remotes: [SSHMachineSession] = []
        for machine in 0..<machines {
            let destination = try SSHHost(destination: SSHDestination(parsing: "test@cache-\(machine).invalid")).named("Cache \(machine)")
            let remote = SSHMachineSession(host: destination, binary: URL(fileURLWithPath: "/usr/bin/false"),
                                           paths: SSHPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("cn-cache-unused-\(UUID().uuidString)")),
                                           environment: { [:] }, mainWork: services.mainWork)
            services.machines.add(remote)
            remote.daemon.store.apply(snapshot: tree("vm-\(machine)", workspaces: 2))
            remotes.append(remote)
        }
        let store = services.machines.local.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: tree("local", workspaces: localWorkspaces))
        let controller = try #require(services.windows.openWindow(workspaces: (0..<localWorkspaces).map { "local-ws-\($0)" },
                                                                  frame: CGRect(x: 200, y: 200, width: 1600, height: 900)))
        for _ in 0..<50 where controller.workspaceContent == nil { await drainMain() }
        return Fixture(services: services, remotes: remotes, window: controller.state, controller: controller)
    }

    static func rows(_ sections: [SidebarRowSection], machine: String) -> [SidebarWorkspace] {
        sections.filter { if case .machine(let header) = $0.kind { header.id.rawValue == machine } else { false } }.flatMap(\.workspaces)
    }

    /// The pass after a change on one machine: its tracked sections walk with the cache and without (the walk of every
    /// machine, which armed every machine's observation), the fill after it (a walk of every row either way), and the
    /// machines the cache mapped again.
    struct Rerun: CustomStringConvertible {
        var machines = 0, remapped = 0, cachedMs = 0.0, walkMs = 0.0, fillMs = 0.0
        var description: String {
            String(format: "ROWSARM rerun machines=%d remapped=%d cached_ms=%.2f walk_ms=%.2f fill_ms=%.2f", machines, remapped, cachedMs, walkMs, fillMs)
        }
    }

    static func rerun(machines: Int, runs: Int = 5) async throws -> Rerun {
        let fixture = try await fixture(machines: machines)
        defer { fixture.controller.teardown(); fixture.controller.window?.close() }
        _ = fixture.pass()
        _ = fixture.pass() // the first pass mapped every machine in its tracking; this one maps each under its own
        var cached: [Double] = [], walk: [Double] = [], fill: [Double] = [], remapped = 0
        for run in 0..<runs {
            // One machine's workspaces change (a snapshot), then the pass runs.
            fixture.remotes[run % fixture.remotes.count].daemon.store.apply(snapshot: tree("vm-\(run % fixture.remotes.count)", workspaces: 2 + run % 2))
            let before = fixture.cache.computations + fixture.cache.refreshes
            let timed = fixture.timedPass()
            cached.append(timed.sectionsMs)
            fill.append(timed.fillMs)
            remapped = max(remapped, fixture.cache.computations + fixture.cache.refreshes - before)
            walk.append(fixture.timedPass(cached: false).sectionsMs)
            _ = fixture.pass() // the walk's pass named every row again; the cache's next pass starts from its own
        }
        return Rerun(machines: machines, remapped: remapped, cachedMs: median(cached), walkMs: median(walk), fillMs: median(fill))
    }

    /// A change on one machine re-maps (and re-arms) that machine only, so the tracked pass after it costs a fraction of
    /// the walk that mapped and armed every machine. What is left grows with the rows (the pass concatenates every
    /// machine's kept sections; the fill walks every row), not with the observation it arms.
    @Test(.timeLimit(.minutes(6)))
    func aChangeOnOneMachineRemapsOnlyThatMachine() async throws {
        let small = try await Self.rerun(machines: 65)
        let large = try await Self.rerun(machines: 650)
        print(small)
        print(large)
        #expect(small.remapped == 1 && large.remapped == 1, "machines mapped again after one machine's change: \(small) vs \(large)")
        #expect(large.cachedMs <= large.walkMs * 0.6, "the cached pass at 650 machines is not well under the walk: \(large)")
    }

    /// A cached machine's sections follow its changes, and the other machines keep their rows.
    @Test(.timeLimit(.minutes(3)))
    func aCachedMachineFollowsItsChangesAndOthersKeepTheirRows() async throws {
        let fixture = try await Self.fixture(machines: 8)
        defer { fixture.controller.teardown(); fixture.controller.window?.close() }
        _ = fixture.pass()
        let first = fixture.pass() // the first pass mapped every machine in its tracking; this one maps each under its own
        let ids = fixture.remotes.map(\.daemon.machineID)
        #expect(ids.allSatisfy { Self.rows(first, machine: $0).count == 2 }, "every machine lists its 2 workspaces")
        fixture.remotes[3].daemon.store.apply(snapshot: Self.tree("vm-3", workspaces: 3))
        let (computed, refreshed) = (fixture.cache.computations, fixture.cache.refreshes)
        let second = fixture.pass()
        #expect(fixture.cache.computations == computed && fixture.cache.refreshes - refreshed == 1, "the changed machine maps again, before the pass")
        #expect(Self.rows(second, machine: ids[3]).count == 3, "the changed machine lists its new workspace")
        for (index, id) in ids.enumerated() where index != 3 {
            #expect(Self.rows(second, machine: id).map(\.id) == Self.rows(first, machine: id).map(\.id), "machine \(index) kept its rows")
        }
        // Same as the walk without the cache.
        let walk = fixture.pass(cached: false)
        #expect(walk.map(\.workspaces).map { $0.map(\.id) } == second.map(\.workspaces).map { $0.map(\.id) })
        // A machine that leaves drops its slot.
        _ = fixture.services.machines.removeSSH(fixture.remotes[5].machineID)
        _ = fixture.pass() // the pass drops the slot of a machine that left
        #expect(fixture.cache.count == ids.count - 1)
    }

    nonisolated final class Fired: @unchecked Sendable { var count = 0 }

    /// The tracked pass wakes when one cached machine changes: its slot goes stale and the pass reads the revision.
    @Test(.timeLimit(.minutes(3)))
    func theRowsPassWakesWhenACachedMachineChanges() async throws {
        let fixture = try await Self.fixture(machines: 4)
        defer { fixture.controller.teardown(); fixture.controller.window?.close() }
        _ = fixture.pass()
        _ = fixture.pass() // every slot mapped and armed; this pass reuses them all
        let fired = Fired()
        _ = fixture.pass { fired.count += 1 }
        #expect(fired.count == 0)
        fixture.remotes[2].daemon.store.apply(snapshot: Self.tree("vm-2", workspaces: 3))
        #expect(fired.count >= 1, "the rows pass did not wake for a change on a cached machine")
        let (computed, refreshed) = (fixture.cache.computations, fixture.cache.refreshes)
        let after = fixture.pass()
        #expect(fixture.cache.computations == computed, "the changed machine mapped inside the pass's tracking")
        #expect(fixture.cache.refreshes - refreshed == 1)
        #expect(Self.rows(after, machine: fixture.remotes[2].daemon.machineID).count == 3)
    }

    /// A run while the pass's registration is armed (`syncNow`) is untracked: a machine it maps arms its own
    /// observation, so the armed pass (which read only the revision) still wakes when that machine changes.
    @Test(.timeLimit(.minutes(3)))
    func anUntrackedRunKeepsAMappedMachineObserved() async throws {
        let fixture = try await Self.fixture(machines: 4)
        defer { fixture.controller.teardown(); fixture.controller.window?.close() }
        _ = fixture.pass()
        _ = fixture.pass()
        let fired = Fired()
        _ = fixture.pass { fired.count += 1 } // the armed pass: it reads the revision, no machine's records
        let computed = fixture.cache.computations
        _ = fixture.timedPass(context: 1, tracked: false) // every machine maps again, untracked
        #expect(fixture.cache.computations - computed == 4)
        #expect(fired.count == 0)
        fixture.remotes[1].daemon.store.apply(snapshot: Self.tree("vm-1", workspaces: 3))
        #expect(fired.count >= 1, "a machine mapped in an untracked run went unobserved")
        let after = fixture.pass(context: 1)
        #expect(Self.rows(after, machine: fixture.remotes[1].daemon.machineID).count == 3)
    }

    /// A change of the pass's by-value inputs maps every machine again, inside the pass with no observation of its own
    /// (the pass's tracking holds its reads once); the next run maps each under its own, outside the pass, and the
    /// run after it maps none.
    @Test(.timeLimit(.minutes(3)))
    func aChangedContextMapsEveryMachineAgain() async throws {
        let fixture = try await Self.fixture(machines: 6)
        defer { fixture.controller.teardown(); fixture.controller.window?.close() }
        _ = fixture.pass()
        _ = fixture.pass()
        var (computed, refreshed) = (fixture.cache.computations, fixture.cache.refreshes)
        _ = fixture.pass(context: 1)
        #expect(fixture.cache.computations - computed == 6 && fixture.cache.refreshes == refreshed)
        (computed, refreshed) = (fixture.cache.computations, fixture.cache.refreshes)
        _ = fixture.pass(context: 1)
        #expect(fixture.cache.computations == computed && fixture.cache.refreshes - refreshed == 6)
        (computed, refreshed) = (fixture.cache.computations, fixture.cache.refreshes)
        let fired = Fired()
        _ = fixture.pass(context: 1) { fired.count += 1 }
        #expect(fixture.cache.computations == computed && fixture.cache.refreshes == refreshed)
        fixture.remotes[4].daemon.store.apply(snapshot: Self.tree("vm-4", workspaces: 3))
        #expect(fired.count >= 1, "the rows pass did not wake for a change after the inputs changed")
    }

    /// The last remote machine leaving drops its slot (no machine is left to start the pass).
    @Test(.timeLimit(.minutes(3)))
    func theLastMachineLeavingDropsItsSlot() async throws {
        let fixture = try await Self.fixture(machines: 1)
        defer { fixture.controller.teardown(); fixture.controller.window?.close() }
        _ = fixture.pass()
        #expect(fixture.cache.count == 1)
        _ = fixture.services.machines.removeSSH(fixture.remotes[0].machineID)
        _ = fixture.pass()
        #expect(fixture.cache.count == 0)
    }

    /// Every machine changed at once, as when an input every machine reads changes (the sidebar document, the
    /// personal order): every slot maps again before the pass, outside its tracking, so the pass arms the revision
    /// only and no machine is armed twice. And a change of the pass's inputs: every machine maps in the pass (armed
    /// once, by the pass), then before the next run. Each next to the walk's cost, at 650 machines.
    @Test(.timeLimit(.minutes(6)))
    func everyMachineMappedAgainCostsAboutTheWalk() async throws {
        let fixture = try await Self.fixture(machines: 650)
        defer { fixture.controller.teardown(); fixture.controller.window?.close() }
        _ = fixture.pass()
        var all: [Double] = [], walk: [Double] = [], keyed: [Double] = [], after: [Double] = []
        for run in 1...5 {
            // The inputs change (a space switch, a mute): every machine maps in the pass, then before the next.
            keyed.append(fixture.timedPass(context: run).sectionsMs)
            after.append(fixture.timedPass(context: run).sectionsMs)
            for (index, remote) in fixture.remotes.enumerated() {
                remote.daemon.store.apply(snapshot: Self.tree("vm-\(index)", workspaces: 2 + run % 2))
            }
            let (computed, refreshed) = (fixture.cache.computations, fixture.cache.refreshes)
            all.append(fixture.timedPass(context: run).sectionsMs)
            #expect(fixture.cache.computations == computed, "machines mapped inside the pass's tracking (armed twice)")
            #expect(fixture.cache.refreshes - refreshed == fixture.remotes.count)
            walk.append(fixture.timedPass(cached: false).sectionsMs)
            _ = fixture.pass(context: run) // the walk's pass named every row again; the cache's next pass starts from its own
        }
        let (allMs, walkMs, keyedMs, afterMs) = (Self.median(all), Self.median(walk), Self.median(keyed), Self.median(after))
        print(String(format: "ROWSARM allstale machines=650 cached_ms=%.2f keyed_ms=%.2f next_ms=%.2f walk_ms=%.2f", allMs, keyedMs, afterMs, walkMs))
        #expect(allMs <= walkMs * 1.5, "every machine mapped again costs well over the walk: \(allMs) vs \(walkMs)")
        #expect(keyedMs <= walkMs * 1.5 && afterMs <= walkMs * 1.5, "a change of the inputs costs well over the walk: \(keyedMs), \(afterMs) vs \(walkMs)")
    }
}
