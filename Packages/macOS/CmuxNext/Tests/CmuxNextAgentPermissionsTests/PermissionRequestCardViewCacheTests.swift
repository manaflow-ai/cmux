import AppKit
@testable import CmuxNextAgentPermissions
import Testing

@MainActor @Suite struct PermissionRequestCardViewCacheTests {
    @Test func skipsRedundantRenderRebuildsAndInvalidatesOnInputChanges() {
        let card = PermissionRequestCardView(
            actions: .init(deny: {}, proceed: {}, close: {}),
            appURL: { _ in nil }
        )
        var rebuilds = 0
        card.onRenderRebuild = { rebuilds += 1 }

        let request = PermissionRequest(
            kind: .fullDiskAccess,
            reason: "Read build logs",
            prompt: "check why tests failed",
            requester: PermissionRequester(agentName: "Claude Code", agentID: "term_a", workspaceName: "Logs")
        )
        let pending = PendingPermissionRequest(id: "perm_1", request: request)

        card.render(pending, waiting: 0)
        #expect(rebuilds == 1)

        // Identical render inputs and unchanged appearance skip subview teardown/rebuild.
        card.render(pending, waiting: 0)
        card.viewDidChangeEffectiveAppearance()
        #expect(rebuilds == 1)

        // Changing waiting count rebuilds once.
        card.render(pending, waiting: 2)
        card.render(pending, waiting: 2)
        #expect(rebuilds == 2)

        // Switching to granted confirmation rebuilds once and caches repeated calls.
        card.render(nil, waiting: 0, granted: pending)
        card.render(nil, waiting: 0, granted: pending)
        #expect(rebuilds == 3)
    }
}
