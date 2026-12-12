import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// A direct profile selection superseding a swipe must release the swipe lock.
@MainActor
struct SidebarSpacePagingTests {
    private func sidebar(width: CGFloat = 240, activeIndex: Int = 0) -> (SidebarModel, SidebarView) {
        let model = SidebarModel()
        model.profiles = (0..<3).map { SidebarProfile(id: ProfileKey("space\($0)"), name: "Space \($0)") }
        model.activeProfileID = ProfileKey("space\(activeIndex)")
        let sidebar = SidebarView(model: model, design: DesignSettings())
        sidebar.frame = NSRect(x: 0, y: 0, width: width, height: 600)
        sidebar.layoutSubtreeIfNeeded()
        return (model, sidebar)
    }

    @Test func supersedingSelectionReleasesPendingSwipe() {
        let (model, sidebar) = sidebar()
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }

        sidebar.spacePaging.scroll(.began, deltaX: -180, time: 0)
        sidebar.spacePaging.scroll(.ended, deltaX: 0, time: 0.1)
        #expect(sidebar.spacePaging.pendingTarget == ProfileKey("space1"))

        // The settle's completion (the swipe's own switch) waits on Core Animation, so the
        // direct selection lands first, as a click on a dot mid-settle does in the app.
        model.apply(.switchProfile(ProfileKey("space2")))
        sidebar.spacePaging.modelDidSwitch()
        #expect(sidebar.spacePaging.pendingTarget == nil)

        // The lock is gone: the wheel pages again, from the space the selection chose.
        sidebar.spacePaging.page(by: -1)
        #expect(model.activeProfileID == ProfileKey("space1"))
    }

    /// A dot click while the fingers still hold the pages: the pages showed the old space, so they go and the next
    /// event of the swipe starts again from the space the click chose.
    @Test func aSelectionMidSwipeEndsTheHeldPages() {
        let (model, sidebar) = sidebar()
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }

        sidebar.spacePaging.scroll(.began, deltaX: -60, time: 0)
        #expect(sidebar.spacePaging.neighbor?.index == 1)
        model.apply(.switchProfile(ProfileKey("space2")))
        sidebar.spacePaging.modelDidSwitch()
        #expect(sidebar.spacePaging.neighbor == nil)

        sidebar.spacePaging.scroll(.changed, deltaX: 60, time: 0.05)
        #expect(sidebar.spacePaging.neighbor?.index == 1, "the swipe goes on from space 2, toward space 1")
    }

    @Test func pullPastLastSpaceCreatesSpaceWithinTrackpadReach() {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }

        for width in [240, 360] as [CGFloat] {
            let (model, sidebar) = sidebar(width: width, activeIndex: 2)
            let before = model.profiles.count
            sidebar.spacePaging.scroll(.began, deltaX: -SidebarSpacePaging.createPullPoints, time: 0)
            sidebar.spacePaging.scroll(.ended, deltaX: 0, time: 0.15)
            #expect(model.profiles.count == before + 1, "width \(width): pull of \(SidebarSpacePaging.createPullPoints)pt should create a space")
        }
    }

    @Test func shortOvershootPastLastSpaceDoesNotCreateSpace() {
        let (model, sidebar) = sidebar(width: 240, activeIndex: 2)
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }

        let before = model.profiles.count
        sidebar.spacePaging.scroll(.began, deltaX: -90, time: 0)
        sidebar.spacePaging.scroll(.ended, deltaX: 0, time: 0.1)
        #expect(model.profiles.count == before)
    }

    @Test func liftOffJitterWhileCueIsFullStillCreatesSpace() {
        let (model, sidebar) = sidebar(width: 240, activeIndex: 2)
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }

        let before = model.profiles.count
        sidebar.spacePaging.scroll(.began, deltaX: -160, time: 0)
        sidebar.spacePaging.showCreateCue(pull: sidebar.spacePaging.createPull)
        #expect(sidebar.spacePaging.createCue?.isFull == true)
        sidebar.spacePaging.scroll(.changed, deltaX: 4, time: 0.05)
        sidebar.spacePaging.scroll(.ended, deltaX: 0, time: 0.1)
        #expect(model.profiles.count == before + 1)
    }

    @Test func pullingBackToUnfillCancelsSpaceCreation() {
        let (model, sidebar) = sidebar(width: 240, activeIndex: 2)
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }

        let before = model.profiles.count
        sidebar.spacePaging.scroll(.began, deltaX: -180, time: 0)
        sidebar.spacePaging.showCreateCue(pull: sidebar.spacePaging.createPull)
        #expect(sidebar.spacePaging.createCue?.isFull == true)
        sidebar.spacePaging.scroll(.changed, deltaX: 30, time: 0.05)
        sidebar.spacePaging.showCreateCue(pull: max(0, sidebar.spacePaging.pager?.raw ?? 0))
        #expect(sidebar.spacePaging.createCue?.isFull == false)
        sidebar.spacePaging.scroll(.ended, deltaX: 0, time: 0.1)
        #expect(model.profiles.count == before)
    }

    @Test func pullingBackToRestCancelsEvenIfCueStillLaggingFull() {
        let (model, sidebar) = sidebar(width: 240, activeIndex: 2)
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }

        let before = model.profiles.count
        sidebar.spacePaging.scroll(.began, deltaX: -180, time: 0)
        sidebar.spacePaging.showCreateCue(pull: sidebar.spacePaging.createPull)
        #expect(sidebar.spacePaging.createCue?.isFull == true)
        sidebar.spacePaging.scroll(.changed, deltaX: 80, time: 0.05)
        sidebar.spacePaging.scroll(.ended, deltaX: 0, time: 0.1)
        #expect(model.profiles.count == before)
    }
}
