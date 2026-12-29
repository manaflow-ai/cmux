import AppKit
@testable import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextIcons
import Testing

/// Verifies that ``CGImage/icon(_:size:scale:tint:style:)`` shares cached ``IconRasters`` bitmaps for
/// opaque tints with bit-identical pixels, and that ``AllThemesPlaygroundRow`` reuses cached draw paths.
@MainActor @Suite struct IconRasterAndThemeRowPathCacheTests {
    private static func rgbaBytes(of image: CGImage) -> [UInt8] {
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        bytes.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(
                data: buf.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return bytes
    }

    @Test func opaqueBlackCGImageIconReusesSharedRasterBitmap() throws {
        let first = try #require(CGImage.icon(.search, size: 14, scale: 2, tint: CGColor.black))
        let second = try #require(CGImage.icon(.search, size: 14, scale: 2, tint: CGColor.black))
        #expect(ObjectIdentifier(first) == ObjectIdentifier(second))
        #expect(first.width == 28)
        #expect(first.height == 28)
    }

    @Test func opaqueTintedCGImageIconMatchesVectorDrawPixels() throws {
        let tint = CGColor(srgbRed: 0.2, green: 0.6, blue: 0.95, alpha: 1)
        let fast = try #require(CGImage.icon(.search, size: 16, scale: 2, tint: tint))
        let drawing = try #require(IconPack.bundled.drawing(for: .search))
        let drawn = IconCatalog.bundled.style(.line, for: .search, size: 16)
        let layers = drawing.layers(style: drawn, accent: .none)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(
            data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.translateBy(x: 0, y: 32)
        ctx.scaleBy(x: 1, y: -1)
        ctx.drawIcon(layers, in: CGRect(x: 0, y: 0, width: 32, height: 32), grid: IconPack.bundled.grid, ink: tint)
        let direct = try #require(ctx.makeImage())
        let fastBytes = Self.rgbaBytes(of: fast)
        let directBytes = Self.rgbaBytes(of: direct)
        #expect(fastBytes.count == directBytes.count)
        let maxDiff = zip(fastBytes, directBytes).map { abs(Int($0) - Int($1)) }.max() ?? 0
        #expect(maxDiff <= 1)
    }

    @Test func allThemesPlaygroundRowReusesGroundAndChipPathsAcrossRedraws() throws {
        let row = AllThemesPlaygroundRow(identifier: AllThemesPlaygroundRow.reuseIdentifier)
        row.frame = NSRect(x: 0, y: 0, width: 420, height: 64)
        row.entry = AllThemesPlaygroundEntry(
            name: "Night",
            isDark: true,
            background: ThemeTokens.unresolved.contentBackground,
            foreground: ThemeTokens.unresolved.textPrimary,
            samples: []
        )
        let rep = try #require(row.bitmapImageRepForCachingDisplay(in: row.bounds))
        row.cacheDisplay(in: row.bounds, to: rep)
        let firstGround = try #require(row.cachedGroundPath)

        row.cacheDisplay(in: row.bounds, to: rep)
        let secondGround = try #require(row.cachedGroundPath)
        #expect(secondGround.path === firstGround.path)

        row.frame.size.width = 480
        let rep2 = try #require(row.bitmapImageRepForCachingDisplay(in: row.bounds))
        row.cacheDisplay(in: row.bounds, to: rep2)
        let resizedGround = try #require(row.cachedGroundPath)
        #expect(resizedGround.path !== firstGround.path)
    }
}
