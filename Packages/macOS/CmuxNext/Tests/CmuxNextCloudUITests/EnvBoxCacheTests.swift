#if DEBUG
import AppKit
@testable import CmuxNextCloudUI
import Testing

@MainActor @Suite struct EnvBoxCacheTests {
    @Test func cachesRoundedPathsAcrossRepeatedDrawsAndColorChanges() throws {
        let box = EnvBox(nil, fill: .systemBlue, border: .systemGray, borderWidth: 1, corner: .radius(8))
        var rebuilds = 0
        box.onRebuildPaths = { rebuilds += 1 }
        box.frame = NSRect(x: 0, y: 0, width: 120, height: 40)

        func drawOnce() throws {
            let rep = try #require(NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: max(1, Int(box.bounds.width)),
                pixelsHigh: max(1, Int(box.bounds.height)),
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ))
            let ctx = try #require(NSGraphicsContext(bitmapImageRep: rep))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            box.draw(box.bounds)
            NSGraphicsContext.restoreGraphicsState()
        }

        try drawOnce()
        #expect(rebuilds == 1)

        // Repeated draws at unchanged bounds reuse cached CGPaths.
        try drawOnce()
        try drawOnce()
        #expect(rebuilds == 1)

        // Changing fill/border colors while keeping both present reuses cached CGPaths.
        box.fill = .systemGreen
        box.border = .labelColor
        try drawOnce()
        #expect(rebuilds == 1)

        // Toggling border off invalidates the cached path key.
        box.border = nil
        try drawOnce()
        #expect(rebuilds == 2)

        // Resizing invalidates the cached path key.
        box.frame = NSRect(x: 0, y: 0, width: 160, height: 48)
        try drawOnce()
        #expect(rebuilds == 3)

        try drawOnce()
        #expect(rebuilds == 3)
    }
}
#endif
