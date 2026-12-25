import AppKit
import CmuxNextIcons

/// Zero-allocation sRGB color key for tab icon caches (avoids per-lookup String interpolation and `dtoa`).
nonisolated struct TabTintKey: Hashable, Sendable {
    var r: UInt
    var g: UInt
    var b: UInt
    var a: UInt

    @MainActor static func resolve(_ tint: NSColor) -> (color: NSColor, key: TabTintKey) {
        let resolved = (tint.type == .componentBased && tint.colorSpace == .sRGB)
            ? tint
            : (tint.usingColorSpace(.sRGB) ?? tint)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if resolved.type == .componentBased {
            resolved.getRed(&r, green: &g, blue: &b, alpha: &a)
        }
        return (resolved, TabTintKey(r: r.bitPattern, g: g.bitPattern, b: b.bitPattern, a: a.bitPattern))
    }
}

/// Icons from the cmux icon pack drawn in the tab's tint, filling the icon
/// box, cached per name, tint, size, and scale.
final class TabPackIconCache {
    private struct Key: Hashable {
        var name: IconName
        var tint: TabTintKey
        var size: UInt
        var scale: UInt
    }

    static let shared = TabPackIconCache()
    private var cache: [Key: CGImage] = [:]

    func image(name: IconName, tint: NSColor, size: CGFloat, scale: CGFloat) -> CGImage? {
        let (resolved, tintKey) = TabTintKey.resolve(tint)
        let key = Key(name: name, tint: tintKey, size: size.bitPattern, scale: scale.bitPattern)
        if let cached = cache[key] { return cached }
        guard let image = CGImage.icon(name, size: size, scale: scale, tint: resolved.cgColor) else { return nil }
        if cache.count > 256 { cache.removeAll(keepingCapacity: true) }
        cache[key] = image
        return image
    }
}
