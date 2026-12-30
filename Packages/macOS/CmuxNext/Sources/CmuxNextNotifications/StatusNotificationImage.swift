public import AppKit
public import CmuxNextDesign

/// The badge image a status notification attaches: the status glyph the
/// sidebar draws for the reason, on the theme's surface, as a PNG file
/// `UNNotificationAttachment` can take (the center moves the file, so each
/// banner gets its own copy).
@MainActor
public struct StatusNotificationImage {
    public init() {}
    public static let side: CGFloat = 64
    private nonisolated static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)

    struct CacheKey: Hashable {
        let cacheKey: String
        let iconSet: StatusIconSet
        let surfaceBackground: ThemeRGB
    }

    struct Cache {
        let maxEntries: Int
        private var entries: [CacheKey: Data] = [:]
        private var order: [CacheKey] = []
        private var orderHead = 0

        init(maxEntries: Int = StatusNotificationImage.maxCacheEntries) {
            self.maxEntries = max(1, maxEntries)
        }

        var count: Int { entries.count }

        func value(for key: CacheKey) -> Data? { entries[key] }

        mutating func insert(_ data: Data, for key: CacheKey) {
            if entries[key] != nil {
                entries[key] = data
                return
            }
            while entries.count >= maxEntries, orderHead < order.count {
                let evicted = order[orderHead]
                orderHead += 1
                entries.removeValue(forKey: evicted)
            }
            if orderHead >= 32, orderHead * 2 >= order.count {
                order.removeFirst(orderHead)
                orderHead = 0
            }
            entries[key] = data
            order.append(key)
        }
    }

    private static let maxCacheEntries = 64
    /// PNG data per reason, icon set and theme.
    private static var cache = Cache()

    /// The badge PNG for `state`/`kind` in the chosen status icon set
    /// (`StatusIconSet`), cached per `cacheKey`, set and theme.
    public static func data(key cacheKey: String, state: StatusIndicatorState, kind: StatusBlockedKind?) -> Data? {
        let set = StatusIndicatorAppearance.shared.config.iconSet
        let key = CacheKey(cacheKey: cacheKey, iconSet: set, surfaceBackground: ThemeScope.app.tokens.surfaceBackground)
        if let cached = cache.value(for: key) { return cached }
        guard let drawn = png(state: state, kind: kind, set: set) else { return nil }
        cache.insert(drawn, for: key)
        return drawn
    }

    /// The badge for `state`/`kind` drawn with `set`'s mark by `StatusIconSet.image`,
    /// the drawing the sidebar uses.
    public static func png(state: StatusIndicatorState, kind: StatusBlockedKind?, set: StatusIconSet) -> Data? {
        let tokens = ThemeScope.app.tokens
        let scale: CGFloat = 2
        let pixels = Int(side * scale)
        guard let space = Self.srgbSpace,
              let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        let tile = CGRect(x: 0, y: 0, width: side, height: side)
        context.addPath(CGPath(roundedRect: tile, cornerWidth: side * 0.22, cornerHeight: side * 0.22, transform: nil))
        context.setFillColor(tokens.surfaceBackground.withAlpha(1).nsColor.cgColor)
        context.fillPath()
        let glyph = side * 0.5
        let mark = ThemeScope.app.perform {
            set.image(state: state, kind: kind, pointSize: glyph, scale: scale, appearance: ThemeScope.app.appearance)
        }
        if let mark = mark?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            context.draw(mark, in: CGRect(x: (side - glyph) / 2, y: (side - glyph) / 2, width: glyph, height: glyph))
        }
        guard let image = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }
}
