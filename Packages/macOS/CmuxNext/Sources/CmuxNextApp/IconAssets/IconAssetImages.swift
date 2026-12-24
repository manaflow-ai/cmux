import AppKit
import CmuxNextBrowserCore
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextIcons
import CmuxNextSidebar
import CmuxNextTabs
import Foundation
import ImageIO
import Observation

/// Stored icon assets (`image:` / `svg:sha256-<hex>`) as images to draw. Each asset is read from
/// its owner once (`get-blob`), decoded off the main actor and kept in a bounded LRU cache; a reader
/// observing ``image(_:owner:)`` redraws when that icon arrives. Content addressed, so one decoded
/// image serves every owner that names it.
@MainActor @Observable
final class IconAssetImages {
    static let shared = IconAssetImages()
    nonisolated static let defaultCapacity = 256
    nonisolated static let side: CGFloat = 32, scale: CGFloat = 2

    /// Per-icon change counter: storing an icon wakes only readers of that icon (matching `TabFaviconStore`).
    @ObservationIgnored private let changes = ObservedMap<String, UInt64>()
    @ObservationIgnored var images: LRUCache<String, SidebarFavicon>
    /// Reads currently in flight (removed when each Task ends so active fetches are never forgotten).
    @ObservationIgnored var inFlight: Set<String> = []
    /// Refused or undecodable assets (bounded LRU so long sessions never grow unboundedly).
    @ObservationIgnored var failed: LRUCache<String, Bool>
    /// The tab strip's wrapper of each image, kept: a strip compares tab images by identity.
    @ObservationIgnored var tabImages: LRUCache<String, TabImage>

    init(capacity: Int = defaultCapacity) {
        let cap = max(1, capacity)
        images = LRUCache(capacity: cap); failed = LRUCache(capacity: cap); tabImages = LRUCache(capacity: cap)
    }

    /// The image of asset icon `icon` (nil for an emoji or symbol, or until it is read).
    func image(_ icon: String, owner: DaemonService?) -> SidebarFavicon? {
        guard let value = IconValue(wire: icon), Self.isAsset(value) else { return nil }
        _ = changes[icon]
        if let image = images.value(for: icon) { return image }
        guard !inFlight.contains(icon), failed.value(for: icon) == nil, let owner,
              owner.supports(DaemonCapability.iconAssets.rawValue), let connection = owner.connection else { return nil }
        inFlight.insert(icon)
        Task { [weak self] in
            defer { self?.inFlight.remove(icon) }
            let blob: (data: Data, mediaType: String)
            do { blob = try await IconAssetClient(connection).get(icon) } catch {
                if case DaemonError.command? = error as? DaemonError { self?.failed.set(true, for: icon) }
                return
            }
            guard let image = await Self.decoded(blob.data, mediaType: blob.mediaType) else { self?.failed.set(true, for: icon); return }
            self?.store(image, for: icon)
        }
        return nil
    }

    func store(_ image: SidebarFavicon, for icon: String) {
        images.set(image, for: icon); failed.removeValue(forKey: icon)
        changes[icon] = (changes[icon] ?? 0) &+ 1
        if changes.storedKeyCount > 2 * images.capacity {
            changes.discard { [images, inFlight, failed] in images.peek($0) != nil || inFlight.contains($0) || failed.peek($0) != nil }
        }
    }

    func sidebarIcon(owner: DaemonService) -> (String) -> SidebarFavicon? { { [weak owner] in self.image($0, owner: owner) } }
    func tabIcon(owner: DaemonService) -> (String) -> TabImage? { { [weak owner] in self.tabImage(for: $0, owner: owner) } }

    func tabImage(for icon: String, owner: DaemonService?) -> TabImage? {
        guard let image = image(icon, owner: owner) else { return nil }
        if let cached = tabImages.value(for: icon), cached.cgImage === image.image { return cached }
        let tabImage = TabImage(image.image); tabImages.set(tabImage, for: icon); return tabImage
    }

    func menuImage(_ icon: String?, owner: DaemonService?, side: CGFloat) -> NSImage? {
        guard let icon, let image = image(icon, owner: owner) else { return nil }
        return NSImage(cgImage: image.image, size: NSSize(width: side, height: side))
    }

    private static func isAsset(_ value: IconValue) -> Bool {
        switch value { case .image, .svg: true case .emoji, .symbol: false }
    }

    @concurrent nonisolated static func decoded(_ data: Data, mediaType: String) async -> SidebarFavicon? {
        decode(data, mediaType: mediaType).map(SidebarFavicon.init)
    }

    /// One stored asset as an image of at most ``side`` points at ``scale``.
    nonisolated static func decode(_ data: Data, mediaType: String) -> CGImage? {
        let pixels = Int(side * scale)
        if mediaType == "image/svg+xml" {
            guard IconAssetDecode.isSVGText(data), let svg = NSImage(data: data),
                  svg.size.width > 0, svg.size.height > 0 else { return nil }
            return draw(pixels: pixels, size: svg.size) { svg.draw(in: $0, from: .zero, operation: .sourceOver, fraction: 1) }
        }
        guard let type = IconAssetDecode.storedTypes[mediaType] else { return nil }
        return IconAssetDecode.thumbnail(data, types: [type], maxPixelSize: pixels)
    }

    private nonisolated static func draw(pixels: Int, size: CGSize, _ body: (CGRect) -> Void) -> CGImage? {
        guard let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let fit = min(CGFloat(pixels) / size.width, CGFloat(pixels) / size.height)
        let drawn = CGSize(width: size.width * fit, height: size.height * fit)
        let rect = CGRect(x: (CGFloat(pixels) - drawn.width) / 2, y: (CGFloat(pixels) - drawn.height) / 2,
                          width: drawn.width, height: drawn.height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        body(rect)
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }
}
