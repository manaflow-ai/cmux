import AppKit
@testable import CmuxNextSidebar
import QuartzCore
import Testing

/// A release's switch goes at once and the live list takes over the glide of the page beside (Lucas 2026-12-06:
/// "quick swipes is super bad": sent at the glide's end, the switch ran as the next swipe started). The hand-over
/// copies the glide whole, its absolute begin time included, so nothing on screen jumps.
@MainActor @Suite struct SpacePagingHandOffTests {
    @Test func theLiveListTakesTheGlideOfThePageBeside() throws {
        let beside = SpacePageView(frame: NSRect(x: 0, y: 0, width: 240, height: 400))
        let live = SpacePageView(frame: beside.frame)
        beside.wantsLayer = true
        live.wantsLayer = true
        let layer = try #require(beside.layer)
        let glide = CABasicAnimation(keyPath: "transform.translation.x")
        glide.fromValue = 180
        glide.toValue = 0
        glide.duration = 0.6
        glide.beginTime = 1234.5
        layer.setValue(0, forKeyPath: "transform.translation.x")
        layer.add(glide, forKey: SidebarSpacePaging.translationKey)
        SidebarSpacePaging.mirror(beside, to: live)
        let copied = try #require(live.layer?.animation(forKey: SidebarSpacePaging.translationKey) as? CABasicAnimation)
        #expect(copied.beginTime == 1234.5, "the same moment of the same glide")
        #expect(copied.fromValue as? Int == 180)
        #expect((live.layer?.value(forKeyPath: "transform.translation.x") as? NSNumber)?.doubleValue == 0)
    }

    @Test func aPageAtRestHandsOverNoGlide() {
        let beside = SpacePageView(frame: NSRect(x: 0, y: 0, width: 240, height: 400))
        let live = SpacePageView(frame: beside.frame)
        beside.wantsLayer = true
        live.wantsLayer = true
        SidebarSpacePaging.mirror(beside, to: live)
        #expect(live.layer?.animation(forKey: SidebarSpacePaging.translationKey) == nil)
    }
}
