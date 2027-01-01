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

    private let maxEntries: Int
    private var cache: [ImageKey: CGImage] = [:]
    private var imageOrder: [ImageKey] = []
    private var layerCache: [LayerKey: Any] = [:]
    private var layerOrder: [LayerKey] = []
    private(set) var imageMissCount = 0
    private(set) var layerMissCount = 0
    var imageCount: Int { cache.count }
    var layerCount: Int { layerCache.count }

    init(maxEntries: Int = 256) {
        self.maxEntries = max(1, maxEntries)
    }

    func image(named name: String, tint: NSColor, pointSize: CGFloat, size: CGFloat, scale: CGFloat) -> CGImage? {
        let resolved = tint.usingColorSpace(.sRGB)
        let key = resolved.map {
            ImageKey(
                name: name,
                red: $0.redComponent,
                green: $0.greenComponent,
                blue: $0.blueComponent,
                alpha: $0.alphaComponent,
                pointSize: pointSize,
                size: size,
                scale: scale
            )
        }
        if let key, let cached = cache[key] { return cached }
        imageMissCount += 1
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [resolved ?? tint]))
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
        if let key {
            if cache[key] == nil {
                if imageOrder.count >= maxEntries {
                    let evicted = imageOrder.removeFirst()
                    cache.removeValue(forKey: evicted)
                }
                imageOrder.append(key)
            }
            cache[key] = image
        }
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
        let resolved = tint.usingColorSpace(.sRGB)
        let key = resolved.map {
            LayerKey(
                name: name,
                red: $0.redComponent,
                green: $0.greenComponent,
                blue: $0.blueComponent,
                alpha: $0.alphaComponent,
                pointSize: pointSize,
                weight: weight.rawValue,
                scale: scale
            )
        }
        if let key, let cached = layerCache[key] { return cached }
        layerMissCount += 1
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
            .applying(NSImage.SymbolConfiguration(paletteColors: [resolved ?? tint]))
        guard let contents = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)?
            .layerContents(forContentsScale: scale) else {
            return nil
        }
        if let key {
            if layerCache[key] == nil {
                if layerOrder.count >= maxEntries {
                    let evicted = layerOrder.removeFirst()
                    layerCache.removeValue(forKey: evicted)
                }
                layerOrder.append(key)
            }
            layerCache[key] = contents
        }
        return contents
    }
}
