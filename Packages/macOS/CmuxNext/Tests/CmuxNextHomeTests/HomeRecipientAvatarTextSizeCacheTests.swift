import AppKit
@testable import CmuxNextHome
import Testing

/// ``HomeRecipientAvatarView`` caches its monogram CoreText size across repeated repaints and
/// invalidates when the shown recipient changes.
@MainActor @Suite struct HomeRecipientAvatarTextSizeCacheTests {
    private static func render(_ view: NSView) throws {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let ctx = try #require(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        view.draw(view.bounds)
        NSGraphicsContext.restoreGraphicsState()
    }

    @Test func cachesTextSizeAcrossRepaintsAndInvalidatesOnRecipientChange() throws {
        let view = HomeRecipientAvatarView(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
        var measured: [String] = []
        view.measureTextSize = { text, _ in
            measured.append(text)
            return NSSize(width: CGFloat(text.count * 7), height: 14)
        }

        view.show(nil, name: "Ada Lovelace")
        try Self.render(view)
        try Self.render(view)
        try Self.render(view)
        #expect(measured == ["AL"])

        view.show(nil, name: "Grace Hopper")
        try Self.render(view)
        try Self.render(view)
        #expect(measured == ["AL", "GH"])
    }
}
