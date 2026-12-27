public import AppKit
public import CoreGraphics
public import Foundation
import ImageIO
import Testing

/// Shared gallery output helpers (package/repo root lookup, recursive subview walk, PNG export)
/// usable from any test target that depends on `CmuxNextTestSupport`.
public enum GalleryTestSupport {
    public static let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    public static let repoRoot = packageRoot
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    @MainActor
    public static func all(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(all)
    }

    public static func write(_ image: CGImage, to url: URL) throws {
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
    }
}
