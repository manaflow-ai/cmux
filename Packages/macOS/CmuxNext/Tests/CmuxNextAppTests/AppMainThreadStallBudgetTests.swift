import AppKit
import CmuxNextAgentActivity
import CmuxNextBridge
@testable import CmuxNextApp
import CmuxNextCompat
import CmuxNextControl
@testable import CmuxNextDaemon
import CmuxNextDesign
import Darwin
import Foundation
import Testing

/// RFD 0225 gap 6, "Main-actor app work (CmuxNextApp): only the lint; no stall budget". Leo, 2026-11-25: "Ok well
/// we can't be letting important rfds like that take breaks unless I put in fleet wide pauses, esp when this is
/// stuff that materially improves the app".
///
/// The whole app (`PinnedPageTests.withApp`: `AppServices`, its window, a same-tree daemon) at the largest real
/// user's scale, 1,100 workspaces each on one agent chat, timed by the app's own `MainThreadWatchdog`: every
/// main-thread run-loop turn from the step to the app settling again (its observers, layout, the display commit).
/// Each flow is one app path that scales with workspaces:
///   tree    the daemon's 1,100-workspace snapshot lands (launch, reconnect);
///   resync  five snapshots that rename one workspace each (the incremental resync);
///   switch  30 workspace switches across the list (the window, its sidebar selection, the tab strip).
/// A flow fails when one main-thread turn runs past 250 ms (the RFD's main-actor budget), times this host's
/// measured contention (1 to 3). A 400 ms block first proves the watchdog sees a stall, so a blind run fails.
/// Prints one `APP-STALL-BUDGET` line per flow.
@MainActor @Suite(.serialized, .timeLimit(.minutes(5)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct AppMainThreadStallBudgetTests {
    nonisolated static let workspaces = 1_100
    nonisolated static let budgetMs = 250.0
    nonisolated static let probeMs = 400.0
    nonisolated static let switches = 30

    /// Every finished stall's length the watchdog recorded, in ms.
    nonisolated final class Stalls: Sendable {
        let ms = Mutex<[Double]>([])
        func take() -> [Double] { ms.withLock { let all = $0; $0 = []; return all } }
    }

    /// A 1,100-workspace tree of agent chats, as the daemon sends a heavy user's (SidebarChiefFixture's shape).
    /// `renamed`: that workspace's name changes, as a resync after a rename carries it.
    nonisolated static func tree(renamed: Int? = nil) -> DaemonTree {
        var trees: [WorkspaceSnapshot] = []
        trees.reserveCapacity(workspaces)
        for i in 0..<workspaces {
            let id = UInt64(900_000 + i)
            var tab = TabSnapshot(surface: SurfaceID(rawValue: id), kind: .conversation, cwd: nil)
            tab.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:stall-budget", session: "stall-\(i)", harness: "claude"))
            let pane = PaneSnapshot(id: PaneID(rawValue: id), tabs: [tab])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: id), layout: .leaf(PaneID(rawValue: id)), panes: [pane])
            let name = i == renamed ? "Renamed workspace \(i)" : "Agent workspace \(i)"
            trees.append(WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: nil, name: name, screens: [screen]))
        }
        return DaemonTree(workspaces: trees)
    }

    /// Runs `step` inside one main run-loop turn, then the run loop for `settle` so the app's follow-on work
    /// (main-queue blocks, observers, layout, the display commit) runs and is timed too.
    nonisolated static func onRunLoop(settle: Double = 0.25, _ step: @escaping @MainActor () -> Void) {
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) { MainActor.assumeIsolated { step() } }
        CFRunLoopWakeUp(CFRunLoopGetMain())
        CFRunLoopRunInMode(.defaultMode, settle, false)
    }

    /// Wall over thread CPU of a 40 ms spin on this thread, clamped 1...3: how much this host slows the main
    /// thread right now (scale-fixture-bench.py's `contention`).
    nonisolated static func contention() -> Double {
        func cpu() -> Double {
            var spec = timespec()
            clock_gettime(CLOCK_THREAD_CPUTIME_ID, &spec)
            return Double(spec.tv_sec) + Double(spec.tv_nsec) / 1e9
        }
        let wall0 = ContinuousClock.now, cpu0 = cpu()
        var x = 0.0
        while cpu() - cpu0 < 0.04 { x += 1 }
        let elapsed = ContinuousClock.now - wall0
        let wall = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        _ = x
        return min(3, max(1, wall / max(cpu() - cpu0, 1e-6)))
    }

    nonisolated static func line(_ flow: String, _ stalls: [Double], budget: Double, factor: Double) -> String {
        String(format: "APP-STALL-BUDGET %@ n=%d stalls_over50ms=%d max_ms=%.1f budget_ms=%.0f contention=%.2f",
               flow, workspaces, stalls.count, stalls.max() ?? 0, budget, factor)
    }

    @Test func appWorkAtElevenHundredWorkspacesNeverStallsTheMainThreadPastBudget() async throws {
        try await AppHarnessWindows.withApp { services, _ in
            try await PinnedPageTests.until({ !services.windows.registry.isLaunching }, within: .seconds(60))
            let controller = try #require(services.windows.active)
            let store = services.daemon.store

            let stalls = Stalls()
            let watchdog = MainThreadWatchdog(configuration: .init(threshold: .milliseconds(50), sampleStacks: false, logStalls: false,
                                                                   hangAssertThreshold: nil))
            watchdog.onStall = { record in
                let ms = Double(record.duration.components.seconds) * 1_000 + Double(record.duration.components.attoseconds) / 1e15
                stalls.ms.withLock { $0.append(ms) }
            }
            watchdog.start()
            defer { watchdog.stop() }

            // The probe: a blind watchdog fails the test, never passes it.
            Self.onRunLoop { forcedMainThreadHangForE2E(.milliseconds(Int(Self.probeMs))) }
            let probe = stalls.take()
            try #require((probe.max() ?? 0) >= Self.probeMs * 0.9, "the watchdog missed a \(Int(Self.probeMs)) ms block: \(probe)")

            var results: [(String, [Double], Double, Double)] = []
            @MainActor
            func flow(_ name: String, _ body: @MainActor () throws -> Void) rethrows {
                let factor = Self.contention()
                _ = stalls.take()
                try body()
                Self.onRunLoop(settle: 0.5) {}
                let seen = stalls.take()
                let budget = Self.budgetMs * factor
                results.append((name, seen, budget, factor))
                print(Self.line(name, seen, budget: budget, factor: factor))
            }

            let full = Self.tree()
            try flow("tree") {
                Self.onRunLoop { store.apply(snapshot: full) }
                try #require(store.workspaces.count >= Self.workspaces, "the store holds \(store.workspaces.count) workspaces")
            }
            flow("resync") {
                for k in 0..<5 {
                    let renamed = Self.tree(renamed: k * 211)
                    Self.onRunLoop { store.apply(snapshot: renamed) }
                }
            }
            let ids = store.workspaces.map(\.id)
            let switchTimer = DebugWorkspaceSwitch.timer
            switchTimer.start()
            flow("switch") {
                for k in 0..<Self.switches {
                    let id = ids[(k * 37) % ids.count]
                    DebugWorkspaceSwitch.began(controller)
                    // Let each switch's sidebar, layout, theme, and display follow-up work finish before
                    // starting the next cold workspace. A 50 ms window overlaps those turns and measures
                    // accumulated work as one stall instead of the cost of a completed switch.
                    Self.onRunLoop(settle: 0.25) { controller.showWorkspace(requested: id) }
                }
            }
            Self.onRunLoop(settle: 1.0) {}
            for (index, sample) in switchTimer.samples.enumerated() {
                print("APP-STALL-SWITCH-STAGE index=\(index) kind=\(switchTimer.kinds[index]) sample=\(sample)")
            }
            switchTimer.stop()

            for (name, seen, budget, factor) in results {
                let worst = seen.max() ?? 0
                #expect(worst < budget, "\(name): a main-thread turn took \(Int(worst)) ms at \(Self.workspaces) workspaces (budget \(Int(budget)) ms at contention \(String(format: "%.2f", factor)))")
            }
        }
    }
}
