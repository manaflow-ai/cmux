import AppKit

/// Decoded images for `Image(src)`: a file inside the app bundle (never the network), keyed by
/// absolute path and validated to stay inside the bundle directory, or a small inline
/// `data:image/png;base64,` or `data:image/jpeg;base64,` URL (at most ``maxDataURLBytes``), such as the
/// artwork `media.get` answers. A data URL reads nothing outside the app's own message, so it
/// reaches no file and no network; any other scheme draws nothing.
@MainActor
final class AppBundleImageCache {
    static let shared = AppBundleImageCache()
    /// Largest inline image URL decoded; a bigger one draws nothing.
    static let maxDataURLBytes = 256 * 1024 + 32
    private static let dataPrefixes = ["data:image/png;base64,", "data:image/jpeg;base64,"]
    private let maxImages: Int
    private let maxInline: Int
    private var images: [String: NSImage] = [:]
    private var imageOrder: [String] = []
    private var inline: [String: NSImage] = [:]
    private var inlineOrder: [String] = []
    private(set) var imageDecodeCount = 0
    private(set) var inlineDecodeCount = 0
    var imageCount: Int { images.count }
    var inlineCount: Int { inline.count }

    init(maxImages: Int = 64, maxInline: Int = 8) {
        self.maxImages = max(1, maxImages)
        self.maxInline = max(1, maxInline)
    }

    func image(path: String?, in directory: URL?) -> NSImage? {
        if let path, path.hasPrefix("data:") { return inlineImage(path) }
        guard let path, let directory, !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return nil }
        let url = directory.appending(path: path).standardizedFileURL
        guard url.path.hasPrefix(directory.standardizedFileURL.path) else { return nil }
        if let cached = images[url.path] { return cached }
        imageDecodeCount += 1
        guard let image = NSImage(contentsOf: url) else { return nil }
        if imageOrder.count >= maxImages {
            let evicted = imageOrder.removeFirst()
            images.removeValue(forKey: evicted)
        }
        imageOrder.append(url.path)
        images[url.path] = image
        return image
    }

    /// A PNG or JPEG data URL decoded, cached by the URL (a few entries: a player's track changes).
    private func inlineImage(_ url: String) -> NSImage? {
        guard url.utf8.count <= Self.maxDataURLBytes,
              let prefix = Self.dataPrefixes.first(where: { url.hasPrefix($0) }) else { return nil }
        if let cached = inline[url] { return cached }
        inlineDecodeCount += 1
        guard let data = Data(base64Encoded: String(url.dropFirst(prefix.count))), let image = NSImage(data: data),
              image.isValid else { return nil }
        if inlineOrder.count >= maxInline {
            let evicted = inlineOrder.removeFirst()
            inline.removeValue(forKey: evicted)
        }
        inlineOrder.append(url)
        inline[url] = image
        return image
    }
}
