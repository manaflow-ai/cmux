import AppKit
@testable import CmuxNextSidebar
import Testing

@MainActor
struct AgentDriveIndicatorFastPathTests {
    private static func driver(id: String = "agent-1", name: String = "Claude Code", activity: SidebarPresence.Activity = .browsing) -> SidebarPresence {
        SidebarPresence(id: id, name: name, activity: activity)
    }

    @Test func layoutCachesKeyAcrossSteadyStateAndInvalidatesOnBoundsOrVariantChange() {
        let view = AgentDriveIndicatorView(frame: NSRect(x: 0, y: 0, width: 88, height: 20))
        view.configure([Self.driver()], variant: .capsule)

        view.layout()
        let firstKey = view.appliedLayoutKey
        #expect(firstKey != nil)

        view.layout()
        #expect(view.appliedLayoutKey == firstKey)

        view.frame = NSRect(x: 0, y: 0, width: 104, height: 20)
        view.layout()
        let resizedKey = view.appliedLayoutKey
        #expect(resizedKey != nil)
        #expect(resizedKey != firstKey)

        view.configure([Self.driver()], variant: .badge)
        view.layout()
        let badgeKey = view.appliedLayoutKey
        #expect(badgeKey != nil)
        #expect(badgeKey != resizedKey)
    }

    @Test func updateLayerCachesPaintKeyAndInvalidatesOnDriverOrVariantChange() {
        let view = AgentDriveIndicatorView(frame: NSRect(x: 0, y: 0, width: 88, height: 20))
        view.configure([Self.driver()], variant: .capsule)

        view.updateLayer()
        let firstPaint = view.appliedPaintKey
        #expect(firstPaint != nil)

        view.updateLayer()
        #expect(view.appliedPaintKey == firstPaint)

        view.configure([Self.driver(activity: .computerUse)], variant: .capsule)
        view.updateLayer()
        let screenPaint = view.appliedPaintKey
        #expect(screenPaint != nil)
        #expect(screenPaint != firstPaint)

        view.configure([Self.driver(activity: .computerUse)], variant: .dot)
        view.updateLayer()
        let dotPaint = view.appliedPaintKey
        #expect(dotPaint != nil)
        #expect(dotPaint != screenPaint)
    }

    @Test func configureWithSameDriverIsNoOpAndEmptyHidesIndicator() {
        let view = AgentDriveIndicatorView(frame: NSRect(x: 0, y: 0, width: 88, height: 20))
        view.configure([Self.driver()], variant: .capsule)
        #expect(!view.isHidden)
        view.configure([], variant: .capsule)
        #expect(view.isHidden)
    }
}
