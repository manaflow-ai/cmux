import AppKit
import Foundation
import Testing
@testable import CmuxNextBrowser

/// Guards for CMUX-2247: `HibernatedBrowserTab`'s snapshot view must display Retina snapshots at
/// logical `px / scale` points with `.scaleNone` + `.alignTopLeft` + `clipsToBounds = true` so
/// resizing or waking never distorts aspect ratio.
@MainActor
struct HibernatedBrowserTabSnapshotTests {
    private static func makeImage(width: Int, height: Int) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }

    @Test func hibernatedSnapshotUsesUnscaledTopLeftLogicalSize() throws {
        _ = NSApplication.shared
        let pixelWidth = 640
        let pixelHeight = 480
        let cgImage = try Self.makeImage(width: pixelWidth, height: pixelHeight)
        let tab = HibernatedBrowserTab(
            id: .random(),
            engine: .cef,
            profile: BrowserProfileID.default,
            state: BrowserTabState(url: URL(string: "https://example.com"), title: "Example"),
            favicon: nil,
            restoreState: .chromium(""),
            snapshot: { cgImage }
        )
        defer { tab.close() }

        let view = tab.contentView
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        view.layoutSubtreeIfNeeded()

        let imageView = try #require(view.subviews.compactMap { $0 as? NSImageView }.first)
        #expect(imageView.imageScaling == NSImageScaling.scaleNone)
        #expect(imageView.imageAlignment == NSImageAlignment.alignTopLeft)
        #expect(imageView.clipsToBounds)
        #expect(imageView.frame == view.bounds)

        let expectedScale = max(view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2, 1)
        let image = try #require(imageView.image)
        #expect(abs(image.size.width - CGFloat(pixelWidth) / expectedScale) < 0.001)
        #expect(abs(image.size.height - CGFloat(pixelHeight) / expectedScale) < 0.001)
    }
}
