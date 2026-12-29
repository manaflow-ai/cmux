import AppKit
import CoreGraphics
@testable import CmuxNextSettingsWindow
import Testing

@MainActor
@Suite struct DensityOverlayCanvasFastPathTests {
    private static func makeImage(width: Int, height: Int) throws -> CGImage {
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try #require(ctx.makeImage())
    }

    @Test func contentSizeMatchesAcrossAllModesAndSkipsUnchangedResizes() throws {
        let ref = try Self.makeImage(width: 100, height: 60)
        let live = try Self.makeImage(width: 140, height: 80)
        let canvas = DensityOverlayCanvas()

        canvas.state = DensityOverlayCanvasState(
            mode: .sideBySide,
            reference: ref,
            live: live,
            scale: 0.5,
            spacing: 12,
            padding: 8
        )
        #expect(canvas.contentSize == NSSize(width: 70 + 16, height: 30 + 40 + 12 + 16))
        #expect(canvas.frame.size == canvas.contentSize)

        // Single-image side-by-side omits inter-image spacing.
        canvas.state.reference = nil
        #expect(canvas.contentSize == NSSize(width: 70 + 16, height: 40 + 16))

        // Overlay / difference use the max of both dimensions; opacity/offset keep frame size steady.
        canvas.state = DensityOverlayCanvasState(
            mode: .overlay,
            reference: ref,
            live: live,
            scale: 1,
            opacity: 0.5,
            padding: 4
        )
        let expectedOverlay = NSSize(width: 148, height: 88)
        #expect(canvas.contentSize == expectedOverlay)
        #expect(canvas.frame.size == expectedOverlay)

        canvas.state.opacity = 0.75
        canvas.state.offset = CGPoint(x: 10, y: -4)
        #expect(canvas.frame.size == expectedOverlay)

        // Flip uses whichever image is currently shown.
        canvas.state.mode = .flip
        canvas.state.flipShowsReference = true
        #expect(canvas.contentSize == NSSize(width: 108, height: 68))
        canvas.state.flipShowsReference = false
        #expect(canvas.contentSize == NSSize(width: 148, height: 88))
    }
}
