import CmuxNextWakeups
import Testing

/// The parked workspace is off screen until its switch reveals it. The scheduler must claim that
/// state, then discard the claim if the reveal callback still cannot see the workspace.
@MainActor
@Suite struct DeferredVisiblePageTests {
    @Test func parkedOffscreenEligibilityClaimsBeforeReveal() async {
        var inserted = false
        var removed = false
        var shown = false
        let claimed = DeferredVisiblePage.schedule(
            key: "chat",
            isEligible: { true },
            isVisible: { false },
            isParked: { true },
            insert: { _ in inserted = true; return true },
            remove: { _ in removed = true },
            show: { shown = true }
        )

        #expect(claimed)
        #expect(inserted)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            AfterFrameCommit().run { done.resume() }
        }
        #expect(removed)
        #expect(!shown)
    }

    @Test func ineligibleWorkspaceDoesNotClaim() {
        var inserted = false
        let claimed = DeferredVisiblePage.schedule(
            key: "chat",
            isEligible: { false },
            isVisible: { true },
            isParked: { true },
            insert: { _ in inserted = true; return true },
            remove: { _ in },
            show: { }
        )

        #expect(!claimed)
        #expect(!inserted)
    }
}
