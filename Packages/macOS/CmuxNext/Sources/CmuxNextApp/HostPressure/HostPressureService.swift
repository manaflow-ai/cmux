import CmuxNextCompat
import CmuxNextDesign
import CmuxNextEngine
import CmuxNextHostPressureTunables
import AppKit
import Observation
import os

/// The host's pressure for every window (cmuxterm-hq#2995; Leo: "warn a bit
/// earlier", "just warn for now"): one `HostPressureMonitor` for the app, on
/// this Mac's own numbers, and the level the windows' top-row indicator shows.
///
/// Stop condition: it runs while a window's indicator subscribes
/// (`subscribe()`: the Debug toggle `hostPressure.enabled` is on and that window
/// can be seen), and stops when the last one unsubscribes (toggle off, or every
/// window hidden, minimized, occluded or closed) and at quit (`stop()`). Cleanup: the monitor cancels its memory
/// pressure source, its timer and any read in flight, and drops a level change
/// still queued.
@MainActor @Observable
final class HostPressureService {
    /// The app's one service, made by the first window's indicator.
    private static var current: HostPressureService?

    static func shared() -> HostPressureService {
        if let current { return current }
        let service = HostPressureService()
        current = service
        return service
    }

    /// The level the windows show: Debug Settings' forced level, else the monitor's.
    var level: HostPressureLevel { forced?.level ?? monitored }
    /// The numbers behind it (the popover's), nil until the first read.
    var verdict: HostBudgetVerdict? { forced.flatMap { $0.level.map(Self.sample) } ?? monitoredVerdict.map(withEngineLoad) }

    /// Counts the times the shown level entered critical (a forced level included). A window that
    /// closed its banner keeps it closed while this stays the same: until the level falls below
    /// critical, the monitor stops (its level resets to normal) or a force changes the shown level.
    private(set) var criticalSpell = 0
    @ObservationIgnored private var lastLevel = HostPressureLevel.normal
    private var monitored = HostPressureLevel.normal
    private var monitoredVerdict: HostBudgetVerdict?
    /// The agent engine's running chats (each with a Stop) and its process count, read again with each
    /// verdict above normal (``readEngineLoad()``); nil at normal or without the engine.
    private var engineLoad: EngineLoad?
    @ObservationIgnored private var engineRead: Task<Void, Never>?
    private var forced: HostPressureForce?
    @ObservationIgnored private let monitor: HostPressureMonitor
    @ObservationIgnored private var forceObservation: Task<Void, Never>?
    @ObservationIgnored private var subscribers = 0
    @ObservationIgnored private var running = false
    @ObservationIgnored private var quitObservation: Task<Void, Never>?
    /// The last start or stop hop: each waits for the one before, so a window closing and
    /// another opening reach the monitor in order.
    @ObservationIgnored private var lifecycle: Task<Void, Never>?
    /// Bumped by each start and stop: a start hop whose number is no longer current when its turn
    /// comes (the last window left first) starts nothing.
    @ObservationIgnored private var lifecycleGeneration = 0
    /// The generation the monitor should run for, read by the monitor actor itself right before it
    /// builds its timer, so a stop issued while a start hop is in flight wins.
    @ObservationIgnored private let wanted = OSAllocatedUnfairLock(initialState: 0)

    /// No agent daemon adds its load term now: the monitor reads this Mac's own numbers only.
    init(store: TunableStore = .shared) {
        monitor = HostPressureMonitor(source: LocalHostPressureSource())
        // task-owner: the service (cancelled in stop()); event-driven (Observation of the tunable store)
        forceObservation = Task { [weak self] in
            for await force in ObservationStream({ HostPressureTunables.force.value(in: store) }) {
                guard let self else { return }
                forced = force == .off ? nil : force
                noteLevel()
            }
        }
        // task-owner: the service (cancelled in stop()); event-driven (the app's quit notification)
        quitObservation = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: NSApplication.willTerminateNotification) {
                self?.stop()
            }
        }
    }

    /// How many windows' indicators are subscribed, and whether the monitor (and its timer) runs.
    var subscriberCount: Int { subscribers }
    /// Whether Debug Settings forces the level (its sessions are samples, with no Stop).
    var isForced: Bool { forced != nil }
    /// Whether the monitor itself runs (its timer and source exist), after the hops so far.
    func monitorIsRunning() async -> Bool {
        await lifecycle?.value
        return await monitor.isRunning
    }

    /// A window's indicator joined: the monitor runs while one is subscribed.
    func subscribe() {
        subscribers += 1
        updateRunning()
    }

    /// A window's indicator left its window.
    func unsubscribe() {
        subscribers = max(0, subscribers - 1)
        updateRunning()
    }

    private func updateRunning() {
        if subscribers > 0, !running {
            running = true
            lifecycleGeneration += 1
            let (monitor, previous, generation, wanted) = (monitor, lifecycle, lifecycleGeneration, wanted)
            wanted.withLock { $0 = generation }
            // task-owner: one hop to start the monitor, after the previous hop; it ends when the monitor has started
            lifecycle = Task { [weak self] in
                await previous?.value
                guard let self, lifecycleGeneration == generation else { return }
                await monitor.start(while: { wanted.withLock { $0 } == generation }) { [weak self] level, verdict in
                    self?.monitored = level
                    self?.monitoredVerdict = verdict
                    self?.noteLevel()
                    self?.readEngineLoad()
                }
            }
        } else if subscribers == 0, running {
            stopMonitor()
        }
    }

    /// At quit: stops the monitor, the Debug Settings observation and the quit observer.
    func stop() {
        forceObservation?.cancel()
        forceObservation = nil
        quitObservation?.cancel()
        quitObservation = nil
        subscribers = 0
        if running { stopMonitor() }
    }

    private func stopMonitor() {
        running = false
        lifecycleGeneration += 1
        let generation = lifecycleGeneration
        wanted.withLock { $0 = generation }
        monitored = .normal
        monitoredVerdict = nil
        noteLevel()
        let (monitor, previous) = (monitor, lifecycle)
        // task-owner: one hop to stop the monitor, after the previous hop; it ends when its source and timer are cancelled
        lifecycle = Task {
            await previous?.value
            await monitor.stop()
        }
    }

    /// Starts a new critical spell when the shown level enters critical.
    private func noteLevel() {
        if level == .critical, lastLevel != .critical { criticalSpell += 1 }
        lastLevel = level
    }

    /// Stops one session's agent (the engine's `thread.stop`, resumable); false when the session is not
    /// a chat the engine lists, the engine refused, or it is not running. A forced level's sessions are
    /// samples, so their Stop asks nothing.
    func stopSession(_ session: HostBudgetSession) async -> Bool {
        guard forced == nil, let chats = EngineChats.shared, chats.row(session.sessionId) != nil else { return false }
        do {
            try await chats.dispatch(EngineThreadCommand.stop(thread: session.sessionId, reason: "host pressure"))
            return true
        } catch {
            return false
        }
    }

    struct EngineLoad: Equatable {
        var sessions: [HostBudgetSession]
        /// The processes under the engine (its agents and their tools), the engine itself left out.
        var processes: Int?
    }

    private nonisolated struct ProcessTree: Decodable, Sendable {
        nonisolated struct Entry: Decodable, Sendable { let pid: Int }
        let serverPid: Int
        let processes: [Entry]
    }

    /// The monitor's verdict with the engine's running chats as its sessions: the engine has no
    /// per-chat process count on macOS (its per-chat attribution is Linux cgroups), so each chat's
    /// process column is unknown and the engine's whole process count shows beside the turns.
    private func withEngineLoad(_ verdict: HostBudgetVerdict) -> HostBudgetVerdict {
        guard let engineLoad else { return verdict }
        var merged = verdict
        merged.top = engineLoad.sessions.isEmpty ? nil : engineLoad.sessions
        merged.localTurns = engineLoad.sessions.count
        merged.backgroundProcesses = engineLoad.processes
        return merged
    }

    /// Reads the engine's running chats and process tree once per verdict above normal (one read at
    /// a time); never starts the engine.
    private func readEngineLoad() {
        guard monitored != .normal, let chats = EngineChats.shared else {
            engineLoad = nil
            return
        }
        guard engineRead == nil else { return }
        // task-owner: one bounded engine read per verdict; the next verdict starts the next one
        engineRead = Task { [weak self] in
            let tree = try? await chats.call("server.getProcessDiagnostics", EngineEmptyPayload(), as: ProcessTree.self)
            guard let self else { return }
            let sessions = chats.liveRows().map {
                HostBudgetSession(sessionId: $0.id, name: $0.title.isEmpty ? EngineChatStrings.untitledChat : $0.title, turns: 1, processes: nil)
            }
            engineLoad = EngineLoad(sessions: sessions, processes: tree.map { tree in tree.processes.filter { $0.pid != tree.serverPid }.count })
            engineRead = nil
        }
    }

    /// The forced level's numbers (`HostBudgetVerdict.sample`).
    static func sample(_ level: HostPressureLevel) -> HostBudgetVerdict { .sample(critical: level == .critical) }
}
