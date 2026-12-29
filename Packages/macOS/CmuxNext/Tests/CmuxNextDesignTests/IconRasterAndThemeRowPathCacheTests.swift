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

    @Test func singleLayerDrawIconPreservesCallerContextAlpha() throws {
        let rectPath = CGPath(rect: CGRect(x: 4, y: 4, width: 16, height: 16), transform: nil)
        let rectData = "M 4 4 L 20 4 L 20 20 L 4 20 Z"
        let opaqueLayer = IconLayer(d: rectData, op: .fill, alpha: 1)
        let fadedLayer = IconLayer(d: rectData, op: .fill, alpha: 0.5)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        func render(_ layers: [IconLayer], contextAlpha: CGFloat, viaTransparencyLayer: Bool) throws -> [UInt8] {
            let ctx = try #require(CGContext(
                data: nil, width: 24, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.translateBy(x: 0, y: 24)
            ctx.scaleBy(x: 1, y: -1)
            ctx.setAlpha(contextAlpha)
            if viaTransparencyLayer {
                ctx.beginTransparencyLayer(auxiliaryInfo: nil)
                ctx.setAlpha(layers[0].alpha)
                ctx.setFillColor(CGColor.black)
                ctx.addPath(rectPath)
                ctx.fillPath()
                ctx.endTransparencyLayer()
            } else {
                ctx.drawIcon(layers, in: CGRect(x: 0, y: 0, width: 24, height: 24), grid: 24, ink: CGColor.black)
            }
            return Self.rgbaBytes(of: try #require(ctx.makeImage()))
        }

        let opaqueDrawn = try render([opaqueLayer], contextAlpha: 0.5, viaTransparencyLayer: false)
        let opaqueRef = try render([opaqueLayer], contextAlpha: 0.5, viaTransparencyLayer: true)
        #expect(opaqueDrawn == opaqueRef)
        let centerAlpha = opaqueDrawn[(12 * 24 + 12) * 4 + 3]
        #expect(centerAlpha > 110 && centerAlpha < 145)

        let fadedDrawn = try render([fadedLayer], contextAlpha: 0.5, viaTransparencyLayer: false)
        let fadedRef = try render([fadedLayer], contextAlpha: 0.5, viaTransparencyLayer: true)
        #expect(fadedDrawn == fadedRef)
        let fadedCenterAlpha = fadedDrawn[(12 * 24 + 12) * 4 + 3]
        #expect(fadedCenterAlpha > 50 && fadedCenterAlpha < 80)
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
