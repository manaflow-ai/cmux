import AppKit
@testable import CmuxNextPages
import Testing

@Suite("PageStandInPicture cache")
@MainActor
struct PageStandInPictureCacheTests {
    private static func makeBitmapRep(pixels: Int, points: CGFloat) throws -> NSBitmapImageRep {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixels,
            pixelsHigh: pixels,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        rep.size = NSSize(width: points, height: points)
        return rep
    }

    @Test func skipsDuplicateBackingScaleContentsGeneration() throws {
        let image = NSImage(size: NSSize(width: 24, height: 24))
        image.addRepresentation(try Self.makeBitmapRep(pixels: 24, points: 24))
        image.addRepresentation(try Self.makeBitmapRep(pixels: 48, points: 24))
        #expect(image.recommendedLayerContentsScale(2) == 2)
        #expect(image.recommendedLayerContentsScale(1) == 1)

        let picture = PageStandInPicture(image)
        var draws = 0
        picture.onDrawContents = { draws += 1 }

        picture.draw(at: 2)
        picture.draw(at: 2)
        #expect(draws == 0)

        picture.draw(at: 1)
        #expect(draws == 1)

        picture.draw(at: 1)
        #expect(draws == 1)
    }
}
