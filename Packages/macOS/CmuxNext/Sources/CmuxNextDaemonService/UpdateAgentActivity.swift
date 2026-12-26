public import CmuxNextAgentPane
public import CmuxUpdater
import Foundation

/// Keeps automatic updater relaunches away from Home Chief turns that are not present in the
/// daemon's workspace/tab mirror, and reads acpmux's unsent drafts for Update When Idle. Prefers the
/// live push-maintained census from the existing `_acpmux/watch` feed (zero polling) and falls
/// back to rate-limited `_acpmux/sessions` reads only while no live watch census is available.
@MainActor
public final class UpdateAgentActivity {
    /// How long a clear fallback census stands: a stale clear answer must never authorize an
    /// install after reads stop answering.
    static let freshFor: Duration = .seconds(3)
    /// Fallback refresh spacing while the last census already holds the install (unsent draft or
    /// Home Chief turn): avoids 1 Hz `_acpmux/sessions` storms if the push watch is unavailable.
    static let holdRefreshInterval: Duration = .seconds(15)
    /// How long a holding fallback census stands so the UI hold reason does not flicker to unknown
    /// between spaced fallback reads (a holding census never authorizes an install).
    static let holdFreshFor: Duration = .seconds(20)
    /// Exponential backoff between failed fallback reads.
    static let failureBackoff: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15)]

    private let environment: AcpmuxEnvironment?
    private let clock: () -> ContinuousClock.Instant
    private let liveCensus: (@MainActor (String) -> AcpmuxSessionCensus?)?
    private let readCensus: (@Sendable (AcpmuxEnvironment?) async -> AcpmuxSessionCensus?)?
    private var answer: (census: AcpmuxSessionCensus, at: ContinuousClock.Instant)?
    private var refreshedAt: ContinuousClock.Instant?
    private var consecutiveFailures = 0
    private var refreshTask: Task<Void, Never>?

    /// Creates a census-backed relaunch safety coordinator.
    ///
    /// - Parameters:
    ///   - environment: the local acpmux environment, or `nil` when no acpmux daemon is available
    ///     to protect.
    ///   - liveCensus: live push-maintained census from the connected `_acpmux/watch` feed; when
    ///     non-nil, no `_acpmux/sessions` fallback read is started.
    public convenience init(environment: AcpmuxEnvironment?,
                            liveCensus: (@MainActor (String) -> AcpmuxSessionCensus?)? = nil) {
        self.init(environment: environment, clock: { ContinuousClock.now }, liveCensus: liveCensus, readCensus: nil)
    }

    /// `clock`: a monotonic now (tests move it); a wall-clock step back must not keep an old census.
    init(environment: AcpmuxEnvironment?,
         clock: @escaping () -> ContinuousClock.Instant,
         liveCensus: (@MainActor (String) -> AcpmuxSessionCensus?)? = nil,
         readCensus: (@Sendable (AcpmuxEnvironment?) async -> AcpmuxSessionCensus?)? = nil) {
        self.environment = environment
        self.clock = clock
        self.liveCensus = liveCensus
        self.readCensus = readCensus
    }

    /// The live push census when connected, else the fallback census answered within its freshness
    /// window (`freshFor` when clear, `holdFreshFor` when holding), else `nil`. With no acpmux, a
    /// known empty census.
    public var census: AcpmuxSessionCensus? {
        guard let environment else { return Self.noDaemonCensus }
        if let live = liveCensus?(environment.socketPath) { return live }
        guard let answer else { return nil }
        let limit = Self.holdsUpdate(answer.census) ? Self.holdFreshFor : Self.freshFor
        guard clock() - answer.at < limit else { return nil }
        return answer.census
    }

    /// Adds Home Chief activity to a daemon relaunch snapshot, conservatively holding unknown state.
    ///
    /// - Parameter blockers: the tab and input blockers already collected by the daemon service.
    /// - Returns: the blockers with the Home Chief turn included when known.
    public func applying(to blockers: UpdateRelaunchBlockers) -> UpdateRelaunchBlockers {
        guard let environment else { return blockers }
        let current: AcpmuxSessionCensus?
        if let live = liveCensus?(environment.socketPath) {
            current = live
        } else {
            refreshIfNeeded()
            current = census
        }
        var result = blockers
        guard let current else {
            // Unknown is unsafe: a Home Chief turn could be running outside a tab.
            result.daemonStateUnavailable = true
            return result
        }
        if current.chiefInTurn { result.busyAgentCount += 1 }
        return result
    }

    /// Takes one fallback read's answer (nil: it failed), stamped when it arrived.
    func record(_ census: AcpmuxSessionCensus?) {
        if let census {
            consecutiveFailures = 0
            answer = (census, clock())
        } else {
            consecutiveFailures += 1
            answer = nil
        }
    }

    private static func holdsUpdate(_ census: AcpmuxSessionCensus) -> Bool {
        !census.idleFactsKnown || census.drafts > 0 || census.chiefInTurn
    }

    private static var noDaemonCensus: AcpmuxSessionCensus {
        var census = AcpmuxSessionCensus()
        census.idleFactsKnown = true
        return census
    }

    private var nextFallbackInterval: Duration {
        if consecutiveFailures > 0 {
            return Self.failureBackoff[min(consecutiveFailures - 1, Self.failureBackoff.count - 1)]
        }
        if let answer, Self.holdsUpdate(answer.census) {
            return Self.holdRefreshInterval
        }
        return .seconds(1)
    }

    private func refreshIfNeeded() {
        let now = clock()
        guard refreshTask == nil,
              refreshedAt.map({ now - $0 >= nextFallbackInterval }) ?? true else { return }
        refreshedAt = now
        let environment = environment
        let readCensus = readCensus
        refreshTask = Task { [weak self] in
            let census: AcpmuxSessionCensus?
            if let readCensus {
                census = await readCensus(environment)
            } else {
                census = await AcpmuxQuit.census(environment, deadline: .seconds(1), idleFacts: true)
            }
            guard !Task.isCancelled else { return }
            self?.record(census)
            self?.refreshTask = nil
        }
    }
}
