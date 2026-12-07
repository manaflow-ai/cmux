import AppKit
@testable import CmuxNextApp
import CmuxNextCompat
import Foundation
import Testing

/// AN ACTION COSTS O(CHANGED ITEMS) (2026-12-05: in a large session with a Cloud chat shown in place, closing a tab and
/// making a new tab or workspace woke every tab title of the session). An action that changes one item must cost
/// O(changed items) on the main thread, never O(session) (PATTERNS.md P3; "Go past Chrome" in the root CLAUDE.md).
///
/// `CloudFrontedChats` keeps, in one observed dictionary, which Mac tab shows which Cloud chat in place. Once a session
/// holds one such tab, every tab title reads that dictionary. Each tab that goes (`gone(_:)`) and each tab the store
/// created (`rekey(_:to:)`) removed its key from it: on an observed property that is a write even when the key is not
/// there, so each close and each new tab woke every reader of the fronts, one per workspace and more.
///
/// Each action of ``ActionWakesStep`` runs through its real entry point in two whole windows that differ only in the
/// size of the rest of the session (``ActionWakesSession``): the acted workspace and 3 other workspaces, and the acted
/// workspace and 300 others (the STRESS tab mix and agent chat workspaces), each with one Cloud chat shown in a tab of
/// its last workspace. The readers of the fronts are the trackings that one write of the fronts wakes
/// (``ActionWakesSession/frontsWrite()``). For each step this suite counts the wakes of those readers
/// (`ObservationWakes`) in both sessions: the two counts must be equal, and a failure names each reader that woke more
/// often in the larger session and by how much. Counts only, no time.
@MainActor @Suite(.serialized)
struct ActionWakesDoNotGrowWithSessionTests {
    /// The other workspaces of the small and the large session.
    static let small = 3
    static let large = 300

    /// What one session woke: one write of the fronts, then each step.
    struct Run {
        var write: ActionWakesCount
        var steps: [ActionWakesStep: ActionWakesCount]
    }

    /// The steps whose wakes of the readers of the fronts are compared.
    static let compared: [ActionWakesStep] = ActionWakesStep.allCases

    @Test(.timeLimit(.minutes(10)))
    func anActionWakesAsManyObserversInALargeSessionAsInASmallOne() async throws {
        let small = try await ActionWakesSession.open(others: Self.small) { try await Self.run($0, others: Self.small) }
        let large = try await ActionWakesSession.open(others: Self.large) { try await Self.run($0, others: Self.large) }
        // The fixture sees what it checks: the fronts have readers, and a write of them wakes more in the large session.
        #expect(small.write.total > 0, "fixture: a write of the fronts woke no counted reader")
        #expect(large.write.total > small.write.total,
                "fixture: a write of the fronts woke \(small.write.total) readers with \(Self.small) other workspaces and \(large.write.total) with \(Self.large)")
        let readers = Set(small.write.wakes.keys).union(large.write.wakes.keys)
        for step in Self.compared {
            let one = try #require(small.steps[step], "fixture: the small session did not run \(step.rawValue)")
            let other = try #require(large.steps[step], "fixture: the large session did not run \(step.rawValue)")
            #expect(other.wakes(at: readers) == one.wakes(at: readers),
                    "\(step.rawValue) woke the readers of the Cloud chat fronts \(one.wakes(at: readers)) times with \(Self.small) other workspaces and \(other.wakes(at: readers)) with \(Self.large); grew: \(Self.grew(one, other, at: readers))")
        }
    }

    /// The write of the fronts and every step of `session`, each count printed, also when the test passes.
    private static func run(_ session: ActionWakesSession, others: Int) async throws -> Run {
        let write = await session.frontsWrite()
        for site in write.wakes.keys.sorted() { print("ActionWakes \(others) fronts write: wakes \(site): \(write.wakes[site] ?? 0)") }
        let steps = try await session.runSteps()
        let readers = Set(write.wakes.keys)
        for step in ActionWakesStep.allCases {
            guard let count = steps[step] else { continue }
            for site in count.wakes.keys.sorted() { print("ActionWakes \(others) \(step.rawValue): wakes \(site): \(count.wakes[site] ?? 0)") }
            print("ActionWakes \(others) \(step.rawValue): wakes total \(count.total), readers of the fronts \(count.wakes(at: readers))")
        }
        return Run(write: write, steps: steps)
    }

    /// The readers at `sites` that woke more often in the large session than in the small one, largest growth first.
    static func grew(_ small: ActionWakesCount, _ large: ActionWakesCount, at sites: Set<String>) -> [String] {
        large.wakes.filter { sites.contains($0.key) && $0.value > small.wakes[$0.key, default: 0] }
            .sorted { $0.value - small.wakes[$0.key, default: 0] > $1.value - small.wakes[$1.key, default: 0] }
            .map { "\($0.key) \(small.wakes[$0.key, default: 0]) -> \($0.value) (+\($0.value - small.wakes[$0.key, default: 0]))" }
    }
}
