import AppKit
@testable import CmuxNextHomeEngine
import Testing

@MainActor @Suite("HomeChiefPictureCropCanvas and HomeChiefComputerSleepFace path caches")
struct HomeChiefCropAndSleepFaceCacheTests {
    @Test("HomeChiefPictureCropCanvas reuses overlay paths across repeated draws and invalidates on bounds change")
    func cachesOverlayPathsAcrossPanAndZoom() throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8,
                                         bytesPerRow: 64 * 4, space: space,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(ctx.makeImage())
        let canvas = HomeChiefPictureCropCanvas(image: image)
        let first = canvas.overlayPaths()
        canvas.setZoom(2.0)
        let second = canvas.overlayPaths()
        #expect(second.outside === first.outside)
        #expect(second.ring === first.ring)

        canvas.frame = NSRect(x: 0, y: 0, width: 320, height: 320)
        let resized = canvas.overlayPaths()
        #expect(resized.outside !== first.outside)
        #expect(resized.ring !== first.ring)
    }

    @Test("HomeChiefComputerSleepFace exposes prebuilt immutable static geometry")
    func prebuildsImmutableSleepFacePaths() {
        #expect(!HomeChiefComputerSleepFace.discPath.isEmpty)
        #expect(!HomeChiefComputerSleepFace.awakeEyesPath.isEmpty)
        #expect(!HomeChiefComputerSleepFace.sleepingEyesPath.isEmpty)
        #expect(HomeChiefComputerSleepFace.zStrokes.count == 3)
        #expect(HomeChiefComputerSleepFace.zStrokes.allSatisfy { !$0.path.isEmpty })
    }
}
