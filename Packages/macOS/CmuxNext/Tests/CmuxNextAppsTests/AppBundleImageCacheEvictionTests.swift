import AppKit
@testable import CmuxNextApps
import Foundation
import Testing

@MainActor @Suite struct AppBundleImageCacheEvictionTests {
    private static func tinyPNG(red: UInt8) throws -> Data {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let color = NSColor(srgbRed: CGFloat(red) / 255, green: 0.4, blue: 0.6, alpha: 1)
        rep.setColor(color, atX: 0, y: 0)
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    @Test func boundedFIFOEvictionRetainsRecentBundleAndInlineImages() throws {
        _ = NSApplication.shared
        let cache = AppBundleImageCache(maxImages: 2, maxInline: 2)

        // Inline data URL FIFO eviction.
        let urlA = "data:image/png;base64," + (try Self.tinyPNG(red: 10)).base64EncodedString()
        let urlB = "data:image/png;base64," + (try Self.tinyPNG(red: 120)).base64EncodedString()
        let urlC = "data:image/png;base64," + (try Self.tinyPNG(red: 240)).base64EncodedString()

        _ = try #require(cache.image(path: urlA, in: nil))
        let inlineB = try #require(cache.image(path: urlB, in: nil))
        #expect(cache.inlineCount == 2)
        #expect(cache.inlineDecodeCount == 2)

        _ = try #require(cache.image(path: urlC, in: nil))
        #expect(cache.inlineCount == 2)
        #expect(cache.inlineDecodeCount == 3)

        let hitB = try #require(cache.image(path: urlB, in: nil))
        #expect(hitB === inlineB)
        #expect(cache.inlineDecodeCount == 3)

        _ = try #require(cache.image(path: urlA, in: nil))
        #expect(cache.inlineDecodeCount == 4)

        // File-backed bundle image FIFO eviction.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AppBundleImageCacheEvictionTests.\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        for (name, r) in [("a.png", UInt8(20)), ("b.png", UInt8(140)), ("c.png", UInt8(220))] {
            try Self.tinyPNG(red: r).write(to: dir.appendingPathComponent(name))
        }

        _ = try #require(cache.image(path: "a.png", in: dir))
        let fileB = try #require(cache.image(path: "b.png", in: dir))
        #expect(cache.imageCount == 2)
        #expect(cache.imageDecodeCount == 2)

        _ = try #require(cache.image(path: "c.png", in: dir))
        #expect(cache.imageCount == 2)
        #expect(cache.imageDecodeCount == 3)

        let fileHitB = try #require(cache.image(path: "b.png", in: dir))
        #expect(fileHitB === fileB)
        #expect(cache.imageDecodeCount == 3)

        _ = try #require(cache.image(path: "a.png", in: dir))
        #expect(cache.imageDecodeCount == 4)
    }
}
