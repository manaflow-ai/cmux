import AppKit
@testable import CmuxNextHome
@testable import CmuxNextHomeModel
import Testing

@MainActor
@Suite struct HomeDockSwitchLayoutFastPathTests {
    final class FixedToolsView: NSView {
        override var intrinsicContentSize: NSSize { NSSize(width: 80, height: 24) }
    }

    final class TestDock: HomeDockSwitchView {
        override func makeContent(for mode: HomeDockMode) -> NSView? { NSView() }
    }

    @Test func steadyStateLayoutPreservesToolsAndContentGeometry() {
        let dock = TestDock(mode: .messages)
        dock.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        let tools = FixedToolsView()
        dock.rowTools[.messages] = tools
        dock.setTabRow(height: 36, trailingInset: 20)

        dock.layoutSubtreeIfNeeded()
        let firstToolsFrame = tools.frame
        #expect(!tools.isHidden)
        #expect(firstToolsFrame.height == 36)
        #expect(firstToolsFrame.width == 80)

        // Repeated steady-state layout keeps exact geometry and visibility.
        dock.needsLayout = true
        dock.layoutSubtreeIfNeeded()
        #expect(!tools.isHidden)
        #expect(tools.frame == firstToolsFrame)

        // Zero tab-row height hides tools cleanly.
        dock.setTabRow(height: 0, trailingInset: 20)
        dock.layoutSubtreeIfNeeded()
        #expect(tools.isHidden)
    }
}
