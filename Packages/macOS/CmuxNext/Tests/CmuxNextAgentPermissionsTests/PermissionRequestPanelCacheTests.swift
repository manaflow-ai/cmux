import AppKit
@testable import CmuxNextAgentPermissions
import Testing

@MainActor @Suite(.serialized) struct PermissionRequestPanelCacheTests {
    @Test func skipsRedundantSurfaceLayoutAndOriginWritesAndDetectsDrift() {
        _ = NSApplication.shared
        let card = PermissionRequestCardView(
            actions: .init(deny: {}, proceed: {}, close: {}),
            appURL: { _ in nil }
        )
        let shortRequest = PermissionRequest(
            kind: .fullDiskAccess,
            reason: "Read logs",
            prompt: "check logs",
            requester: PermissionRequester(agentName: "Claude Code", agentID: "term_1", workspaceName: "Logs")
        )
        card.render(PendingPermissionRequest(id: "perm_1", request: shortRequest), waiting: 0)

        let panel = PermissionRequestPanel(card: card)
        defer {
            panel.orderOut(nil)
            panel.close()
        }

        let visibleA = NSRect(x: 0, y: 0, width: 1440, height: 900)
        panel.present(in: visibleA)
        #expect(panel.surfaceLayoutCount == 1)
        #expect(panel.originWriteCount == 1)

        // Repeating present with identical card height and screen rect skips both surface layout and origin writes.
        panel.present(in: visibleA)
        #expect(panel.surfaceLayoutCount == 1)
        #expect(panel.originWriteCount == 1)

        // Moving to a shifted screen rect updates origin without relayouting the glass surface.
        let visibleB = NSRect(x: 100, y: 50, width: 1600, height: 1000)
        panel.present(in: visibleB)
        #expect(panel.surfaceLayoutCount == 1)
        #expect(panel.originWriteCount == 2)

        // External frame-origin drift is repaired on the next present.
        panel.setFrameOrigin(NSPoint(x: 12, y: 12))
        panel.present(in: visibleB)
        #expect(panel.surfaceLayoutCount == 1)
        #expect(panel.originWriteCount == 3)

        // Rendering a taller multi-line card invalidates cached size and runs surface layout again.
        let tallRequest = PermissionRequest(
            kind: .fullDiskAccess,
            reason: String(repeating: "Inspect diagnostic crash archives across directories. ", count: 8),
            prompt: String(repeating: "Compare all build logs and report failing targets in detail. ", count: 8),
            requester: PermissionRequester(agentName: "Claude Code", agentID: "term_1", workspaceName: "Logs")
        )
        card.render(PendingPermissionRequest(id: "perm_2", request: tallRequest), waiting: 2)
        panel.present(in: visibleB)
        #expect(panel.surfaceLayoutCount == 2)
    }
}
