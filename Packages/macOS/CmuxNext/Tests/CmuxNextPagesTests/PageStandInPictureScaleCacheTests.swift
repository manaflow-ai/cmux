import AppKit
@testable import CmuxNextPages
import Testing

@MainActor
@Suite struct PageStandInPictureScaleCacheTests {
    @Test func matchingBackingScaleSkipsRedundantContentsUpload() throws {
        let image = NSImage(size: NSSize(width: 40, height: 30))
        image.lockFocus()
        NSColor.red.setFill()
        NSRect(x: 0, y: 0, width: 40, height: 30).fill()
        image.unlockFocus()

        let standIn = PageStandInPicture(image)
        let expectedScale = image.recommendedLayerContentsScale(2)
        #expect(standIn.appliedScale == expectedScale)
        let firstContents = try #require(standIn.layer?.contents as AnyObject?)

        // Triggering viewDidChangeBackingProperties with no window or same scale keeps cached contents.
        standIn.viewDidChangeBackingProperties()
        #expect(standIn.appliedScale == expectedScale)
        #expect((standIn.layer?.contents as AnyObject?) === firstContents)
    }
}
