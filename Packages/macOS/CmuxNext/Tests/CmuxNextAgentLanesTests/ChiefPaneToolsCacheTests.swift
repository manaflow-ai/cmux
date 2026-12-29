import AppKit
import CmuxNextActions
@testable import CmuxNextAgentLanes
import Testing

@MainActor
@Suite
struct ChiefPaneToolsCacheTests {
    @Test func layoutCachesIndicatorFrameAndReusesSubagentsIcon() {
        let registry = ActionRegistry()
        let tools = ChiefPaneTools(registry: registry)
        tools.frame = NSRect(x: 0, y: 0, width: 28, height: 28)

        tools.layout()
        #expect(tools.layoutApplyCount == 1)

        tools.layout()
        tools.layout()
        #expect(tools.layoutApplyCount == 1)

        tools.frame = NSRect(x: 0, y: 0, width: 28, height: 40)
        tools.layout()
        #expect(tools.layoutApplyCount == 2)

        let first = tools.paneMoreMenuItems().last?.image
        let second = tools.paneMoreMenuItems().last?.image
        #expect(first === second)
    }
}
