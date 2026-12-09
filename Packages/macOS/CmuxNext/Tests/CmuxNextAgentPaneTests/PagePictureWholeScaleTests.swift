import AppKit
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// 2026-12-08: a kept picture was drawn a fraction smaller than the page it stood in for (about 1/1300 in both axes,
/// read on two films of a cold New Tab key), so the page's right side moved by a point when the live page arrived.
/// The layer's scale came from the picture's pixels against its declared points, and the two were a point apart. A
/// picture of counted pixels is drawn at its whole scale: its pixels lie one to one from its top-left corner, as the
/// live page's do, whatever part of a point its declared size is off.
@MainActor
struct PagePictureWholeScaleTests {
    /// A picture of `wide` by `high` pixels (one bitmap), declared at `size` points.
    private static func picture(wide: Int, high: Int, size: NSSize) throws -> NSImage {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: wide, pixelsHigh: high, bitsPerSample: 8,
                                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                   bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = size
        let image = NSImage(size: size)
        image.addRepresentation(bitmap)
        return image
    }

    /// The scale the cover's layer draws `image` at, in a window of `scale`.
    private static func drawnScale(_ image: NSImage, scale: CGFloat) -> CGFloat? {
        let cover = NSView(frame: NSRect(origin: .zero, size: image.size))
        cover.wantsLayer = true
        AgentPagePicture.draw(image, at: nil, in: cover, scale: scale)
        return cover.layer?.contentsScale
    }

    /// The picture the films showed: 875 by 650 pixels declared 875 by 649 points. Its layer drew it at about 1.00077.
    @Test func aPictureDeclaredAPointShorterThanItsPixelsIsDrawnOneToOne() throws {
        let image = try Self.picture(wide: 875, high: 650, size: NSSize(width: 875, height: 649))
        #expect(Self.drawnScale(image, scale: 1) == 1, "the picture is drawn at another scale than the page it stands in for")
    }

    /// A page in a pane of half-point size, two pixels a point: Chromium sizes the page in whole points, so the
    /// picture's pixels are half a point short of its declared size each way.
    @Test func aPictureOfAPageInAHalfPointPaneIsDrawnAtTwoPixelsAPoint() throws {
        let image = try Self.picture(wide: 1750, high: 1298, size: NSSize(width: 875.5, height: 649.5))
        #expect(Self.drawnScale(image, scale: 2) == 2, "the picture is drawn at another scale than the page it stands in for")
    }

    /// A picture whose pixels and points agree keeps its scale, in a window of its scale or of another.
    @Test func aPictureAtAWholeScaleKeepsIt() throws {
        let image = try Self.picture(wide: 1750, high: 1298, size: NSSize(width: 875, height: 649))
        #expect(Self.drawnScale(image, scale: 2) == 2)
        #expect(Self.drawnScale(image, scale: 1) == 2, "a picture taken at two pixels a point drew twice its size in a window of one")
    }

    /// The whole scale is read only where the pixels say one: within a point of the declared width.
    @Test func aWholeScaleIsReadOnlyFromPixelsWithinAPointOfTheDeclaredWidth() {
        #expect(AgentPagePicture.wholeScale(pixelsWide: 875, pointsWide: 875) == 1)
        #expect(AgentPagePicture.wholeScale(pixelsWide: 1750, pointsWide: 875.5) == 2)
        #expect(AgentPagePicture.wholeScale(pixelsWide: 120, pointsWide: 60.5) == 2)
        #expect(AgentPagePicture.wholeScale(pixelsWide: 2625, pointsWide: 875) == 3)
        // A picture at one and a half pixels a point, a thumbnail, no pixels, no width: the layer's own reading stays.
        #expect(AgentPagePicture.wholeScale(pixelsWide: 300, pointsWide: 200) == nil)
        #expect(AgentPagePicture.wholeScale(pixelsWide: 200, pointsWide: 875) == nil)
        #expect(AgentPagePicture.wholeScale(pixelsWide: 0, pointsWide: 875) == nil)
        #expect(AgentPagePicture.wholeScale(pixelsWide: 875, pointsWide: 0) == nil)
    }
}
