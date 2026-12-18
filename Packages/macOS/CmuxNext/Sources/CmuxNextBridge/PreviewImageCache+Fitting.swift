public import CoreGraphics

/// Page pictures for hover cards and drag images (R131): a page snapshot is the page's full size; it is scaled to the
/// card's pixel size off the main thread, so the card's layer never decodes and scales a full page in a frame.
extension PreviewImageCache {
    /// The size a page thumbnail is kept at (covers widened hover cards, workspace split tiles, and drag ghosts at 2x Retina).
    public nonisolated static let pagePixelSize = CGSize(width: 960, height: 960)

    /// Target pixel size for aspect-fill (`cover`) rendering into `targetPixelSize` without ever upscaling,
    /// capped for extreme aspect ratios so memory stays bounded. Returns nil when `imageSize` needs no downscale.
    public nonisolated static func coverPixelSize(for imageSize: CGSize, targetPixelSize: CGSize) -> CGSize? {
        guard imageSize.width > 0, imageSize.height > 0,
              targetPixelSize.width > 0, targetPixelSize.height > 0 else { return nil }
        let coverScale = max(targetPixelSize.width / imageSize.width, targetPixelSize.height / imageSize.height)
        let capSide = max(max(targetPixelSize.width, targetPixelSize.height) * 2, pagePixelSize.width)
        let capScale = capSide / max(imageSize.width, imageSize.height)
        let scale = min(coverScale, capScale, 1)
        guard scale < 1 else { return nil }
        return CGSize(width: max(1, (imageSize.width * scale).rounded()),
                      height: max(1, (imageSize.height * scale).rounded()))
    }

    /// True when `image` already has enough physical pixels on both axes to cover `targetPixelSize` without upscaling.
    public nonisolated static func covers(_ image: CGImage, targetPixelSize: CGSize) -> Bool {
        CGFloat(image.width) >= targetPixelSize.width.rounded(.down)
            && CGFloat(image.height) >= targetPixelSize.height.rounded(.down)
    }

    /// `image` scaled to fit `maxPixelSize` (never up), on a background task.
    public static func fit(_ image: CGImage, _ maxPixelSize: CGSize) async -> CGImage {
        if image.width <= Int(maxPixelSize.width), image.height <= Int(maxPixelSize.height) { return image }
        return await Task.detached(priority: .userInitiated) { fitted(image, maxPixelSize) }.value
    }

    /// `image` scaled to cover `targetPixelSize` (never up), on a background task.
    public static func coverFit(_ image: CGImage, _ targetPixelSize: CGSize) async -> CGImage {
        guard coverPixelSize(for: CGSize(width: image.width, height: image.height), targetPixelSize: targetPixelSize) != nil else {
            return image
        }
        return await Task.detached(priority: .userInitiated) { coverFitted(image, targetPixelSize) }.value
    }

    /// `image` scaled to fit `maxPixelSize` and drawn into a bitmap on a background task: an image that decodes from
    /// compressed data is never decoded on the main thread by the view that shows it. Already-decoded raw bitmaps
    /// (`utType == nil`) that need no scaling return immediately with no copy.
    public static func decoded(_ image: CGImage, _ maxPixelSize: CGSize) async -> CGImage {
        let needsScale = image.width > Int(maxPixelSize.width) || image.height > Int(maxPixelSize.height)
        if !needsScale, image.utType == nil { return image }
        return await Task.detached(priority: .userInitiated) {
            let scaled = fitted(image, maxPixelSize)
            return scaled === image ? redrawn(image) : scaled  // a scaled image is already a bitmap of its own
        }.value
    }

    /// `image` scaled to cover `targetPixelSize` and decoded into a raw bitmap off the main thread when backed by
    /// compressed data. Already-decoded raw bitmaps (`utType == nil`) that need no scaling return immediately.
    public static func decodedCover(_ image: CGImage, _ targetPixelSize: CGSize) async -> CGImage {
        let needsScale = coverPixelSize(for: CGSize(width: image.width, height: image.height), targetPixelSize: targetPixelSize) != nil
        if !needsScale, image.utType == nil { return image }
        return await Task.detached(priority: .userInitiated) {
            let scaled = coverFitted(image, targetPixelSize)
            return scaled === image ? redrawn(image) : scaled
        }.value
    }

    /// `image` scaled to cover `targetPixelSize` (never up), here.
    public nonisolated static func coverFitted(_ image: CGImage, _ targetPixelSize: CGSize) -> CGImage {
        guard let size = coverPixelSize(for: CGSize(width: image.width, height: image.height), targetPixelSize: targetPixelSize) else {
            return image
        }
        return drawScaled(image, to: size)
    }

    /// `image` drawn once into a bitmap of its own size.
    private nonisolated static func redrawn(_ image: CGImage) -> CGImage {
        drawScaled(image, to: CGSize(width: image.width, height: image.height))
    }

    /// `image` scaled to fit `maxPixelSize` (never up), here.
    public nonisolated static func fitted(_ image: CGImage, _ maxPixelSize: CGSize) -> CGImage {
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let scale = min(maxPixelSize.width / max(width, 1), maxPixelSize.height / max(height, 1), 1)
        guard scale < 1 else { return image }
        let size = CGSize(width: max(1, (width * scale).rounded()), height: max(1, (height * scale).rounded()))
        return drawScaled(image, to: size)
    }

    /// Draws `image` into a high-quality bitmap of `size`, preserving opaque native BGRX format for opaque sources
    /// (avoiding alpha premultiplication, RGBA->BGRA upload swizzles, and `isOpaque` fallback probes).
    private nonisolated static func drawScaled(_ image: CGImage, to size: CGSize) -> CGImage {
        let opaque = [CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let bitmapInfo: UInt32 = opaque
            ? (CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            : CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: image.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: bitmapInfo) else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(origin: .zero, size: size))
        return context.makeImage() ?? image
    }
}
