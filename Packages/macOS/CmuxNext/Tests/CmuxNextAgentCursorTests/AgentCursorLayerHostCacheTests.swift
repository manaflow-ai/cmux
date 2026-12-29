import QuartzCore
@testable import CmuxNextAgentCursor
import Testing

@Suite("AgentCursorLayerHost cache")
@MainActor
struct AgentCursorLayerHostCacheTests {
    @Test func deduplicatesTagHighlightScansAndNoOpHides() {
        let root = CALayer()
        let host = AgentCursorLayerHost(hostLayer: root)
        var scans = 0
        var tagChanges = 0
        host.onHighlightScan = { scans += 1 }
        host.onTagsChange = { tagChanges += 1 }

        host.apply(.place(session: "a", point: CGPoint(x: 40, y: 40)))
        #expect(tagChanges == 1)

        host.highlightTag(of: "a")
        host.highlightTag(of: "a")
        #expect(scans == 1)

        host.highlightTag(of: nil)
        host.highlightTag(of: nil)
        #expect(scans == 2)

        host.apply(.hide(session: "a"))
        #expect(tagChanges == 2)

        host.apply(.hide(session: "a"))
        #expect(tagChanges == 2)
    }
}
