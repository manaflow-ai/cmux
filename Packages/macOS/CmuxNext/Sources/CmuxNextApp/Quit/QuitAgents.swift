import CmuxNextAgentPane
import CmuxNextCompat
import CmuxNextDaemon
import Foundation
import os

/// The local acpmux daemon at quit (plans/cmux-next/quit-persistence.md
/// 4.3): an End quit's end of every agent except the Home Chief's.
@MainActor
enum QuitAgents {
    /// The acpmux this app starts (its build's home), or nil when the app runs a mock agent host or has no acpmux binary. A DEV
    /// build with `CMUX_NEXT_ACPMUX_ATTACH` gets that home's daemon instead, attached (never its own). Each ask searches paths and
    /// checks a signature on the calling thread: a path that runs for each key or frame asks nothing here (a bench's span shows each ask).
    /// A reader that only needs to know whether the app has an acpmux (a fact of a header, a row or a frame) reads
    /// ``known(_:)``, which never checks a signature on the main thread.
    static func environment(_ services: AppServices) -> AcpmuxEnvironment? {
        BenchSpans.measure("agents.environment") {
            let resolved = AcpmuxEnvironment.app(build: services.environment.build, mock: services.environment.showcase)
                .map { services.environment.secondCopy ? $0.forSecondCopy(build: services.environment.build) : $0 }
            services.agentsEnvironment.resolved = .some(resolved)
            return resolved
        }
    }

    /// The environment as last resolved, without waiting: `.none` while it is not known yet, and then ``warm(_:)``
    /// resolves it off the main thread. The first ask of a process checks the acpmux file's signature, which read it
    /// from disk on the main thread for 2.1-2.2 s on a loaded Mac (hang-watch 40be171618, 2026-12-06: Toggle Terminal
    /// and Chat's facts for a chat header, `TerminalChatHandler.runsInTerminal`).
    static func known(_ services: AppServices) -> AcpmuxEnvironment?? {
        if let resolved = services.agentsEnvironment.resolved { return resolved }
        warm(services)
        return nil
    }

    /// Resolves the environment off the main thread, once a process: later asks get the same task. ``known(_:)`` then
    /// answers it, and ``environment(_:)`` finds the signature's verdict kept (`AcpmuxServerPeer.StrictVerdicts`).
    @discardableResult
    static func warm(_ services: AppServices) -> Task<AcpmuxEnvironment?, Never> {
        let memo = services.agentsEnvironment
        if let warming = memo.warming { return warming }
        let build = services.environment.build, mock = services.environment.showcase, secondCopy = services.environment.secondCopy
        let task = Task { @MainActor [memo] in
            let found = await memo.resolve(build, mock)
            let resolved = secondCopy ? found?.forSecondCopy(build: build) : found
            if memo.resolved == nil { memo.resolved = .some(resolved) }
            return memo.resolved ?? resolved
        }
        memo.warming = task
        return task
    }

    /// One app's resolved agents environment (``known(_:)``, ``warm(_:)``). `resolve` runs off the main thread; tests pass their own.
    @MainActor
    final class Memo {
        var resolved: AcpmuxEnvironment??
        var warming: Task<AcpmuxEnvironment?, Never>?
        var resolve: @concurrent @Sendable (BuildIdentity?, Bool) async -> AcpmuxEnvironment? = Memo.resolveApp

        /// The app's resolve, a named function rather than a default closure argument (crash class `async_closure_default_arg`).
        @concurrent
        nonisolated static func resolveApp(build: BuildIdentity?, mock: Bool) async -> AcpmuxEnvironment? {
            await AcpmuxEnvironment.resolvedApp(build: build, mock: mock)
        }
    }

    /// The quit's view of one end: only proof is success (an ended
    /// daemon, or no daemon and no agent host left). A shutdown in progress
    /// or agents still running is the error state ("agents may still be
    /// running") with Retry and Quit Anyway; the app never claims that
    /// agents ended without proof.
    static func failures(for result: AcpmuxQuit.EndResult) -> [EndSessionsFailure] {
        switch result {
        case .noDaemon, .ended: []
        case .failed(let reason): [EndSessionsFailure(step: .endAgents, message: reason)]
        case .shutdownInProgress: [EndSessionsFailure(step: .endAgents, message: QuitStrings.agentsShutdownInProgress)]
        case .agentsStillRunning(let sessions): [EndSessionsFailure(step: .endAgents, message: QuitStrings.agentsStillRunning(sessions.count))]
        }
    }

    /// Ends the local agents. A failure is returned, so the quit shows it
    /// with Retry and Quit Anyway; agents that did not end keep running.
    /// `waitForShutdown` (a Retry) waits for a shutdown already in progress; `daemons` (the app's
    /// own) starts this home's daemon no more from here on. `keep`: the Home Chief's sessions,
    /// unless the Chief runs on this daemon (``ChiefHostStop/appAcpmuxEndKeep(chiefUsesAppAcpmux:)``).
    static func end(_ environment: AcpmuxEnvironment?, keep: AcpmuxQuit.Keep = .chief,
                    waitForShutdown: Bool = false, daemons: AcpmuxLocalDaemons? = nil) async -> [EndSessionsFailure] {
        let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.quit")
        if environment?.isAttached == true { logger.info("end agents: skipped, attached to \(environment?.home.path ?? "", privacy: .public)"); return [] }
        let result = await AcpmuxQuit.endAgents(environment, keep: keep, waitForShutdown: waitForShutdown, daemons: daemons)
        logger.info("end agents: \(String(describing: result), privacy: .public)")
        return failures(for: result)
    }
}

/// Counts the end attempts of one quit: the first does not wait for a
/// shutdown already in progress, every Retry does.
@MainActor
final class QuitAttempts {
    private var count = 0

    /// True from the second attempt on.
    func isRetry() -> Bool {
        defer { count += 1 }
        return count > 0
    }
}
