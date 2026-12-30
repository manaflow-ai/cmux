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

    public init() {}

    public func icon(_ emoji: String) -> TabIcon {
        let scale = WindowlessScale.current ?? 2
        let key = CacheKey(emoji: emoji, scale: scale)
        if let image = cache[key] { return .image(image) }
        guard let image = Self.render(emoji, scale: scale) else { return .none }
        if cache.count >= 64 { cache.removeAll(keepingCapacity: true) }
        cache[key] = image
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
