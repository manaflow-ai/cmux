import AppKit
@testable import CmuxNextHomeEngine
import CoreGraphics
import Testing

@MainActor
struct HomeChiefPictureCropCanvasCacheTests {
    @Test func skipsRedundantDisplayInvalidationsWhenZoomOrPanClampsUnchanged() throws {
        let ctx = try #require(CGContext(
            data: nil,
            width: 64,
            height: 64,
            bitsPerComponent: 8,
            bytesPerRow: 256,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try #require(ctx.makeImage())
        let canvas = HomeChiefPictureCropCanvas(image: image)

        var zoomCallbacks: [CGFloat] = []
        canvas.onZoom = { zoomCallbacks.append($0) }

        canvas.setZoom(1)
        #expect(canvas.zoomInvalidateCount == 0)

        canvas.zoom(by: -0.5)
        #expect(canvas.zoomInvalidateCount == 0)
        #expect(zoomCallbacks.isEmpty)

        canvas.setZoom(2)
        #expect(canvas.zoomInvalidateCount == 1)

        canvas.setZoom(2)
        #expect(canvas.zoomInvalidateCount == 1)

        canvas.zoom(by: 0.5)
        #expect(canvas.zoomInvalidateCount == 2)
        #expect(zoomCallbacks.count == 1)
    }
}
