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

    @Test func hibernatedDownscaledLeavePictureFillsCapturedViewportAndStaysTopLeftClippedOnResize() throws {
        _ = NSApplication.shared
        // Downscaled `leavePicture` thumbnail (`PreviewImageCache.pagePixelSize = 640x640` max)
        // captured from a 1200x750 pt Retina pane must fill 1200x750 pt (NOT 320x200 pt postage stamp),
        // and stay pinned top-left at 1200x750 pt clipped by `view.clipsToBounds` when the pane resizes.
        let downscaled = try Self.makeImage(width: 640, height: 400)
        let capturedViewport = CGSize(width: 1200, height: 750)
        let tab = HibernatedBrowserTab(
            id: .random(),
            engine: .cef,
            profile: BrowserProfileID.default,
            state: BrowserTabState(url: URL(string: "https://example.com"), title: "Example"),
            favicon: nil,
            restoreState: .chromium(""),
            snapshotPointSize: capturedViewport,
            snapshot: { downscaled }
        )
        defer { tab.close() }

        let view = tab.contentView
        view.frame = NSRect(origin: .zero, size: capturedViewport)
        view.layoutSubtreeIfNeeded()

        let imageView = try #require(view.subviews.compactMap { $0 as? NSImageView }.first)
        #expect(view.clipsToBounds)
        #expect(imageView.clipsToBounds)
        #expect(imageView.imageAlignment == NSImageAlignment.alignTopLeft)
        #expect(imageView.imageScaling == NSImageScaling.scaleProportionallyUpOrDown)
        #expect(imageView.frame == NSRect(x: 0, y: 0, width: 1200, height: 750))

        // Resize pane to 1400x749 pt: snapshot must stay exact 1200x750 pt pinned to top-left (zero stretch/shrink).
        view.frame = NSRect(x: 0, y: 0, width: 1400, height: 749)
        view.layoutSubtreeIfNeeded()
        #expect(imageView.frame.size == capturedViewport)
        #expect(imageView.frame.minX == 0)
        #expect(imageView.frame.maxY == view.bounds.maxY)
    }

    @Test func hibernatedSnapshotWithoutCapturedPointSizeFallsBackToProportionalBoundsFill() throws {
        _ = NSApplication.shared
        let downscaled = try Self.makeImage(width: 640, height: 400)
        let tab = HibernatedBrowserTab(
            id: .random(),
            engine: .cef,
            profile: BrowserProfileID.default,
            state: BrowserTabState(url: URL(string: "https://example.com"), title: "Example"),
            favicon: nil,
            restoreState: .chromium(""),
            snapshot: { downscaled }
        )
        defer { tab.close() }

        let view = tab.contentView
        view.frame = NSRect(x: 0, y: 0, width: 1000, height: 625)
        view.layoutSubtreeIfNeeded()

        let imageView = try #require(view.subviews.compactMap { $0 as? NSImageView }.first)
        #expect(imageView.frame == view.bounds)
        #expect(imageView.imageScaling == NSImageScaling.scaleProportionallyUpOrDown)
        #expect(imageView.imageAlignment == NSImageAlignment.alignTopLeft)
    }
}
