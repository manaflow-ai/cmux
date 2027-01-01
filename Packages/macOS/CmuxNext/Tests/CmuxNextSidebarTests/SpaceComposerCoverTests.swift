import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import QuartzCore
import Testing

/// The Create a Space page covers the sidebar from the titlebar row down to the footer. It has no fill, so every
/// view laid out under it is cleared (alpha 0, never hidden, so the switch slide and the rows' layout run as usual
/// under it), and given back when the page goes. A hidden list left the Chief row at a stale height under the new
/// space's workspace (2026-12-07).
@MainActor @Suite(.serialized, .closesItsWindows) struct SpaceComposerCoverTests {
    private func sidebar() -> SidebarView {
        let sidebar = SidebarView(model: SidebarModel(sections: []), design: DesignSettings())
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 600)
        sidebar.layoutSubtreeIfNeeded()
        return sidebar
    }

    private func windowedSidebar() -> (SidebarView, NSWindow) {
        let sidebar = sidebar()
        let window = NSWindow(contentRect: sidebar.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = sidebar
        sidebar.layoutSubtreeIfNeeded()
        return (sidebar, window)
    }

    private func draw(_ sidebar: SidebarView) {
        sidebar.needsLayout = true
        sidebar.layoutSubtreeIfNeeded()
    }

    @Test func thePageClearsTheListUnderItWithoutHidingIt() {
        let sidebar = sidebar()
        let page = SpaceComposerView()
        sidebar.spaceComposer = page
        draw(sidebar)
        #expect(page.superview === sidebar)
        #expect(page.frame.minY == sidebar.titlebarHeight)
        #expect(sidebar.edgeFade.alphaValue == 0)
        #expect(!sidebar.edgeFade.isHidden)
        #expect(sidebar.aboveFade.alphaValue == 0)
        #expect(page.alphaValue == 1)
    }

    @Test func aLayoutWhileThePageShowsKeepsTheListCleared() {
        let sidebar = sidebar()
        sidebar.spaceComposer = SpaceComposerView()
        draw(sidebar)
        sidebar.setChromeRevealed(true)
        draw(sidebar)
        #expect(sidebar.edgeFade.alphaValue == 0)
        #expect(sidebar.aboveFade.alphaValue == 0)
    }

    @Test func thePageGoingGivesTheListBack() {
        let sidebar = sidebar()
        let page = SpaceComposerView()
        sidebar.spaceComposer = page
        draw(sidebar)
        sidebar.spaceComposer = nil
        draw(sidebar)
        #expect(page.superview == nil)
        #expect(sidebar.edgeFade.alphaValue == 1)
        #expect(sidebar.composerHidden.isEmpty)
    }

    @Test func aClosingPageLeavesTheComposerSlotAtOnce() {
        let sidebar = sidebar()
        sidebar.spaceComposer = SpaceComposerView()
        draw(sidebar)
        sidebar.closeSpaceComposer(.created)
        #expect(sidebar.spaceComposer == nil)
        #expect(sidebar.edgeFade.alphaValue == 1)
    }

    @Test func openingSlidesInFromTrailingEdgeWithOutgoingSnapshot() throws {
        let oldReduce = Motion.reduceMotionOverride
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = oldReduce }
        let (sidebar, window) = windowedSidebar()
        defer { window.closeAfterTest() }
        defer { window.contentView = nil }

        let transition = sidebar.prepareSpaceComposerTransition()
        #expect(transition.outgoing != nil)

        let page = SpaceComposerView()
        sidebar.openSpaceComposer(page, transition: transition)

        #expect(page.clipsToBounds)
        #expect(page.layer?.masksToBounds == true)
        let enter = try #require(page.layer?.animation(forKey: SidebarView.composerEnterKey) as? CASpringAnimation)
        #expect(enter.keyPath == "sublayerTransform.translation.x")
        #expect((enter.fromValue as? NSNumber)?.doubleValue == Double(page.bounds.width))
        #expect((enter.toValue as? NSNumber)?.doubleValue == 0)

        let outgoing = try #require(sidebar.outgoingComposer)
        #expect(outgoing.superview === sidebar)
        #expect(outgoing.clipsToBounds)
        let out = try #require(outgoing.layer?.animation(forKey: SidebarView.composerOutgoingKey) as? CASpringAnimation)
        #expect((out.fromValue as? NSNumber)?.doubleValue == 0)
        #expect((out.toValue as? NSNumber)?.doubleValue == -Double(page.bounds.width))

        // Re-opening with the same page replaces the outgoing snapshot cleanly without stacking duplicates.
        let beforeCount = sidebar.subviews.count
        sidebar.openSpaceComposer(page, transition: transition)
        #expect(sidebar.subviews.count == beforeCount)

        // A layout pass during the slide-in keeps the outgoing snapshot visible while clearing the live list.
        draw(sidebar)
        #expect(sidebar.outgoingComposer?.alphaValue == 1)
        #expect(sidebar.edgeFade.alphaValue == 0)

        // Cancelling mid-slide-in clears the outgoing snapshot, drops the enter glide, and starts the exit glide.
        sidebar.closeSpaceComposer(.cancelled)
        #expect(sidebar.outgoingComposer == nil)
        #expect(page.layer?.animation(forKey: SidebarView.composerEnterKey) == nil)
        let exit = try #require(page.layer?.animation(forKey: SidebarView.composerExitKey) as? CASpringAnimation)
        #expect((exit.toValue as? NSNumber)?.doubleValue == Double(page.bounds.width))
    }

    /// Cancel slides the space before back in beside the leaving page (#77165). Every other switch, before it or
    /// after it, shows its space at rest (#40301).
    @Test func onlyTheSwitchOfACancelledPageSlidesTheList() {
        let oldReduce = Motion.reduceMotionOverride
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = oldReduce }
        let (sidebar, window) = windowedSidebar()
        defer { window.closeAfterTest() }
        defer { window.contentView = nil }
        let space0 = ProfileKey("space0"), space1 = ProfileKey("space1"), paging = sidebar.spacePaging
        sidebar.model.profiles = [SidebarProfile(id: space0, name: "Space 1"), SidebarProfile(id: space1, name: "Space 2")]
        sidebar.model.activeProfileID = space0
        sidebar.renderNow()
        sidebar.model.activeProfileID = space1
        sidebar.renderNow()
        #expect(paging.slideOut == nil, "a switch nobody asked a slide for slides")
        sidebar.openSpaceComposer(SpaceComposerView())
        sidebar.closeSpaceComposer(.cancelled)
        sidebar.model.activeProfileID = space0
        sidebar.renderNow()
        #expect(paging.slideOut != nil, "the list does not slide back in with the cancelled page")
        sidebar.model.activeProfileID = space1
        sidebar.renderNow()
        #expect(paging.slideOut == nil && !paging.slidesNextSwitch, "the switch after the cancel slides")
        #expect(paging.page.layer?.animation(forKey: SidebarSpacePaging.translationKey) == nil, "the list is in flight")
    }

    @Test func openingUnderReduceMotionSkipsSlideAnimation() {
        let oldReduce = Motion.reduceMotionOverride
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = oldReduce }
        let (sidebar, window) = windowedSidebar()
        defer { window.closeAfterTest() }
        defer { window.contentView = nil }

        let transition = sidebar.prepareSpaceComposerTransition()
        #expect(transition.outgoing == nil)

        let page = SpaceComposerView()
        sidebar.openSpaceComposer(page, transition: transition)

        #expect(page.layer?.animation(forKey: SidebarView.composerEnterKey) == nil)
        #expect(sidebar.outgoingComposer == nil)
    }

    @Test func pullToCreateCarriesVelocitySuppressesOneSwitchSlideAndSettlesWhenCancelled() throws {
        let oldReduce = Motion.reduceMotionOverride
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = oldReduce }
        let (sidebar, window) = windowedSidebar()
        defer { window.closeAfterTest() }
        defer { window.contentView = nil }

        let space0 = ProfileKey("space0"), space1 = ProfileKey("space1")
        sidebar.model.profiles = [SidebarProfile(id: space0, name: "Space 1"), SidebarProfile(id: space1, name: "Space 2")]
        sidebar.model.activeProfileID = space1
        sidebar.renderNow()

        var sentNewProfile = 0
        sidebar.model.onIntent = { intent in
            if case .newProfile = intent { sentNewProfile += 1 }
        }

        // Pull past the last space and place the rubber-banded offset so the page is visibly shifted on screen.
        sidebar.spacePaging.scroll(.began, deltaX: -50, time: 0.0)
        sidebar.spacePaging.scroll(.changed, deltaX: -400, time: 0.05)
        sidebar.spacePaging.shown = 0.2
        sidebar.spacePaging.place(offset: 0.2, animated: nil)
        sidebar.spacePaging.showCreateCue(pull: SidebarSpacePaging.createPull)
        sidebar.spacePaging.scroll(.ended, deltaX: 0, time: 0.1)

        #expect(sentNewProfile == 1)
        #expect(sidebar.spacePaging.holdingCreate)
        #expect(sidebar.spacePaging.sentAt != nil)
        #expect(sidebar.spacePaging.createVelocity < 0)
        let heldShift = sidebar.spacePaging.shift(of: sidebar.spacePaging.page)
        #expect(heldShift < -10)

        // Capturing the transition preserves the page's held transform and consumes velocity; the list does not slide.
        let transition = sidebar.prepareSpaceComposerTransition()
        #expect(transition.outgoing != nil)
        #expect(transition.velocity < 0)
        #expect(sidebar.spacePaging.createVelocity == 0)
        #expect(sidebar.spacePaging.shift(of: sidebar.spacePaging.page) == heldShift)
        #expect(sidebar.spacePaging.prepareSwitchSlide(leaving: space1, entering: space0) == nil)

        // Cancelling a pending create glides the held rubber-band back to 0.
        sidebar.cancelPendingSpaceCreate()
        #expect(!sidebar.spacePaging.holdingCreate)
        #expect(sidebar.spacePaging.sentAt == nil)
        let settle = try #require(sidebar.spacePaging.page.layer?.animation(forKey: SidebarSpacePaging.translationKey) as? CASpringAnimation)
        #expect((settle.toValue as? NSNumber)?.doubleValue == 0)
    }

    @Test func cancelPendingSpaceCreateDoesNotInterruptUnrelatedSwipe() {
        let oldReduce = Motion.reduceMotionOverride
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = oldReduce }
        let (sidebar, window) = windowedSidebar()
        defer { window.closeAfterTest() }
        defer { window.contentView = nil }

        let space0 = ProfileKey("space0"), space1 = ProfileKey("space1")
        sidebar.model.profiles = [SidebarProfile(id: space0, name: "Space 1"), SidebarProfile(id: space1, name: "Space 2")]
        sidebar.model.activeProfileID = space0
        sidebar.renderNow()

        sidebar.spacePaging.scroll(.began, deltaX: -80, time: 0)
        #expect(sidebar.spacePaging.pager != nil)
        #expect(!sidebar.spacePaging.holdingCreate)

        sidebar.cancelPendingSpaceCreate()
        #expect(sidebar.spacePaging.pager != nil)
    }

    @Test func preparingWhileLeavingComposerIsVisibleRestoresItsVisibility() {
        let oldReduce = Motion.reduceMotionOverride
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = oldReduce }
        let (sidebar, window) = windowedSidebar()
        defer { window.closeAfterTest() }
        defer { window.contentView = nil }

        let first = SpaceComposerView()
        sidebar.openSpaceComposer(first)
        sidebar.closeSpaceComposer(.cancelled)
        #expect(sidebar.leavingComposer === first)
        #expect(!first.isHidden)

        _ = sidebar.prepareSpaceComposerTransition()
        #expect(!first.isHidden, "preparing only hides leavingComposer during snapshot capture")

        let second = SpaceComposerView()
        sidebar.openSpaceComposer(second)
        #expect(sidebar.leavingComposer == nil)
        #expect(first.superview == nil)
    }

    @Test func claimAndFinishGuardConcurrentCreatesAndOpenWithSlideIn() throws {
        let oldReduce = Motion.reduceMotionOverride
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = oldReduce }
        let (sidebar, window) = windowedSidebar()
        defer { window.closeAfterTest() }
        defer { window.contentView = nil }

        #expect(sidebar.claimPendingSpaceCreate())
        #expect(!sidebar.claimPendingSpaceCreate(), "a second create while one is in flight is ignored")

        let page = SpaceComposerView()
        sidebar.finishSpaceComposerCreate(shouldPrepare: true, performSwitch: { true }, makePage: { page })
        #expect(sidebar.spaceComposer === page)
        #expect(page.layer?.animation(forKey: SidebarView.composerEnterKey) is CASpringAnimation)
        #expect(sidebar.outgoingComposer != nil)
        #expect(sidebar.claimPendingSpaceCreate(), "claiming is available again once the previous create finished")
        sidebar.cancelPendingSpaceCreate()
    }
}
