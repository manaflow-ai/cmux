import AppKit
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct SidebarFaviconRenditionsFIFOTests {
    private static func makeImage() throws -> CGImage {
        let ctx = try #require(CGContext(
            data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        return try #require(ctx.makeImage())
    }

    @Test func evictsOldestEntryFIFOInsteadOfWipingCache() throws {
        let renditions = SidebarFaviconRenditions(capacity: 2)
        let img0 = try Self.makeImage()
        let img1 = try Self.makeImage()
        let img2 = try Self.makeImage()

        let d0 = renditions.drawing(SidebarFavicon(img0), side: 16, scale: 2, ground: 1)
        let d1 = renditions.drawing(SidebarFavicon(img1), side: 16, scale: 2, ground: 1)
        let d2 = renditions.drawing(SidebarFavicon(img2), side: 16, scale: 2, ground: 1)

        // img1 and img2 stay warm after img2 triggers FIFO eviction of img0.
        let d1Again = renditions.drawing(SidebarFavicon(img1), side: 16, scale: 2, ground: 1)
        let d2Again = renditions.drawing(SidebarFavicon(img2), side: 16, scale: 2, ground: 1)
        #expect(d1Again.image === d1.image)
        #expect(d2Again.image === d2.image)

        // img0 was evicted FIFO so it redraws a fresh NSImage instance.
        let d0Again = renditions.drawing(SidebarFavicon(img0), side: 16, scale: 2, ground: 1)
        #expect(d0Again.image !== d0.image)
    }
}
