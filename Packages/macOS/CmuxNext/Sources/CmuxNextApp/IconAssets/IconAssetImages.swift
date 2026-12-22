import AppKit
import CmuxNextBrowserCore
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
/// observing ``image(_:owner:)`` redraws when it arrives. An SVG is drawn as an isolated image, never
/// put into a page. Content addressed, so one decoded image serves every owner that names it.
@MainActor @Observable
final class IconAssetImages {
    static let shared = IconAssetImages()
    nonisolated static let defaultCapacity = 256
    nonisolated static let side: CGFloat = 32, scale: CGFloat = 2

    private var revision: UInt64 = 0
    @ObservationIgnored var images: LRUCache<String, SidebarFavicon>
    /// In-flight or non-drawable assets (bounded LRU; transport failures clear, decoded clears on store).
    @ObservationIgnored var requested: LRUCache<String, Bool>
    /// The tab strip's wrapper of each image, kept: a strip compares tab images by identity.
    @ObservationIgnored var tabImages: LRUCache<String, TabImage>

    init(capacity: Int = defaultCapacity) {
        let cap = max(1, capacity)
        images = LRUCache(capacity: cap); requested = LRUCache(capacity: cap); tabImages = LRUCache(capacity: cap)
    }

    /// The image of asset icon `icon` (nil for an emoji or symbol, or until it is read).
    func image(_ icon: String, owner: DaemonService?) -> SidebarFavicon? {
        _ = revision
        guard let value = IconValue(wire: icon), Self.isAsset(value) else { return nil }
        if let image = images.value(for: icon) { return image }
        guard requested.value(for: icon) == nil, let owner, owner.supports(DaemonCapability.iconAssets.rawValue),
              let connection = owner.connection else { return nil }
        requested.set(true, for: icon)
        Task { [weak self] in
            let blob: (data: Data, mediaType: String)
            do { blob = try await IconAssetClient(connection).get(icon) } catch {
                // The owner's answer (no such asset) stands; a failed transport is retried.
                if case DaemonError.command? = error as? DaemonError { return }
                self?.requested.removeValue(forKey: icon)
                return
            }
            guard let image = await Self.decoded(blob.data, mediaType: blob.mediaType) else { return }
            self?.store(image, for: icon)
        }
        return nil
    }

    func store(_ image: SidebarFavicon, for icon: String) {
        images.set(image, for: icon); requested.removeValue(forKey: icon); revision &+= 1
    }

    /// ``image(_:owner:)`` of `owner`'s assets as the sidebar mapping draws them.
    func sidebarIcon(owner: DaemonService) -> (String) -> SidebarFavicon? { { [weak owner] in self.image($0, owner: owner) } }

    /// ``image(_:owner:)`` of `owner`'s assets as the tab and screen strips draw them.
    func tabIcon(owner: DaemonService) -> (String) -> TabImage? { { [weak owner] in self.tabImage(for: $0, owner: owner) } }

    func tabImage(for icon: String, owner: DaemonService?) -> TabImage? {
        guard let image = image(icon, owner: owner) else { return nil }
        if let cached = tabImages.value(for: icon), cached.cgImage === image.image { return cached }
        let tabImage = TabImage(image.image); tabImages.set(tabImage, for: icon); return tabImage
    }

    /// ``image(_:owner:)`` of `owner`'s assets as an `NSImage` of `side` points (menus).
    func menuImage(_ icon: String?, owner: DaemonService?, side: CGFloat) -> NSImage? {
        guard let icon, let image = image(icon, owner: owner) else { return nil }
        return NSImage(cgImage: image.image, size: NSSize(width: side, height: side))
    }

    private static func isAsset(_ value: IconValue) -> Bool {
        switch value { case .image, .svg: true case .emoji, .symbol: false }
    }

    /// ``decode(_:mediaType:)`` off the main actor (`SidebarFavicon` carries the image back).
    @concurrent nonisolated static func decoded(_ data: Data, mediaType: String) async -> SidebarFavicon? {
        decode(data, mediaType: mediaType).map(SidebarFavicon.init)
    }

    /// One stored asset as an image of at most ``side`` points at ``scale``: an SVG (SVG text
    /// only) through `NSImage`, no page and no script, square with its aspect kept and centered;
    /// a raster only of the type its media type names, through ``IconAssetDecode``. A daemon on
    /// another computer is less trusted, so the bytes must be what the label says.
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
