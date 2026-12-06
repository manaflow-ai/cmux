import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing

@Suite struct SidebarDrawerTests {
    @Test func leftSideDragAndFlickPhysics() {
        var pager = SidebarDrawerPager(isOpen: false)
        pager.drag(by: 160, width: 400, side: .left)
        #expect(pager.progress == 0.4)
        #expect(pager.targetOpen(velocity: 0, width: 400, side: .left))

        var small = SidebarDrawerPager(isOpen: false)
        small.drag(by: 80, width: 400, side: .left)
        #expect(!small.targetOpen(velocity: 0, width: 400, side: .left))
        #expect(small.targetOpen(velocity: 600, width: 400, side: .left))

        var closing = SidebarDrawerPager(isOpen: true)
        closing.drag(by: -150, width: 400, side: .left)
        #expect(!closing.targetOpen(velocity: 0, width: 400, side: .left))
        #expect(closing.targetOpen(velocity: 600, width: 400, side: .left))
    }

    @Test func rightSideDirectionsMirror() {
        var pager = SidebarDrawerPager(isOpen: false)
        pager.drag(by: -160, width: 400, side: .right)
        #expect(pager.progress == 0.4)
        #expect(pager.targetOpen(velocity: 0, width: 400, side: .right))
        #expect(!pager.targetOpen(velocity: 600, width: 400, side: .right))
    }

    @Test func filtersAndSearchMatchItems() {
        let agent = SidebarDrawerItem(
            id: "a1", kind: .agent, title: "Fix login", subtitle: "cmux · mac-1",
            preview: "Waiting for tool approval", state: .needsYou, unread: true, targetID: "s1"
        )
        let terminal = SidebarDrawerItem(
            id: "t1", kind: .terminal, title: "zsh", subtitle: "api · main",
            preview: "tests failed", state: .failed, unread: false, targetID: "tab1"
        )
        let working = SidebarDrawerItem(
            id: "a2", kind: .agent, title: "Refactor sidebar", subtitle: nil,
            preview: nil, state: .working(since: nil), unread: false, targetID: "s2"
        )

        #expect(SidebarDrawerFilter.needsAttention.matches(agent))
        #expect(SidebarDrawerFilter.needsAttention.matches(terminal))
        #expect(!SidebarDrawerFilter.needsAttention.matches(working))
        #expect(SidebarDrawerFilter.agents.matches(agent))
        #expect(!SidebarDrawerFilter.agents.matches(terminal))
        #expect(SidebarDrawerFilter.terminals.matches(terminal))
        #expect(SidebarDrawerFilter.working.matches(working))
        #expect(SidebarDrawerFilter.unread.matches(agent))
        #expect(!SidebarDrawerFilter.unread.matches(terminal))

        #expect(agent.matchesQuery("  APPROVAL "))
        #expect(terminal.matchesQuery("main"))
        #expect(!working.matchesQuery("nonexistent"))
    }

    @Test func contentBadgesAndStateToggle() async {
        let waiting = SidebarDrawerItem(id: "a1", kind: .agent, title: "A", state: .needsYou, unread: true, targetID: "s1")
        let idle = SidebarDrawerItem(id: "t1", kind: .terminal, title: "T", state: .idle, unread: false, targetID: "tab1")
        let content = SidebarDrawerContent(threads: [waiting], activity: [waiting], inbox: [waiting, idle], spaces: [], archived: [])
        #expect(content.badgeCount(for: .threads) == 1)
        #expect(content.badgeCount(for: .inbox) == 1)
        #expect(content.badgeCount(for: .spaces) == 0)
        #expect(content.totalAttentionCount == 1)

        await MainActor.run {
            let state = SidebarDrawerState()
            #expect(state.resolvedWidth(baseSidebarWidth: 220) >= SidebarDrawerState.defaultWidth)
            state.customWidth = 900
            #expect(state.resolvedWidth(baseSidebarWidth: 220) == SidebarDrawerState.maxWidth)
            state.toggle(mode: .inbox)
            #expect(state.isOpen && state.mode == .inbox)
            state.toggle(mode: .activity)
            #expect(state.isOpen && state.mode == .activity)
            state.toggle(mode: .activity)
            #expect(!state.isOpen)
        }
    }
}
