// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
@testable import CmuxAgentCursorKit
import QuartzCore
import Testing

/// Browser use draws the cursor in a y-down host (the window overlay), Computer Use in a y-up one
/// (a screen panel). Both must show the same pixels: the same kite, name tag and chip.
@MainActor
@Suite struct AgentCursorKiteTests {
    static let size = CGSize(width: 220, height: 140)

    /// Renders one cursor with its tip at (40, 30) from the top-left, in a host of either
    /// orientation, top row first.
    static func render(yDown: Bool) throws -> [UInt8] {
        let host = CALayer()
        host.bounds = CGRect(origin: .zero, size: size)
        host.anchorPoint = .zero
        host.isGeometryFlipped = yDown
        let kite = AgentCursorKite(yDown: yDown, scale: 1)
        kite.label = "Claude"
        kite.showChip(.text("Click"), pinned: true)
        host.addSublayer(kite.root)
        let tip = CGPoint(x: 40, y: yDown ? 30 : size.height - 30)
        kite.place(at: tip)
        let width = Int(size.width), height = Int(size.height)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                             space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        // CGContext is y up; a flipped host draws into a flipped context, like AppKit's flipped views.
        if yDown {
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
        }
        host.render(in: context)
        let data = try #require(context.data)
        let bytes = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: width * height * 4))
        kite.invalidate()
        return bytes
    }

    @Test func bothHostOrientationsDrawTheSameCursor() throws {
        let down = try Self.render(yDown: true)
        let up = try Self.render(yDown: false)
        #expect(down.contains { $0 != 0 }, "the cursor drew something")
        var differing = 0
        for (a, b) in zip(down, up) where abs(Int(a) - Int(b)) > 24 { differing += 1 }
        // Text anti-aliasing may differ by a few pixels; shapes, tag and chip must line up.
        #expect(differing < down.count / 200, "\(differing) bytes differ between the browser and Computer Use hosts")
    }

    @Test func chipSitsUnderTheTagAndTagRestsBelowRightOfTheTip() {
        let kite = AgentCursorKite(yDown: true, scale: 1)
        kite.label = "Codex"
        kite.showChip(.keys(["⌘", "S"]), pinned: true)
        let tag = kite.tagFrameFromTip
        #expect(tag.minX == AgentCursorKite.tagOffset.x && tag.minY == AgentCursorKite.tagOffset.y)
        #expect(kite.chipSize.width > 0)
        kite.clearChip()
        #expect(kite.chipSize == .zero && kite.chip == nil)
        kite.invalidate()
    }

    /// A click mid-glide ripples where and when the pointer lands, not at the target while the
    /// pointer is still on its way; an event at the glide's own target leaves the glide playing.
    @Test func clickFeedbackWaitsForTheGlideToLand() throws {
        let host = CALayer()
        let kite = AgentCursorKite(yDown: true, scale: 1)
        host.addSublayer(kite.root)
        kite.place(at: CGPoint(x: 10, y: 10))
        let played = kite.glide(to: CGPoint(x: 400, y: 300), animated: true, speed: 1)
        #expect(played > 0.1)
        #expect(kite.timeToArrival > 0)
        #expect((kite.root.sublayers ?? []).allSatisfy { $0.animation(forKey: "comet") == nil })
        // Same target again (a click right after its move): the glide keeps playing.
        let again = kite.glide(to: CGPoint(x: 400, y: 300), animated: true, speed: 1)
        #expect(kite.body.animation(forKey: "glide") != nil, "an event at the glide's target must not snap it")
        #expect(again > 0 && again <= played)
        let before = CACurrentMediaTime()
        kite.ripple(animated: true, speed: 1)
        let rings = (kite.root.sublayers ?? []).compactMap { $0.animation(forKey: "ripple") }
        let ring = try #require(rings.first)
        #expect(ring.beginTime >= before + again * 0.5, "the ripple waits for the pointer to land")
        let squish = try #require(kite.figure.animation(forKey: "squish"))
        #expect(squish.beginTime >= before + again * 0.5)
        // Unanimated (Reduce Motion), nothing waits.
        kite.place(at: CGPoint(x: 50, y: 50))
        #expect(kite.timeToArrival == 0)
        kite.clearEffects()
        #expect((kite.root.sublayers ?? []).allSatisfy { $0.animation(forKey: "ripple") == nil })
        kite.invalidate()
    }
}
