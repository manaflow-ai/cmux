import AppKit
import CmuxNextDesign

/// Draws an emoji screen icon into a `TabImage` at the tab icon size. The
/// cache keeps one image per emoji and backing scale; its owner (a screen bar)
/// keeps one instance.
@MainActor
public final class ScreenEmojiIcon {
    private nonisolated static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private struct CacheKey: Hashable {
        let emoji: String
        let scale: CGFloat
    }

    private var cache: [CacheKey: TabImage] = [:]
    private var order: [CacheKey] = []
    private var orderHead = 0
    private let maxEntries: Int
    private(set) var renderCount = 0

    public init() {
        self.maxEntries = 64
    }

    init(maxEntries: Int) {
        self.maxEntries = max(1, maxEntries)
    }

    var cachedCount: Int { cache.count }

    public func icon(_ emoji: String) -> TabIcon {
        let scale = WindowlessScale.current ?? 2
        let key = CacheKey(emoji: emoji, scale: scale)
        if let image = cache[key] { return .image(image) }
        guard let image = Self.render(emoji, scale: scale) else { return .none }
        renderCount += 1
        while cache.count >= maxEntries, orderHead < order.count {
            let evicted = order[orderHead]
            orderHead += 1
            cache.removeValue(forKey: evicted)
        }
        if orderHead >= 32, orderHead * 2 >= order.count {
            order.removeFirst(orderHead)
            orderHead = 0
        }
        cache[key] = image
        order.append(key)
        return .image(image)
    }

    private static func render(_ emoji: String, scale: CGFloat) -> TabImage? {
        let side = TabStripMetrics.standard.iconSize
        let pixels = Int((side * scale).rounded())
        guard pixels > 0, let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                                  space: Self.srgbSpace,
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let font = NSFont.systemFont(ofSize: side * 0.82)
        let text = NSAttributedString(string: emoji, attributes: [.font: font])
        let size = text.size()
        text.draw(at: CGPoint(x: (side - size.width) / 2, y: (side - size.height) / 2))
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage().map(TabImage.init)
    }
}
