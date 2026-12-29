import AppKit
@testable import CmuxNextBridge
import CmuxNextTestSupport
import CoreGraphics
import Testing

@MainActor @Suite(.closesItsWindows)
struct TabDragGhostPanelCacheTests {
    @Test func skipsRedundantMotionRenderAndThumbnailTransactions() throws {
        let ghost = TabDragGhostPanel(
            tabImage: nil,
            tabSize: CGSize(width: 160, height: 28),
            grabOffset: CGPoint(x: 20, y: 14),
            aspect: 1.6,
            scale: 2,
            onGlass: false
        )
        defer { ghost.panel.closeAfterTest() }

        let m1 = TabDragGhostMotion(rect: CGRect(x: 100, y: 100, width: 160, height: 28), cardness: 0)
        let m2 = TabDragGhostMotion(rect: CGRect(x: 140, y: 120, width: 160, height: 28), cardness: 0)

        ghost.render(m1)
        #expect(ghost.renderApplyCount == 1)

        ghost.render(m1)
        #expect(ghost.renderApplyCount == 1)

        ghost.render(m2)
        #expect(ghost.renderApplyCount == 2)

        ghost.setThumbnail(nil)
        #expect(ghost.thumbnailApplyCount == 0)

        let ctx = try #require(CGContext(
            data: nil,
            width: 4,
            height: 4,
            bitsPerComponent: 8,
            bytesPerRow: 16,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try #require(ctx.makeImage())
        ghost.setThumbnail(image)
        #expect(ghost.thumbnailApplyCount == 1)

        ghost.setThumbnail(image)
        #expect(ghost.thumbnailApplyCount == 1)

        ghost.setThumbnail(nil)
        #expect(ghost.thumbnailApplyCount == 2)
    }
}
