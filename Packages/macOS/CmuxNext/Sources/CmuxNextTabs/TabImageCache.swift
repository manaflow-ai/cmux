public import CoreGraphics

/// One ``TabImage`` per tab key for a page whose tabs draw their own picture (an any-content pane's helper app): the
/// strip compares tab images by identity, so the same `CGImage` keeps the same wrapper and redraws nothing.
@MainActor
public final class TabImageCache {
    private var images: [String: TabImage] = [:]

    public init() {}

    /// Tab `key`'s image for `image` (nil: none, and the cached one goes): the cached wrapper while it holds `image`.
    public func image(_ key: String, _ image: CGImage?) -> TabImage? {
        guard let image else { images.removeValue(forKey: key); return nil }
        if let cached = images[key], cached.cgImage === image { return cached }
        let wrapped = TabImage(image)
        images[key] = wrapped
        return wrapped
    }

    /// Tab `key` closed.
    public func remove(_ key: String) { images.removeValue(forKey: key) }
}
