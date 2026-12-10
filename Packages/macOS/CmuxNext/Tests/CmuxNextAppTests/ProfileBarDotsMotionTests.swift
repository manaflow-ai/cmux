import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// The space dots move with care (Lucas 2026-12-05: "animate the bottom dots more carefully"): a dot's look follows
/// the chip through a swipe, a new space moves the dots one by one instead of crossfading two pictures, the chip lands
/// with the rows, and a swipe does not run the strip rules each frame.
@MainActor @Suite(.serialized, .closesItsWindows) struct ProfileBarDotsMotionTests {
    /// A bar with `count` uncolored spaces (the first current), at rest, in a window.
    private func makeBar(count: Int, width: CGFloat = 240) -> (ProfileBarView, NSWindow) {
        _ = NSApplication.shared
        let model = SidebarModel()
        model.profiles = (0..<count).map { SidebarProfile(id: ProfileKey("space\($0)"), name: "Space \($0)") }
        model.activeProfileID = model.profiles.first?.id
        let view = ProfileBarView(model: model)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 28), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        view.frame = NSRect(x: 0, y: 0, width: width, height: 28)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        view.refresh()
        return (view, window)
    }

    @Test func aDotsLookFollowsTheChipThroughASwipe() {
        let (view, window) = makeBar(count: 3)
        defer { window.close() }
        let rects = view.slotRects()
        #expect(PagingChip.emphasis(view, 0, rects: rects) == nil, "at rest the state draws as it is")
        PagingChip.move(view, to: (rects[1].midX - rects[0].midX) / 2)
        #expect(abs((PagingChip.emphasis(view, 0, rects: rects) ?? -1) - 0.5) < 0.01)
        #expect(abs((PagingChip.emphasis(view, 1, rects: rects) ?? -1) - 0.5) < 0.01)
        #expect(PagingChip.emphasis(view, 2, rects: rects) == 0)
    }

    @Test func aNewSpaceMovesTheDotsOneByOne() throws {
        let (view, window) = makeBar(count: 2)
        defer { window.close() }
        view.model.profiles.append(SidebarProfile(id: ProfileKey("space2"), name: "Space 2"))
        view.refresh()
        let rects = view.slotRects()
        #expect(rects.count == 4, "the slots follow the new space count, not a cached strip")
        guard Motion.sidebar.animatesMovement(in: window) else {
            #expect(view.stripChange == nil)
            return
        }
        let change = try #require(view.stripChange)
        #expect(view.marks.isHidden, "the one-picture marks give way to the moving dots")
        #expect(change.dots.count == 3)
        #expect(change.dots[ProfileKey("space2")]?.frame == rects[2], "the new dot lands on its slot")
        #expect(change.plus.frame == rects[3], "the + lands on its slot")
        view.endStripChange()
        #expect(!view.marks.isHidden)
        #expect(view.stripChange == nil)
    }

    @Test func aReorderLeavesTheDotsToTheDrag() {
        let (view, window) = makeBar(count: 3)
        defer { window.close() }
        view.model.profiles.reverse()
        view.refresh()
        #expect(view.stripChange == nil)
    }

    @Test func theChipLandsWithTheRows() {
        let (view, window) = makeBar(count: 3)
        defer { window.close() }
        view.model.activeProfileID = view.model.profiles[2].id
        view.refresh()
        guard Motion.sidebar.animatesMovement(in: window) else { return }
        let keys = view.indicator.layer?.animationKeys() ?? []
        #expect(keys.contains("spacePaging.chip"), "\(keys)")
        #expect(!keys.contains("position"), "not the 0.15 s selection spring")
    }
}
