import AppKit
import CmuxNextActions
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextCompat
@testable import CmuxNextDaemon
import Foundation
import Testing
import CmuxNextWakeups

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

    /// The pages the pool made, oldest first, and every level the events handed their subscribers.
    @MainActor final class Record {
        var made: [AgentPaneView] = []
        var levels: [MemoryPressureLevel] = []
    }

    /// A pool of a window's own on `source`, whose launch spare is parked. The body gets the pool, a Cmd-T (the pool's
    /// spare for the window's pane, or nil: the open makes its page cold) and the record.
    private static func withParkedSpare(stall: Bool = false, _ body: (NewTabSparePool, ManualMemoryPressureSource, () -> AgentPaneView?, Record) async throws -> Void) async throws {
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
        let pool = NewTabSparePool(services: services, memoryPressure: events)
        let record = Record()
        let observation = events.observe { record.levels.append($0); spareDbg(pool, "TEST record level \($0) count=\(record.levels.count)") }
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
        pool.idleInput = .milliseconds(100)
        pool.prewarm()
        pool.retarget(window)
        if stall { spareDbg(pool, "TEST main stall start"); Self.busyMain(0.5); spareDbg(pool, "TEST main stall end") } // a busy main thread at launch: the probe's answer and the launch warm's fire both wait for it
        try await PasswordManagerRouteTests.until({ pool.spare != nil }, within: .seconds(10), report: { "fixture: no launch spare (\(record.made.count) made)" })
        spareDbg(pool, "TEST fixture done: spare parked")
        let cmdT = { spareDbg(pool, "TEST cmdT"); return pool.take(for: window, size: NewTabSparePool.newTabContentSize(in: pane))?.view }
        try await body(pool, source, cmdT, record)
    }

    /// The kernel signals `level`, then goes back to normal with no event to the app. The next Cmd-T finds no spare (it
    /// opens cold), but its warm reads the level again and finds normal: the pool must make a spare, and the Cmd-T after it
    /// adopts that spare.
    @Test(arguments: [MemoryPressureLevel.warning, .critical])
    func aSpareComesBackWhenTheKernelNeverSignalsNormal(level: MemoryPressureLevel) async throws {
        try await Self.withParkedSpare { pool, source, cmdT, record in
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
            #expect(adopted != nil && record.made.count > made && adopted === record.made.last,
                    "the Cmd-T after the pressure ended did not adopt the new spare (\(record.made.count - made) made)")
        }
    }

    /// While the level stays at `level`, each Cmd-T finds no spare and makes the pool read the level once more, and
    /// nothing warms after that read: past several quiet-input windows and a second Cmd-T, no spare was made and the
    /// pool still holds the pressure. Only a normal reading brings the spare back, here the kernel's normal event (the
    /// other route, a read that finds normal, is ``aSpareComesBackWhenTheKernelNeverSignalsNormal(level:)``).
    @Test(arguments: [MemoryPressureLevel.warning, .critical], 0..<20)
    func noSpareIsMadeWhileThePressureLasts(level: MemoryPressureLevel, rep: Int) async throws {
        try await Self.withParkedSpare { pool, source, cmdT, record in
            spareDbg(pool, "TEST case noSpare level=\(level) rep=\(rep)")
            defer { spareDbg(pool, "TEST end noSpare level=\(level) rep=\(rep) levels=\(record.levels)") }
            source.level = level
            source.send(level)
            try #require(pool.spares.isEmpty && pool.pressured, "fixture: memory pressure (\(level)) did not drop the spare")
            let made = record.made.count, delivered = record.levels.count
            let quiet = pool.idleInput * 3 + .milliseconds(100) // three quiet-input windows: a warm the pool armed would run in the first

            for press in 1...2 {
                let cold = cmdT()
                #expect(cold == nil, "Cmd-T \(press) under memory pressure (\(level)) found a spare")
                await Self.until { record.levels.count >= delivered + press }
                let reread = Array(record.levels.dropFirst(delivered))
                #expect(reread == Array(repeating: level, count: press), "Cmd-T \(press) did not make the pool read the level once: \(record.levels)")
                // A condition that must stay false: the wait runs its whole bound.
                await Self.until({ record.made.count > made || pool.spare != nil }, within: quiet)
                #expect(record.made.count == made && pool.spares.isEmpty && pool.pressured, """
                    after Cmd-T \(press) a spare was made, or the pool let go of the pressure, while the level was still \
                    \(level) (\(record.made.count - made) made, memory_pressure \(pool.pressured))
                    """)
            }
            #expect(record.levels.count == delivered + 2, "the pool read the level with no Cmd-T asking for a page: \(record.levels)")

            source.level = .normal
            source.send(.normal)
            await Self.until { pool.spare != nil }
            #expect(pool.spare != nil && !pool.pressured, "no spare after the kernel's normal event")
            #expect(cmdT() === record.made.last, "the Cmd-T after the normal event did not adopt the new spare")
        }
    }

    /// DEBUG: the same with the main thread busy for 350 ms right after the launch warm was armed.
    @Test(arguments: [MemoryPressureLevel.warning, .critical], 0..<5)
    func busyLaunchThenPressure(level: MemoryPressureLevel, rep: Int) async throws {
        try await Self.withParkedSpare(stall: true) { pool, source, cmdT, record in
            spareDbg(pool, "TEST case busy level=\(level) rep=\(rep)")
            defer { spareDbg(pool, "TEST end busy level=\(level) rep=\(rep) levels=\(record.levels)") }
            source.level = level
            source.send(level)
            try #require(pool.spares.isEmpty && pool.pressured, "fixture: memory pressure (\(level)) did not drop the spare")
            let delivered = record.levels.count
            await Self.until({ record.levels.count > delivered }, within: .milliseconds(500))
            #expect(record.levels.count == delivered, "BUSY: the pool read the level with no Cmd-T asking: \(record.levels)")
            #expect(cmdT() == nil)
            await Self.until({ record.levels.count > delivered }, within: .milliseconds(500))
            #expect(record.levels.count == delivered + 1, "BUSY: Cmd-T read count: \(record.levels)")
        }
    }

    /// Holds the main thread (a synchronous function: `Thread.sleep` is unavailable in an async one).
    private static func busyMain(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }

    /// Waits for a state the pool's own timers reach: a poll bounded by a deadline, never a fixed sleep.
    private static func until(_ reached: () -> Bool, within limit: Duration = .seconds(10)) async {
        let deadline = ContinuousClock.now.advanced(by: limit)
        while !reached(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }
}
