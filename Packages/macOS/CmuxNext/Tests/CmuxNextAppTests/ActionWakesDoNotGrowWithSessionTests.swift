import AppKit
@testable import CmuxNextApp
import CmuxNextCompat
import Foundation
import Testing

/// AN ACTION COSTS O(CHANGED ITEMS) (2026-12-03: opening splits, closing tabs and a new tab lagged in a session of about
/// 1,200 workspaces; the main-thread stalls of a tab close stood in the control snapshot publish rebuilding Search
/// Tabs' chat titles of most workspaces). An action that changes one item must cost O(changed items) on the main
/// thread, never O(session) (PATTERNS.md P3; "Go past Chrome" in the root CLAUDE.md).
///
/// Each action of ``ActionWakesStep`` runs through its real entry point in two whole windows that differ only in the
/// size of the rest of the session (``ActionWakesSession``): the acted workspace and 2 other workspaces, and the
/// acted workspace and 300 others (the STRESS tab mix and agent chat workspaces). For each step this suite counts
///
/// - the observation trackings the step woke (`ObservationWakes`: the counted wrappers, and since this suite the
///   per-workspace trackings of the control snapshot cache): no site may wake more often in the larger session, and a
///   failure names each site that did and by how much;
/// - the control snapshot cache's per-workspace entries that the publish after the step built again: at most the
///   acted workspace's (both workspaces of a switch), in either session. A failure names the parts of a far
///   workspace's chat title build that the step changed: the value every workspace's build reads.
///
/// Counts only, no time: a count that grows with the session is O(session) work on every such action.
@MainActor @Suite(.serialized)
struct ActionWakesDoNotGrowWithSessionTests {
    /// The other workspaces of the small and the large session.
    static let small = 2
    static let large = 300

    /// One measured window per size, for the whole suite (a window of 301 workspaces takes seconds to open).
    private static var measured: [Int: [ActionWakesStep: ActionWakesCount]] = [:]

    static func counts(others: Int) async throws -> [ActionWakesStep: ActionWakesCount] {
        if let counts = measured[others] { return counts }
        let counts = try await ActionWakesSession.open(others: others) { try await $0.runSteps() }
        measured[others] = counts
        // Every count, also when the tests pass: which observers each step wakes, at each size.
        for step in ActionWakesStep.allCases {
            guard let count = counts[step] else { continue }
            for site in count.wakes.keys.sorted() { print("ActionWakes \(others) \(step.rawValue): wakes \(site): \(count.wakes[site] ?? 0)") }
            print("ActionWakes \(others) \(step.rawValue): wakes total \(count.total), title builds \(count.titleBuilds), "
                + "info builds \(count.infoBuilds), far title reads \(count.farTitleReads)")
        }
        return counts
    }

    /// Both sessions' counts of `step`.
    private static func pair(_ step: ActionWakesStep) async throws -> (small: ActionWakesCount, large: ActionWakesCount) {
        let small = try #require(try await counts(others: small)[step], "fixture: the small session did not run \(step.rawValue)")
        let large = try #require(try await counts(others: large)[step], "fixture: the large session did not run \(step.rawValue)")
        return (small, large)
    }

    /// The sites that woke more often in the large session than in the small one, largest growth first.
    static func grew(_ small: ActionWakesCount, _ large: ActionWakesCount) -> [String] {
        large.wakes.filter { $0.value > small.wakes[$0.key, default: 0] }
            .sorted { $0.value - small.wakes[$0.key, default: 0] > $1.value - small.wakes[$1.key, default: 0] }
            .map { "\($0.key) \(small.wakes[$0.key, default: 0]) -> \($0.value) (+\($0.value - small.wakes[$0.key, default: 0]))" }
    }

    @Test(.timeLimit(.minutes(10)), arguments: ActionWakesStep.allCases)
    func anActionWakesAsManyObserversInALargeSessionAsInASmallOne(_ step: ActionWakesStep) async throws {
        let (small, large) = try await Self.pair(step)
        // Growth only: a paced pass (`SidebarSameTurn`: a pass slower than its frame runs again after it, on a timer) can
        // be unarmed when the larger session's step runs, so that session can wake one observer fewer; never more.
        let grew = Self.grew(small, large)
        #expect(grew.isEmpty && large.total <= small.total,
                "\(step.rawValue) woke \(small.total) observers with \(Self.small) other workspaces and \(large.total) with \(Self.large); grew: \(grew)")
    }

    @Test(.timeLimit(.minutes(10)), arguments: ActionWakesStep.allCases)
    func anActionRebuildsTheCacheEntriesOfTheActedWorkspaceOnly(_ step: ActionWakesStep) async throws {
        let (small, large) = try await Self.pair(step)
        let bound = step.actedWorkspaces
        for (others, count) in [(Self.small, small), (Self.large, large)] {
            #expect(count.titleBuilds <= bound,
                    "\(step.rawValue) with \(others) other workspaces built the chat titles of \(count.titleBuilds) workspaces again (bound \(bound)); a far workspace's title build read changed: \(count.farTitleReads)")
            #expect(count.infoBuilds <= bound,
                    "\(step.rawValue) with \(others) other workspaces built the topology entries of \(count.infoBuilds) workspaces again (bound \(bound))")
        }
    }

    /// The counter sees the publisher's per-workspace trackings: a tab close in one workspace wakes its topology entry.
    @Test(.timeLimit(.minutes(10)))
    func theCountSeesThePerWorkspaceCacheTrackings() async throws {
        let (small, large) = try await Self.pair(.closeTab)
        for count in [small, large] {
            #expect(count.total > 0, "fixture: a tab close woke no observer (the counter is not wired)")
            #expect(count.wakes.keys.contains { $0.hasPrefix("CmuxNextControl/ControlWorkspaceInfoCache.swift") },
                    "fixture: a tab close in the shown workspace woke no topology entry (the cache's trackings are not counted): \(count.wakes.keys.sorted())")
        }
    }
}
