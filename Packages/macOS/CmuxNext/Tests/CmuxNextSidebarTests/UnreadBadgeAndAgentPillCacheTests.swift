import AppKit
import Testing
@testable import CmuxNextSidebar

@MainActor
@Suite struct UnreadBadgeAndAgentPillCacheTests {
    @Test func unreadBadgeCachesCountTextWidthAcrossLayoutReadsAndUpdatesOnCountChange() {
        let badge = UnreadBadgeView(frame: .zero)
        #expect(badge.cachedCountTextWidth == nil)

        badge.configure(.count(7))
        let w7 = badge.preferredWidth
        #expect(w7 == UnreadBadgeView.width(count: 7))
        #expect(badge.cachedCountTextWidth?.text == "7")
        #expect(badge.preferredWidth == w7)

        badge.configure(.count(120))
        let wCap = badge.preferredWidth
        #expect(wCap == UnreadBadgeView.width(count: 120))
        #expect(badge.cachedCountTextWidth?.text == "99+")
    }

    @Test func agentPillCachesTextWidthPerPillAndFontWhileMatchingStaticWidth() {
        let view = SidebarAgentPillView(frame: NSRect(x: 0, y: 0, width: 160, height: 22))
        let regular = SidebarAgentPill.font
        let larger = NSFont.systemFont(ofSize: regular.pointSize + 3, weight: .medium)

        #expect(view.cachedPillTextWidth == nil)
        let running = view.pillWidth(for: .running, font: regular)
        #expect(running == SidebarAgentPill.running.width(font: regular))
        #expect(view.cachedPillTextWidth?.pill == .running)
        #expect(view.cachedPillTextWidth?.font == regular)
        #expect(view.pillWidth(for: .running, font: regular) == running)

        let approval = view.pillWidth(for: .needsApproval, font: regular)
        #expect(approval == SidebarAgentPill.needsApproval.width(font: regular))
        #expect(view.cachedPillTextWidth?.pill == .needsApproval)

        let enlarged = view.pillWidth(for: .needsApproval, font: larger)
        #expect(enlarged == SidebarAgentPill.needsApproval.width(font: larger))
        #expect(view.cachedPillTextWidth?.font == larger)
    }
}
