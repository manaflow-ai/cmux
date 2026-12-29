import AppKit
@testable import CmuxNextTerminal
import QuartzCore
import Testing

@MainActor
@Suite(.serialized)
struct TerminalFrameHoldViewCacheTests {
    private func makeImage(width: Int = 8, height: Int = 8) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    @Test func heldFrameViewSkipsRedundantContentsAndScaleWrites() {
        let view = HeldFrameView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        var contentsWrites = 0
        var scaleWrites = 0
        view.onContentsWrite = { contentsWrites += 1 }
        view.onScaleWrite = { scaleWrites += 1 }

        let source = CALayer()
        source.contentsGravity = .topLeft
        source.contentsScale = 2
        let first = makeImage()
        let second = makeImage()
        let rect = NSRect(x: 0, y: 0, width: 320, height: 240)

        view.show(first, like: source, frame: rect)
        #expect(contentsWrites == 1)
        #expect(scaleWrites == 1)

        // Repeat show and updateLayer with the same image identity skip layer writes.
        view.show(first, like: source, frame: rect)
        view.updateLayer()
        #expect(contentsWrites == 1)
        #expect(scaleWrites == 1)

        // External layer.contents drift is repaired by updateLayer.
        view.layer?.contents = nil
        view.updateLayer()
        #expect(contentsWrites == 2)

        // Switching image or scale writes only what changed.
        view.show(second, like: source, frame: rect)
        #expect(contentsWrites == 3)
        #expect(scaleWrites == 1)

        source.contentsScale = 1
        view.show(second, like: source, frame: rect)
        #expect(contentsWrites == 3)
        #expect(scaleWrites == 2)

        // Clearing writes once and repeat clears are no-ops.
        view.clear()
        #expect(contentsWrites == 4)
        view.clear()
        #expect(contentsWrites == 4)
    }
}
