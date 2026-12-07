import AppKit
import CmuxNextActions
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextWakeups
import Foundation
import Testing

/// New Tab spare after memory pressure (2026-12-02, dev build 2f86d4d7 on a loaded 32 GB Mac): one minute after launch
/// the hibernation pass read a warning level (`memory pressure warning` in the log) and the pool dropped its spare. The
/// kernel was back at normal 40 s later (`hidden page trim: pressure notice` is sent only at normal), but its normal
/// event never reached the app (the kernel signals some processes only), so the pool kept its pressure for the rest of
/// the run: `debug.new_tab` showed `spares: []` for the whole run, and each Cmd-T made its page cold (16 blank frames,
/// content at +869 ms, against 66 ms for an adopted spare).
///
/// The source here is the kernel's: `level` is what a read of the level gives, `send` is the kernel's event. Cmd-T is the
/// pool call that `NewTabPage.open` makes (`take(for:size:)`); the pages are inert stand-ins for WebKit's.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct NewTabSparePressureTests {
    private static func tree() -> DaemonTree {
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: [TabSnapshot(surface: SurfaceID(rawValue: 1), title: "~")])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(pane.id), panes: [pane])
        var tree = DaemonTree(registryID: "s-local", workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: "spare-pressure-ws"), name: "pressure", screens: [screen]),
        ])
        tree.personal = PersonalState(workspaces: [PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: "spare-pressure-ws"), index: 0)])
        return tree
    }

    /// The pages the pool made, oldest first, and every level the events handed a subscriber (each change once).
    @MainActor final class Record {
        var made: [AgentPaneView] = []
        var levels: [MemoryPressureLevel] = []
    }

    /// A pool of a window's own on `events` (fed by `source`), whose launch spare is parked. `cmdT` is the pool's spare
    /// for the window's pane, or nil: the open makes its page cold.
    struct Rig {
        let pool: NewTabSparePool
        let source: ManualMemoryPressureSource
        let events: MemoryPressureEvents
        let window: NSWindow
        let cmdT: () -> AgentPaneView?
        let record: Record
    }

    /// Runs `body` on a ``Rig`` whose launch spare is parked, at a normal level. `busyLaunch`: the main thread is busy
    /// from the moment the pool armed its launch warm until that warm's deadline fired, as on a loaded Mac, and the
    /// quiet-input wait is long enough that a warm armed before the body starts fires inside it.
    static func withParkedSpare(busyLaunch: Bool = false, _ body: (Rig) async throws -> Void) async throws {
        _ = NSApplication.shared
        // A page source with no bundle (the Debug dev server origin) and no acpmux: the pool makes pages.
        let services = AppServices(environment: AppEnvironment.current([:]), agentPaneEnvironment: [
            AgentPaneSource.devURLVariable: "http://127.0.0.1:9", "CMUX_NEXT_AGENT_PANE_MOCK": "1",
        ])
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        let store = services.machines.local.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: tree())
        let controller = try #require(services.windows.openWindow(workspaces: ["spare-pressure-ws"], frame: CGRect(x: 200, y: 200, width: 1100, height: 720)))
        let folder = FileManager.default.temporaryDirectory.appending(path: "spare-pressure-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = ManualMemoryPressureSource()
        source.level = .normal
        let events = MemoryPressureEvents(source: source)
        events.refresh() // the level the app starts under, as its composition root reads it (AppServices+AfterFirstFrame)
        let pool = NewTabSparePool(services: services, memoryPressure: events)
        let record = Record()
        let observation = events.observe { record.levels.append($0) }
        defer {
            observation.cancel()
            pool.makeSpare = nil
            pool.dropAll()
            record.made.forEach { $0.close() }
            controller.teardown()
            controller.window?.close()
            try? FileManager.default.removeItem(at: folder)
        }
        try await PasswordManagerRouteTests.until({ controller.workspaceContent?.panes.count == 1 }, within: .seconds(5))
        let content = try #require(controller.workspaceContent)
        content.contentView.layoutSubtreeIfNeeded()
        let window = try #require(controller.window)
        let pane = try #require(content.panes.values.first)
        try #require(services.agentTabs.canHostChat, "fixture: no agent page source")

        // An inert page stands in for WebKit's (as `NewTabRapidPairTests.filledPool`): loaded and painted.
        let html = folder.appending(path: "index.html")
        try Data("<html><body>New Tab spare fixture</body></html>".utf8).write(to: html)
        pool.makeSpare = { page in
            let model = AgentPaneModel(host: services.agentTabs.host, newTab: page)
            guard let view = AgentPaneView(model: model, source: .bundled(html)) else { return nil }
            model.hasHandshake = true
            model.markPainted()
            view.redraw.nextFrameOverride = { body in body() }
            record.made.append(view)
            return view
        }
        pool.webKit.request = {} // WebKit's setup answers at once (a wedged sandboxd is NewTabPrewarmStallTests')
        pool.idleInput = busyLaunch ? .milliseconds(300) : .milliseconds(100)
        let fired = Self.warmFires()
        pool.prewarm()
        pool.retarget(window)
        // The launch warm's deadline (`openSettle`) fires while WebKit's answer, which arms the warm again, waits for the main thread.
        if busyLaunch { try Self.holdMainUntilTheWarmFired(after: fired) }
        try await PasswordManagerRouteTests.until({ pool.spare != nil }, within: .seconds(10), report: { "fixture: no launch spare (\(record.made.count) made)" })
        let cmdT = { pool.take(for: window, size: NewTabSparePool.newTabContentSize(in: pane))?.view }
        try await body(Rig(pool: pool, source: source, events: events, window: window, cmdT: cmdT, record: record))
    }

    /// The kernel signals `level`, then goes back to normal with no event to the app. The next Cmd-T finds no spare (it
    /// opens cold), but its warm reads the level again and finds normal: the pool must make a spare, and the Cmd-T after it
    /// adopts that spare.
    @Test(arguments: [MemoryPressureLevel.warning, .critical])
    func aSpareComesBackWhenTheKernelNeverSignalsNormal(level: MemoryPressureLevel) async throws {
        try await Self.withParkedSpare { rig in
            let (pool, source, cmdT, record) = (rig.pool, rig.source, rig.cmdT, rig.record)
            source.level = level
            source.send(level)
            try #require(pool.spares.isEmpty && pool.pressured, "fixture: memory pressure (\(level)) did not drop the spare")
            source.level = .normal // and no event: the kernel's normal event never comes

            let cold = cmdT()
            #expect(cold == nil, "the first Cmd-T after the drop found a spare")
            let made = record.made.count
            await Self.until { pool.spare != nil }
            #expect(pool.spare != nil, """
                no spare came back after memory pressure (\(level)) ended: the pool still holds it (memory_pressure \
                \(pool.pressured)) and every Cmd-T of the run opens cold; levels handed out: \(record.levels)
                """)
            #expect(record.levels.last == .normal, "the other subscribers never got the normal level: \(record.levels)")
            let adopted = cmdT()
            #expect(adopted != nil && record.made.dropFirst(made).contains { $0 === adopted },
                    "the Cmd-T after the pressure ended did not adopt a new spare (\(record.made.count - made) made)")
        }
    }

    /// While the level stays at `level`, each Cmd-T finds no spare and its warm reads the level once more (one `sysctl`
    /// at the source), and that reading hands no subscriber anything (the level did not change): no drop, no report, and
    /// nothing warms. Past several quiet-input windows and a second Cmd-T, no spare was made and the pool still holds the
    /// pressure. Only a normal reading brings the spare back, here the kernel's normal event (the other route, a read
    /// that finds normal, is ``aSpareComesBackWhenTheKernelNeverSignalsNormal(level:)``).
    @Test(arguments: [MemoryPressureLevel.warning, .critical])
    func noSpareIsMadeWhileThePressureLasts(level: MemoryPressureLevel) async throws {
        try await Self.withParkedSpare { rig in
            let (pool, source, cmdT, record) = (rig.pool, rig.source, rig.cmdT, rig.record)
            source.level = level
            source.send(level)
            try #require(pool.spares.isEmpty && pool.pressured, "fixture: memory pressure (\(level)) did not drop the spare")
            let made = record.made.count, delivered = record.levels.count, reads = source.reads
            let quiet = pool.idleInput * 3 + .milliseconds(100) // three quiet-input windows: a warm the pool armed would run in the first

            for press in 1...2 {
                let cold = cmdT()
                #expect(cold == nil, "Cmd-T \(press) under memory pressure (\(level)) found a spare")
                await Self.until { source.reads >= reads + press }
                #expect(source.reads == reads + press, "Cmd-T \(press) did not make the pool read the level once (\(source.reads - reads) reads)")
                // A condition that must stay false: the wait runs its whole bound.
                await Self.until({ record.made.count > made || pool.spare != nil || record.levels.count > delivered }, within: quiet)
                #expect(record.made.count == made && pool.spares.isEmpty && pool.pressured, """
                    after Cmd-T \(press) a spare was made, or the pool let go of the pressure, while the level was still \
                    \(level) (\(record.made.count - made) made, memory_pressure \(pool.pressured))
                    """)
                #expect(record.levels.count == delivered, "a reading that repeated \(level) was handed out again: \(record.levels)")
            }
            #expect(source.reads == reads + 2, "the pool read the level with no Cmd-T asking for a page (\(source.reads - reads) reads)")

            source.level = .normal
            source.send(.normal)
            await Self.until { pool.spare != nil }
            #expect(pool.spare != nil && !pool.pressured, "no spare after the kernel's normal event")
            let adoptedAfterNormal = cmdT()
            #expect(adoptedAfterNormal != nil && record.made.dropFirst(made).contains { $0 === adoptedAfterNormal },
                    "the Cmd-T after the normal event did not adopt a new spare")
        }
    }

    /// A main thread busy at launch (a loaded Mac): the launch warm's deadline fires, and its warm waits for the main
    /// thread behind WebKit's answer, which arms the warm again. One warm runs, the latest arm's, and nothing is left
    /// armed once the spare is parked, so after the kernel's `level` event the pool reads the level only when a Cmd-T
    /// asks, once. Before, both warms ran: the launch one made the spare and the answer's read the level after the event
    /// with no Cmd-T asking (this suite's first run, ultra2, 2026-12-02: four levels handed out where three were asked for).
    @Test(arguments: [MemoryPressureLevel.warning, .critical])
    func aWarmArmedBeforeThePressureReadsNothingAfterIt(level: MemoryPressureLevel) async throws {
        try await Self.withParkedSpare(busyLaunch: true) { rig in
            let (pool, source, cmdT) = (rig.pool, rig.source, rig.cmdT)
            source.level = level
            source.send(level)
            try #require(pool.spares.isEmpty && pool.pressured, "fixture: memory pressure (\(level)) did not drop the spare")
            let reads = source.reads
            // A condition that must stay false: the wait runs its whole bound, past the warm the launch armed.
            await Self.until({ source.reads > reads }, within: pool.idleInput * 3 + .milliseconds(100))
            #expect(source.reads == reads, "a warm armed before the \(level) event read the level after it, with no Cmd-T asking (\(source.reads - reads) reads)")
            #expect(cmdT() == nil, "the Cmd-T under memory pressure (\(level)) found a spare")
            await Self.until { source.reads > reads }
            #expect(source.reads == reads + 1, "the Cmd-T did not make the pool read the level once (\(source.reads - reads) reads)")
        }
    }

    /// The kernel signals `level`, then goes back to normal with no event; a Cmd-T's warm reads normal and the spare
    /// comes back (``aSpareComesBackWhenTheKernelNeverSignalsNormal(level:)``). That reading hands the pool normal in the
    /// middle of its own warm, which goes on to make the spare: the normal arms no warm more, so nothing is left armed,
    /// and when the kernel signals `level` again the pool reads the level only when a Cmd-T asks. Before, the normal
    /// armed one more warm, which fired after the second event and read the level with no Cmd-T asking.
    @Test(arguments: [MemoryPressureLevel.warning, .critical])
    func aSpareThatCameBackLeavesNoWarmArmed(level: MemoryPressureLevel) async throws {
        try await Self.withParkedSpare { rig in
            let (pool, source, cmdT, record) = (rig.pool, rig.source, rig.cmdT, rig.record)
            source.level = level
            source.send(level)
            try #require(pool.spares.isEmpty && pool.pressured, "fixture: memory pressure (\(level)) did not drop the spare")
            source.level = .normal // and no event
            pool.idleInput = .milliseconds(300) // an arm left by the warm fires well after the event below
            let made = record.made.count
            #expect(cmdT() == nil, "the first Cmd-T after the drop found a spare")
            await Self.until { record.made.count > made && pool.spare != nil }
            try #require(pool.spare != nil && !pool.pressured, "fixture: no spare came back after the read found normal")

            source.level = level
            source.send(level)
            try #require(pool.spares.isEmpty && pool.pressured, "fixture: the second \(level) event did not drop the spare")
            let reads = source.reads
            // A condition that must stay false: the wait runs its whole bound, past a warm the read armed.
            await Self.until({ source.reads > reads }, within: pool.idleInput * 3 + .milliseconds(100))
            #expect(source.reads == reads, "a warm armed before the second \(level) event read the level after it, with no Cmd-T asking (\(source.reads - reads) reads)")
        }
    }

    /// How many times a pool's warm deadline fired in this process: the wakeup ledger counts a fire once its timer
    /// claimed it, before the warm reaches the main actor. The ledger names the owner, not the pool (a test seam on the
    /// pool would not build at the base the red runs on), so the hold also outlasts this pool's own deadline.
    private static func warmFires() -> UInt64 {
        WakeupLedger.shared.snapshot().filter { $0.owner == "NewTabSparePool.warm" }.reduce(0) { $0 + $1.count }
    }

    /// Blocks the main thread, as a loaded Mac's launch does, until a warm deadline fired after `fires` and the launch
    /// warm's deadline passed: `openSettle` and its timer's leeway, a tenth (`Thread.sleep` is not allowed in an async
    /// function).
    private static func holdMainUntilTheWarmFired(after fires: UInt64) throws {
        let start = ContinuousClock.now, deadline = NewTabSparePool.openSettle * 1.2
        while warmFires() <= fires || ContinuousClock.now - start < deadline, ContinuousClock.now - start < .seconds(5) {
            Thread.sleep(forTimeInterval: 0.001)
        }
        try #require(warmFires() > fires, "fixture: the launch warm's deadline never fired")
    }

    /// Waits for a state the pool's own timers reach: a poll bounded by a deadline, never a fixed sleep.
    static func until(_ reached: () -> Bool, within limit: Duration = .seconds(10)) async {
        let deadline = ContinuousClock.now.advanced(by: limit)
        while !reached(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }
}
