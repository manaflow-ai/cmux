import AppKit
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
        #expect(small.targetOpen(velocity: 320, width: 400, side: .left))

        var closing = SidebarDrawerPager(isOpen: true)
        closing.drag(by: -150, width: 400, side: .left)
        #expect(!closing.targetOpen(velocity: 0, width: 400, side: .left))
        #expect(closing.targetOpen(velocity: 320, width: 400, side: .left))
    }

    @Test func rightSideDirectionsMirror() {
        var pager = SidebarDrawerPager(isOpen: false)
        pager.drag(by: -160, width: 400, side: .right)
        #expect(pager.progress == 0.4)
        #expect(pager.targetOpen(velocity: 0, width: 400, side: .right))
        #expect(!pager.targetOpen(velocity: 320, width: 400, side: .right))
    }

    @Test func scrollGestureStaysAliveAcrossStationaryAndViewMovement() {
        var g = SidebarDrawerScrollGesture()
        #expect(g.handle(phase: .mayBegin, deltaX: 0, deltaY: 0, insideSidebar: true, canStartDrawer: { $0 > 0 }, canCatchAnimation: false) == .passThrough)
        #expect(g.handle(phase: .began, deltaX: 1, deltaY: 0, insideSidebar: true, canStartDrawer: { $0 > 0 }, canCatchAnimation: false) == .passThrough)
        #expect(g.handle(phase: .changed, deltaX: 4, deltaY: 0, insideSidebar: true, canStartDrawer: { $0 > 0 }, canCatchAnimation: false) == .beginDrawer(deltaX: 5))
        #expect(g.isDrivingDrawer)
        // Pausing fingers mid-swipe (.stationary) must NOT abort the drag
        #expect(g.handle(phase: .stationary, deltaX: 0, deltaY: 0, insideSidebar: false, canStartDrawer: { _ in false }, canCatchAnimation: false) == .consume)
        #expect(g.isDrivingDrawer)
        // Continues 1:1 and reverses smoothly even when pointer leaves sidebar or drawer slides underneath
        #expect(g.handle(phase: .changed, deltaX: 40, deltaY: 0, insideSidebar: false, canStartDrawer: { _ in false }, canCatchAnimation: false) == .dragDrawer(deltaX: 40))
        #expect(g.handle(phase: .changed, deltaX: -20, deltaY: 0, insideSidebar: false, canStartDrawer: { _ in false }, canCatchAnimation: false) == .dragDrawer(deltaX: -20))
        // Ending releases and consumes trailing momentum so lists don't bounce
        #expect(g.handle(phase: .ended, deltaX: 0, deltaY: 0, insideSidebar: false, canStartDrawer: { _ in false }, canCatchAnimation: false) == .endDrawer)
        #expect(!g.isDrivingDrawer)
        #expect(g.handle(phase: .momentumBegan, deltaX: 12, deltaY: 0, insideSidebar: true, canStartDrawer: { _ in true }, canCatchAnimation: false) == .consume)
        #expect(g.handle(phase: .momentumEnded, deltaX: 0, deltaY: 0, insideSidebar: true, canStartDrawer: { _ in true }, canCatchAnimation: false) == .consume)
    }

    @Test func scrollGestureHandlesZeroMomentumAndSkippedEndedAndVertical() {
        var g = SidebarDrawerScrollGesture()
        #expect(g.handle(phase: .began, deltaX: 5, deltaY: 0, insideSidebar: true, canStartDrawer: { $0 > 0 }, canCatchAnimation: false) == .beginDrawer(deltaX: 5))
        // Slow drag ends with NO momentum; a later .changed outside sidebar must NOT be swallowed
        #expect(g.handle(phase: .ended, deltaX: 0, deltaY: 0, insideSidebar: true, canStartDrawer: { _ in true }, canCatchAnimation: false) == .endDrawer)
        #expect(g.handle(phase: .changed, deltaX: 10, deltaY: 0, insideSidebar: false, canStartDrawer: { _ in true }, canCatchAnimation: false) == .passThrough)

        // macOS can transition straight to momentum without an explicit .ended event
        #expect(g.handle(phase: .began, deltaX: 5, deltaY: 0, insideSidebar: true, canStartDrawer: { $0 > 0 }, canCatchAnimation: false) == .beginDrawer(deltaX: 5))
        #expect(g.handle(phase: .momentumBegan, deltaX: 3, deltaY: 0, insideSidebar: true, canStartDrawer: { _ in true }, canCatchAnimation: false) == .endDrawer)
        #expect(!g.isDrivingDrawer)
        #expect(g.handle(phase: .momentumEnded, deltaX: 0, deltaY: 0, insideSidebar: true, canStartDrawer: { _ in true }, canCatchAnimation: false) == .consume)

        // Vertical scroll locks passthrough even if later events drift horizontally
        #expect(g.handle(phase: .began, deltaX: 0, deltaY: -8, insideSidebar: true, canStartDrawer: { _ in true }, canCatchAnimation: false) == .passThrough)
        #expect(g.handle(phase: .changed, deltaX: 25, deltaY: -2, insideSidebar: true, canStartDrawer: { _ in true }, canCatchAnimation: false) == .passThrough)
        #expect(g.handle(phase: .ended, deltaX: 0, deltaY: 0, insideSidebar: true, canStartDrawer: { _ in true }, canCatchAnimation: false) == .passThrough)
    }

    @Test @MainActor func drawerAndPanelStayFlushOnLeftAndRightAndSideFlip() {
        let model = SidebarModel()
        model.width = 240
        let container = SidebarContainerView(model: model)
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        host.addSubview(container)
        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            container.topAnchor.constraint(equalTo: host.topAnchor),
            container.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
        host.layoutSubtreeIfNeeded()

        let drawerW = model.drawer.resolvedWidth(baseSidebarWidth: model.width)
        container.drawer.beginDrag(initialDeltaX: drawerW * 0.5, drawerWidth: drawerW, time: 1.0)
        host.layoutSubtreeIfNeeded()
        #expect(!container.drawer.drawerView.isHidden)
        #expect(!container.panel.isHidden)
        #expect(abs(container.drawer.drawerView.frame.maxX - container.panel.frame.minX) < 1.0)

        // Release settles open cleanly
        container.drawer.releaseDrag(drawerWidth: drawerW, time: 1.02)
        container.drawer.settleMotion?.motionSettle()
        host.layoutSubtreeIfNeeded()
        #expect(model.drawer.isOpen)
        #expect(container.drawer.progress == 1)
        #expect(container.panel.isHidden)
        #expect(abs(container.drawer.drawerView.frame.minX) < 0.5)

        // Flip to right side while open keeps drawer full-bleed and panel shifted out
        container.side = .right
        host.layoutSubtreeIfNeeded()
        #expect(abs(container.drawer.drawerView.frame.minX) < 0.5)

        // Dragging right on right-side sidebar closes cleanly with drawer flush to panel.maxX
        container.drawer.beginDrag(initialDeltaX: drawerW * 0.5, drawerWidth: drawerW, time: 2.0)
        host.layoutSubtreeIfNeeded()
        #expect(abs(container.drawer.drawerView.frame.minX - container.panel.frame.maxX) < 1.0)

        container.drawer.releaseDrag(drawerWidth: drawerW, time: 2.02)
        container.drawer.settleMotion?.motionSettle()
        host.layoutSubtreeIfNeeded()
        #expect(!model.drawer.isOpen)
        #expect(container.drawer.progress == 0)
        #expect(container.drawer.drawerView.isHidden)
        #expect(abs(container.panel.frame.minX) < 0.5)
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
