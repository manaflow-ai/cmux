import AppKit
@testable import CmuxNextSidebar
import Testing

@MainActor
struct AgentDriveIndicatorFastPathTests {
    private static func driver(id: String = "agent-1", name: String = "Claude Code", activity: SidebarPresence.Activity = .browsing) -> SidebarPresence {
        SidebarPresence(id: id, name: name, activity: activity)
    }

    @Test func layoutSkipsUnchangedPassesAndInvalidatesOnBoundsOrVariantChange() {
        let view = AgentDriveIndicatorView(frame: NSRect(x: 0, y: 0, width: 88, height: 20))
        var layoutCount = 0
        view.onApplyLayout = { layoutCount += 1 }
        view.configure([Self.driver()], variant: .capsule)

        view.layout()
        #expect(layoutCount == 1)

        view.layout()
        #expect(layoutCount == 1)

        view.frame = NSRect(x: 0, y: 0, width: 104, height: 20)
        view.layout()
        #expect(layoutCount == 2)

        view.configure([Self.driver()], variant: .badge)
        view.layout()
        #expect(layoutCount == 3)
    }

    @Test func updateLayerSkipsUnchangedPaintAndInvalidatesOnVariantOrDriverChange() {
        let view = AgentDriveIndicatorView(frame: NSRect(x: 0, y: 0, width: 88, height: 20))
        var paintCount = 0
        view.onApplyPaint = { paintCount += 1 }
        view.configure([Self.driver()], variant: .capsule)

        view.updateLayer()
        #expect(paintCount == 1)

        view.updateLayer()
        #expect(paintCount == 1)

        view.configure([Self.driver(activity: .computerUse)], variant: .capsule)
        view.updateLayer()
        #expect(paintCount == 2)

        view.configure([Self.driver(activity: .computerUse)], variant: .dot)
        view.updateLayer()
        #expect(paintCount == 3)
    }

    @Test func configureWithSameDriverIsNoOpAndEmptyHidesIndicator() {
        let view = AgentDriveIndicatorView(frame: NSRect(x: 0, y: 0, width: 88, height: 20))
        view.configure([Self.driver()], variant: .capsule)
        #expect(!view.isHidden)
        view.configure([], variant: .capsule)
        #expect(view.isHidden)
    }
}
