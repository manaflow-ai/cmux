import AppKit
@testable import CmuxNextSidebar
import Testing

/// Verifies that ``AgentDriveIndicatorView`` shares cached capsule name label size across
/// ``preferredWidth``, ``preferredHeight``, and ``layout()``.
@MainActor @Suite struct AgentDriveNameMetricsCacheTests {
    @Test func sharesCachedNameSizeAcrossSizingAndLayout() throws {
        let view = AgentDriveIndicatorView(frame: .zero)
        let driver = SidebarPresence(id: "agent-1", name: "Claude Code 2", activity: .browsing)
        view.configure([driver], variant: .capsule)

        let width = view.preferredWidth
        let first = try #require(view.cachedNameSize)
        #expect(width > 0)
        #expect(first.key.text == "Claude 2")

        let height = view.preferredHeight
        view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        view.layoutSubtreeIfNeeded()
        #expect(view.cachedNameSize?.key == first.key)
        #expect(view.cachedNameSize?.size == first.size)

        let secondDriver = SidebarPresence(id: "agent-2", name: "Codex", activity: .computerUse)
        view.configure([secondDriver], variant: .capsule)
        _ = view.preferredWidth
        #expect(view.cachedNameSize?.key.text == "Codex")
    }
}
