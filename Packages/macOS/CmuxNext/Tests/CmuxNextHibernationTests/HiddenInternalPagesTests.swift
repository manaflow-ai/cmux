import CmuxNextCompat
import CmuxNextHibernation
import Foundation
import Testing

@MainActor
@Suite struct HiddenInternalPagesTests {
    final class FakeDeadline: WorkspaceHibernationDeadline, @unchecked Sendable {
        var isScheduled = false
        var lastDelay: Duration?
        var action: (@isolated(any) @Sendable () async -> Void)?

        func schedule(after delay: Duration, _ action: @escaping @isolated(any) @Sendable () async -> Void) {
            isScheduled = true
            lastDelay = delay
            self.action = action
        }

        func cancel() {
            isScheduled = false
            lastDelay = nil
            action = nil
        }
    }

    final class FakeHost: HiddenInternalPagesHost {
        var resident: [String] = []
        var visible: Set<String> = []
        var nonHibernatable: Set<String> = []
        var pinned: Set<String> = []
        var clock: ContinuousClock.Instant = .now
        var released: [(key: String, cause: String)] = []

        func advance(_ seconds: Double) {
            clock += .seconds(seconds)
        }

        func hiddenInternalPageKeys() -> [String] { resident }
        func internalPageIsVisible(_ key: String) -> Bool { visible.contains(key) }
        func internalPageMayHibernate(_ key: String) -> Bool { !nonHibernatable.contains(key) }
        func internalPagePinned(_ key: String) -> Bool { pinned.contains(key) }
        func internalPageClock() -> ContinuousClock.Instant { clock }

        func releaseInternalPage(_ key: String, cause: String) {
            released.append((key, cause))
            resident.removeAll { $0 == key }
        }
    }

    private func make(warmCapacity: Int = 3) -> (HiddenInternalPages<FakeHost>, FakeHost, FakeDeadline) {
        let host = FakeHost()
        let deadline = FakeDeadline()
        let reaper = HiddenInternalPages(host: host, deadline: deadline, warmCapacity: warmCapacity)
        return (reaper, host, deadline)
    }

    @Test func boundsHiddenPagesToWarmSetAfterMinimumHiddenAndReleasesWarmSetAfterIdleTimeout() {
        let (reaper, host, deadline) = make(warmCapacity: 2)
        // Open 5 pages and hide them in chronological order p1..p5.
        for i in 1...5 {
            let key = "p\(i)"
            host.resident.append(key)
            reaper.pageVisibility(key, visible: false)
            host.advance(1)
        }
        // Still within minimumHidden (10s) for all 5 pages: none released yet, one deadline armed.
        #expect(host.released.isEmpty)
        #expect(deadline.isScheduled)

        // Advance past minimumHidden for all 5 pages (but well under 300s idleRelease).
        host.advance(15)
        reaper.replan()

        // Oldest 3 (p1, p2, p3) exceed warmCapacity (2) and release oldest-first; p4 & p5 stay warm.
        #expect(host.released.map(\.key) == ["p1", "p2", "p3"])
        #expect(host.released.allSatisfy { $0.cause.hasPrefix("warm-cap") })
        #expect(host.resident == ["p4", "p5"])
        #expect(reaper.releasedCount == 3)
        #expect(deadline.isScheduled)

        // Advance past idleRelease (300s): remaining warm pages release too, and deadline cancels.
        host.advance(300)
        reaper.replan()
        #expect(host.resident.isEmpty)
        #expect(host.released.map(\.key) == ["p1", "p2", "p3", "p4", "p5"])
        #expect(host.released[3].cause.hasPrefix("idle-timeout"))
        #expect(!deadline.isScheduled)
    }

    @Test func visibleAndNonHibernatablePagesNeverReleaseEvenUnderCriticalPressureOrWorkspaceHibernation() {
        let (reaper, host, _) = make(warmCapacity: 2)
        host.resident = ["visible", "dirty", "clean"]
        host.visible = ["visible"]
        host.nonHibernatable = ["dirty"]
        reaper.sync(nil)

        reaper.releaseForWorkspace(["visible", "dirty"])
        #expect(host.released.isEmpty)

        reaper.update(pressure: .critical)
        #expect(host.released.map(\.key) == ["clean"])
        #expect(host.released[0].cause.hasPrefix("memory-pressure=critical"))
        #expect(host.resident == ["visible", "dirty"])
    }

    @Test func showingAHiddenPageCancelsPendingReleaseAndResetsIdleClock() {
        let (reaper, host, _) = make(warmCapacity: 1)
        host.resident = ["a"]
        reaper.pageVisibility("a", visible: false)
        host.advance(250)
        // User switches back to "a" before the 300s timeout.
        host.visible.insert("a")
        reaper.pageVisibility("a", visible: true)
        host.advance(100)
        reaper.replan()
        #expect(host.released.isEmpty)

        // Hide again: full 300s idle window restarts from now.
        host.visible.remove("a")
        reaper.pageVisibility("a", visible: false)
        host.advance(200)
        reaper.replan()
        #expect(host.released.isEmpty)
        host.advance(105)
        reaper.replan()
        #expect(host.released.map(\.key) == ["a"])
    }

    @Test func pinnedPagesStayAwakeUnlessIncludedOrUnderCriticalPressure() {
        let (reaper, host, _) = make(warmCapacity: 2)
        host.resident = ["pinned", "regular"]
        host.pinned = ["pinned"]
        reaper.sync(nil)

        host.advance(600)
        reaper.replan()
        #expect(host.released.map(\.key) == ["regular"])
        #expect(host.resident == ["pinned"])

        // Warning pressure still protects pinned tabs when includesPinnedTabs is false.
        reaper.update(pressure: .warning, includesPinnedTabs: false)
        #expect(host.resident == ["pinned"])

        // Critical pressure reclaims even pinned hidden tabs to prevent OOM.
        reaper.update(pressure: .critical)
        #expect(host.resident.isEmpty)
        #expect(host.released.map(\.key) == ["regular", "pinned"])
    }

    @Test func warningPressureShrinksWarmSetToOneAndShortensIdleWindowTo30Seconds() {
        let (reaper, host, _) = make(warmCapacity: 3)
        host.resident = ["a", "b", "c"]
        reaper.pageVisibility("a", visible: false)
        host.advance(1)
        reaper.pageVisibility("b", visible: false)
        host.advance(1)
        reaper.pageVisibility("c", visible: false)
        host.advance(15)

        // At normal pressure all 3 fit in warmCapacity 3.
        reaper.replan()
        #expect(host.released.isEmpty)

        // Warning pressure shrinks warm cap to 1: oldest 2 ("a", "b") release immediately (past minimumHidden).
        reaper.update(pressure: .warning)
        #expect(host.released.map(\.key) == ["a", "b"])
        #expect(host.resident == ["c"])

        // Remaining warm page "c" releases at 30s under warning pressure.
        host.advance(20)
        reaper.replan()
        #expect(host.resident.isEmpty)
        #expect(host.released.last?.cause.hasPrefix("memory-pressure=warning") == true)
    }

    @Test func releaseForWorkspaceReleasesOnlyHiddenEligibleKeysInThatWorkspace() {
        let (reaper, host, _) = make(warmCapacity: 3)
        host.resident = ["ws1-a", "ws1-b", "ws2-a"]
        reaper.sync(nil)

        // Even at 0s hidden, workspace hibernation releases ws1's hidden pages immediately.
        reaper.releaseForWorkspace(["ws1-a", "ws1-b"])
        #expect(host.released.map(\.key) == ["ws1-a", "ws1-b"])
        #expect(host.released.allSatisfy { $0.cause.hasPrefix("workspace-idle") })
        #expect(host.resident == ["ws2-a"])
    }
}
