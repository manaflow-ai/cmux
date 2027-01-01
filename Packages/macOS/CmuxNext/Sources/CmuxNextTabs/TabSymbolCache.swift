import AppKit

/// Tinted SF Symbol images and layer contents, cached per name, tint, weight, and scale.
final class TabSymbolCache {
    private nonisolated static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    static let shared = TabSymbolCache()

    private struct ImageKey: Hashable {
        let name: String
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat
        let pointSize: CGFloat
        let size: CGFloat
        let scale: CGFloat
    }

    private struct LayerKey: Hashable {
        let name: String
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat
        let pointSize: CGFloat
        let weight: CGFloat
        let scale: CGFloat
    }

    private static let limit = 256
    private var cache: [ImageKey: CGImage] = [:]
    private var cacheOrder: [ImageKey] = []
    private var cacheHead = 0
    private var layerCache: [LayerKey: Any] = [:]
    private var layerOrder: [LayerKey] = []
    private var layerHead = 0

    func image(named name: String, tint: NSColor, pointSize: CGFloat, size: CGFloat, scale: CGFloat) -> CGImage? {
        let resolved = tint.usingColorSpace(.sRGB) ?? tint
        let key = ImageKey(
            name: name,
            red: resolved.redComponent,
            green: resolved.greenComponent,
            blue: resolved.blueComponent,
            alpha: resolved.alphaComponent,
            pointSize: pointSize,
            size: size,
            scale: scale
        )
        if let cached = cache[key] { return cached }
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [resolved]))
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else {
            return nil
        }
        let pixels = Int((size * scale).rounded())
        guard let context = CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
            space: Self.srgbSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.scaleBy(x: scale, y: scale)
        let graphics = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        let symbolSize = symbol.size
        let ratio = min(size / symbolSize.width, size / symbolSize.height, 1)
        let drawSize = CGSize(width: symbolSize.width * ratio, height: symbolSize.height * ratio)
        symbol.draw(in: CGRect(x: (size - drawSize.width) / 2, y: (size - drawSize.height) / 2, width: drawSize.width, height: drawSize.height))
        NSGraphicsContext.restoreGraphicsState()
        guard let image = context.makeImage() else { return nil }
        while cache.count >= Self.limit, cacheHead < cacheOrder.count {
            cache.removeValue(forKey: cacheOrder[cacheHead])
            cacheHead += 1
        }
        if cacheHead >= Self.limit {
            cacheOrder.removeFirst(cacheHead)
            cacheHead = 0
        }
        cache[key] = image
        cacheOrder.append(key)
        return image
    }

    /// Cached `CALayer.contents` for a tinted SF Symbol (`layerContents(forContentsScale:)`),
    /// avoiding CoreUI catalog lookups on every tab presence or `updateLayer()` pass.
    func layerContents(
        named name: String,
        tint: NSColor,
        pointSize: CGFloat,
        weight: NSFont.Weight,
        scale: CGFloat
    ) -> Any? {
        let resolved = tint.usingColorSpace(.sRGB) ?? tint
        let key = LayerKey(
            name: name,
            red: resolved.redComponent,
            green: resolved.greenComponent,
            blue: resolved.blueComponent,
            alpha: resolved.alphaComponent,
            pointSize: pointSize,
            weight: weight.rawValue,
            scale: scale
        )
        if let cached = layerCache[key] { return cached }
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
            .applying(NSImage.SymbolConfiguration(paletteColors: [resolved]))
        guard let contents = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)?
            .layerContents(forContentsScale: scale) else {
            return nil
        }
        while layerCache.count >= Self.limit, layerHead < layerOrder.count {
            layerCache.removeValue(forKey: layerOrder[layerHead])
            layerHead += 1
        }
        if layerHead >= Self.limit {
            layerOrder.removeFirst(layerHead)
            layerHead = 0
        }
        layerCache[key] = contents
        layerOrder.append(key)
        return contents
    }
}
