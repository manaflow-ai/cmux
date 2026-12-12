import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import QuartzCore
import Testing

/// User 2026-12-08, of an open group's drag: "there is still a considerable delay before the drag follows my cursor
/// for the first time" (spelling corrected). A lifted group's card was made as tall as the whole group and cut to its
/// header and three rows on the move spring: for the spring's time it was not the group under the pointer. The card
/// is its cut in the frame it lifts in now (`DragLiftView.cap`): no layer of it springs at the lift, and its surface
/// is laid out for the first time at the cut.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarLiftCardStartTests {
    /// A group's card as the list makes it at a lift (`SidebarReorderLift.lift`): 200 pt wide and `height` tall, in
    /// a window, not laid out yet.
    static func card(height: CGFloat) -> (DragLiftView, SidebarLiftBlockView, NSWindow) {
        _ = NSApplication.shared
        let content = SidebarLiftBlockView(frame: NSRect(x: 0, y: 0, width: 200, height: height))
        let lift = DragLiftView(content: content, count: 1, material: .liquidGlass)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 240, height: 400), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 400))
        window.contentView = root
        window.orderFrontRegardless()
        lift.frame = NSRect(x: 20, y: 0, width: 200, height: height)
        root.addSubview(lift)
        return (lift, content, window)
    }

    /// The keys of the animations on `layer`, on its mask and on every layer under it.
    static func animationKeys(_ layer: CALayer?) -> [String] {
        guard let layer else { return [] }
        return (layer.animationKeys() ?? []) + animationKeys(layer.mask) + (layer.sublayers ?? []).flatMap { animationKeys($0) }
    }

    /// A group of ten rows and one of a thousand: the cut card is 128 pt tall at once, its surface and its content
    /// with it, the fading edge ends at its bottom, and 0 springs of the cut run on its layers. The landing still
    /// grows it back to the whole group on the move spring.
    @Test(arguments: [320, 32_000] as [CGFloat])
    func aCutCardIsItsCutInTheFrameItLiftsIn(full: CGFloat) throws {
        let (lift, content, window) = Self.card(height: full)
        defer { window.close() }
        lift.cap(to: 128, fade: 16)
        #expect(lift.frame.height == 128, "the card is \(lift.frame.height) pt tall, not its cut")
        #expect(lift.background.frame.height == 128, "the card's surface was laid out \(lift.background.frame.height) pt tall")
        #expect(content.frame.height == 128, "the card's content was laid out \(content.frame.height) pt tall")
        let springs = Self.animationKeys(lift.layer).filter { $0.hasPrefix("morph.") || $0.hasPrefix("cap.") }
        #expect(springs.isEmpty, "the cut ran on \(springs.count) springs: \(springs.prefix(4))")
        let mask = try #require(lift.liftCap?.mask, "the cut card has no fading edge")
        #expect(content.layer?.mask === mask, "the fading edge is not on the card's content")
        #expect(abs(mask.frame.maxY - 128) < 0.5, "the fading edge ends at \(mask.frame.maxY), not at the cut card's bottom")
        // Where this host animates moves: the landing's growth keeps its spring.
        guard Motion.sidebar.animatesMovement(in: window) else { return }
        lift.morph(to: NSRect(x: 20, y: 0, width: 200, height: full))
        #expect(lift.frame.height == full, "the landing did not grow the card back to the group")
        #expect(Self.animationKeys(lift.layer).contains { $0.hasPrefix("morph.") }, "the landing's growth lost its spring")
    }
}
