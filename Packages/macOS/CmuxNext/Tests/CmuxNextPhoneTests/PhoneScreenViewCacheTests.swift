import AppKit
@testable import CmuxNextPhone
import Testing

@MainActor
@Suite
struct PhoneScreenViewCacheTests {
    @Test func layoutSkipsUnchangedBoundsAndSameSizeFrames() {
        let view = PhoneScreenView(frame: NSRect(x: 0, y: 0, width: 300, height: 600))
        view.layout()
        #expect(view.layoutApplyCount == 1)

        view.layout()
        view.layout()
        #expect(view.layoutApplyCount == 1)

        let first = NSImage(size: NSSize(width: 390, height: 844))
        view.show(image: first)
        view.layout()
        #expect(view.layoutApplyCount == 2)

        let secondSameSize = NSImage(size: NSSize(width: 390, height: 844))
        view.show(image: secondSameSize)
        view.layout()
        #expect(view.layoutApplyCount == 2)

        view.frame = NSRect(x: 0, y: 0, width: 360, height: 700)
        view.layout()
        #expect(view.layoutApplyCount == 3)
    }
}
