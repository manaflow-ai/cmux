import CmuxNextDesign
import CoreGraphics

/// Pictures decoded and ready to be drawn in the turn they are asked for, under a ceiling of how many and of how many
/// bytes of pixels: the least recently used goes first.
///
/// A page's picture decoded is its pixels, four bytes each: a 1,600 by 1,000 point pane at 2x is 25.6 MB. A session
/// keeps a picture for every released chat (1,500 workspaces: thousands), so they stay files, and only the few a
/// person is likely to see next are held decoded here.
nonisolated struct DecodedPictures {
    /// The most pictures kept, and the most bytes of their pixels.
    nonisolated struct Limits: Sendable, Equatable {
        var count: Int
        var bytes: Int
    }

    let limits: Limits
    /// The bytes of the kept pictures' pixels.
    private(set) var bytes = 0
    private var images: [String: CGImage] = [:]
    /// Least recently used first.
    private var order: [String] = []

    init(limits: Limits) { self.limits = limits }

    var count: Int { images.count }

    /// The bytes of `image`'s pixels in memory.
    static func cost(_ image: CGImage) -> Int { image.bytesPerRow * image.height }

    /// Whether a picture of `image`'s size can be kept at all: one over the whole ceiling never is.
    func fits(_ image: CGImage) -> Bool { limits.count > 0 && Self.cost(image) <= limits.bytes }

    func contains(_ key: String) -> Bool { images[key] != nil }

    /// `key`'s picture, its place in the order unchanged.
    func peek(_ key: String) -> CGImage? { images[key] }

    /// `key`'s picture, now the most recently used.
    mutating func use(_ key: String) -> CGImage? {
        guard let image = images[key] else { return nil }
        order.removeAll { $0 == key }
        order.append(key)
        return image
    }

    /// Keeps `image` for `key`, and lets the least recently used go until the ceiling holds. False, and nothing is
    /// kept for `key`, when `image` alone is over the ceiling.
    @discardableResult
    mutating func insert(_ image: CGImage, for key: String) -> Bool {
        remove(key)
        guard fits(image) else { return false }
        images[key] = image
        order.append(key)
        bytes += Self.cost(image)
        while images.count > limits.count || bytes > limits.bytes, let oldest = order.first { remove(oldest) }
        return true
    }

    mutating func remove(_ key: String) {
        guard let image = images.removeValue(forKey: key) else { return }
        bytes -= Self.cost(image)
        order.removeAll { $0 == key }
    }

    /// `image` as a bitmap of its own. An image an encoded file backs (ImageIO's: it says what it was read from)
    /// decodes where it is first drawn, which for a layer's contents is the main thread; it is drawn here instead,
    /// once. A bitmap already is returned as it is. Any thread: not the main one for a page's worth of pixels.
    private nonisolated static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    static func bitmap(of image: CGImage) -> CGImage {
        guard image.utType != nil, image.width > 0, image.height > 0 else { return image }
        let alpha: CGImageAlphaInfo = image.keepsClearPixels ? .premultipliedLast : .noneSkipLast
        // In the picture's own colors when a bitmap can hold them: the live page that replaces it must not shift.
        let space = image.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil }
            ?? Self.sRGBColorSpace
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: alpha.rawValue) else { return image }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.clear(bounds) // the picture's clear pixels stay clear
        context.draw(image, in: bounds)
        return context.makeImage() ?? image
    }
}
