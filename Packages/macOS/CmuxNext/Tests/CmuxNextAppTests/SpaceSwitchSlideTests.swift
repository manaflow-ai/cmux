import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextSidebar
import QuartzCore
import Testing

/// The slide of a space switch by dot, key, wheel, palette or CLI (`SidebarSpacePaging.prepareSwitchSlide`): the new
/// space's rows are in place in the switch's own turn (`SpaceSwitchSameTurnTests`), and they push a picture of the old
/// rows out. Each test holds the slide's end (`slideEnd`) and reads both springs at times it picks, so no test
/// waits for Core Animation or depends on how fast the host draws.
@MainActor @Suite(.serialized)
struct SpaceSwitchSlideTests {
    /// The slides' ends, in the order the slides began: a test ends one when it says so.
    final class Ends {
        var waiting: [@MainActor () -> Void] = []
    }

    static func paging(_ bench: SpaceSwitchBench) -> (SidebarSpacePaging, Ends) {
        let paging = bench.controller.sidebar.container.sidebarView.spacePaging, ends = Ends()
        paging.slideEnd = { ends.waiting.append($0) }
        return (paging, ends)
    }

    /// The spring that moves `view`, if one does.
    static func spring(_ view: NSView) -> CASpringAnimation? {
        view.layer?.animation(forKey: SidebarSpacePaging.translationKey) as? CASpringAnimation
    }

    /// Where `spring` shows its page `time` seconds after it began: a critically damped spring from rest.
    static func place(_ spring: CASpringAnimation, at time: Double) throws -> Double {
        let from = try #require(spring.fromValue as? NSNumber).doubleValue, to = try #require(spring.toValue as? NSNumber).doubleValue
        let omega = (spring.stiffness / spring.mass).squareRoot()
        #expect(abs(spring.damping - 2 * omega * spring.mass) < 0.001 && spring.initialVelocity == 0, "the slide's spring can pass its end")
        return to + (from - to) * (1 + omega * time) * exp(-omega * time)
    }

    /// Nothing of a slide is left: no picture, no motion, no clip, and the list is in its place.
    static func expectNothingLeft(_ paging: SidebarSpacePaging, _ step: Comment) {
        #expect(paging.slideOut == nil, step)
        #expect(paging.still == nil, step)
        #expect(paging.page.layer?.animation(forKey: SidebarSpacePaging.translationKey) == nil, step)
        #expect(paging.page.layer?.transform.m41 == 0, step)
        #expect(paging.page.layer?.mask == nil, step)
        #expect(!paging.host.clipsToBounds, step)
        #expect(SpaceSwitchBench.pages(in: paging.host).isEmpty, step)
    }

    @Test func aSwitchSlidesTheOldRowsOutAndEndsWithNothingLeft() async throws {
        let bench = try await SpaceSwitchSameTurnTests.bench()
        defer { bench.close() }
        Motion.reduceMotionOverride = false // no await below: no other test sees it
        defer { Motion.reduceMotionOverride = nil }
        let (paging, ends) = Self.paging(bench)
        // Forward the new rows come from the right, back from the left.
        for (room, side) in [(1, 1.0), (0, -1.0)] {
            bench.services.windows.switchProfile(bench.rooms[room], in: bench.state)
            let width = Double(paging.width)
            let picture = try #require(paging.slideOut, "the switch to space \(room) does not slide")
            #expect(SpaceSwitchBench.pages(in: paging.host) == [picture], "one picture is beside the list")
            #expect(picture.list == nil && picture.layer?.sublayers?.first?.contents != nil, "the old rows are a picture, not a second list")
            #expect(picture.hitTest(NSPoint(x: picture.frame.midX, y: picture.frame.midY)) == nil, "the picture takes the new rows' clicks")
            let rows = try #require(Self.spring(paging.page)), old = try #require(Self.spring(picture))
            #expect(try abs(Self.place(rows, at: 0) - side * width) < 0.5, "the new rows start one page to the side")
            #expect(try abs(Self.place(old, at: 0)) < 0.5, "the old rows start where they were")
            var last = width
            for step in 1...20 {
                let time = rows.duration * Double(step) / 20
                let new = try Self.place(rows, at: time), gone = try Self.place(old, at: time)
                #expect(abs(new - gone - side * width) < 0.5, "the pages part at \(time) s")
                #expect(new * side >= 0 && new * side < last, "the new rows do not come steadily in at \(time) s")
                last = new * side
            }
            #expect(last < 1, "the slide ends \(last) pt off its place")
            #expect(old.duration == rows.duration)
            #expect(ends.waiting.count == 1 && paging.slideOut === picture, "the slide went before its end")
            ends.waiting.removeFirst()()
            Self.expectNothingLeft(paging, "after the slide to space \(room)")
            #expect(picture.superview == nil)
            SpaceSwitchSameTurnTests.expectShown(bench.rooms[room], in: bench, after: "the slide's end")
        }
    }

    /// A switch, and a swipe, while a slide runs: its picture goes at once, and its late end touches nothing newer.
    @Test func anInterruptedSlideEndsCleanly() async throws {
        let bench = try await SpaceSwitchSameTurnTests.bench()
        defer { bench.close() }
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }
        let (paging, ends) = Self.paging(bench)
        bench.services.windows.switchProfile(bench.rooms[1], in: bench.state)
        let first = try #require(paging.slideOut)
        bench.services.windows.switchProfile(bench.rooms[0], in: bench.state)
        let second = try #require(paging.slideOut)
        #expect(second !== first && first.superview == nil, "the first slide's picture stays")
        #expect(SpaceSwitchBench.pages(in: paging.host) == [second])
        try #require(ends.waiting.count == 2)
        ends.waiting.removeFirst()()
        #expect(paging.slideOut === second && Self.spring(paging.page) != nil, "the first slide's late end stopped the second")
        ends.waiting.removeFirst()()
        Self.expectNothingLeft(paging, "after the second slide")
        SpaceSwitchSameTurnTests.expectShown(bench.rooms[0], in: bench, after: "two switches in a row")

        bench.services.windows.switchProfile(bench.rooms[1], in: bench.state)
        let third = try #require(paging.slideOut)
        paging.start()
        #expect(paging.slideOut == nil && third.superview == nil, "the fingers take the list with the picture still there")
        #expect(paging.pager != nil, "the swipe did not begin")
        ends.waiting.removeFirst()()
        #expect(paging.pager != nil, "the slide's late end took the list from the fingers")
    }

    @Test func withReduceMotionASwitchDoesNotSlide() async throws {
        let bench = try await SpaceSwitchSameTurnTests.bench()
        defer { bench.close() }
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let (paging, ends) = Self.paging(bench)
        for room in [1, 0] {
            bench.services.windows.switchProfile(bench.rooms[room], in: bench.state)
            Self.expectNothingLeft(paging, "the switch to space \(room) with Reduce Motion")
            #expect(ends.waiting.isEmpty)
            SpaceSwitchSameTurnTests.expectShown(bench.rooms[room], in: bench, after: "a switch with Reduce Motion")
        }
    }
}
