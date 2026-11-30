import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextPages
import CmuxNextSettingsWindow
import Foundation
import ImageIO

/// The Settings page's wallpaper thumbnails (R82 commit 4): `cmux-page://cmux.settings/backdrop/<id>`
/// answers a small PNG of that choice. Only ids in the bounded catalog, and the person's own
/// images in the backgrounds folder, are served, so the page cannot read arbitrary files through it.
/// `icon/<ref>` answers a stored icon's PNG through `iconPNG` (``SettingsIconAssets``).
@MainActor
final class SettingsBackdropThumbnails: PageDynamicResourceSource {
    static let prefix = "backdrop"
    private var allowed: Set<String>
    /// The catalog now, for a choice that arrived after the page opened (a newly downloaded aerial).
    private let currentChoices: (@MainActor () -> [BackdropSelection])?
    private let userImages: BackdropUserImages?
    private let museum: MuseumArtSession?
    private let iconPNG: ((String) async -> Data?)?
    private var cache: [String: Data] = [:]

    init(choices: [BackdropSelection], currentChoices: (@MainActor () -> [BackdropSelection])? = nil,
         userImages: BackdropUserImages?, museum: MuseumArtSession? = nil, iconPNG: ((String) async -> Data?)? = nil) {
        allowed = Set(choices.map(\.id))
        self.currentChoices = currentChoices
        self.userImages = userImages
        self.museum = museum
        self.iconPNG = iconPNG
    }

    func resource(for request: PageResourceRequest) async -> PageResource? {
        // Browse more art: a result's thumbnail, only for a key the latest searches returned.
        if request.prefix == MuseumArtSession.thumbnailPrefix, request.path.count == 1,
           let key = request.path[0].removingPercentEncoding, let data = await museum?.thumbnail(key: key) {
            // Commons thumbnails of PNG files are PNGs; everything else answers JPEG.
            return PageResource(data: data, mimeType: data.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "image/png" : "image/jpeg")
        }
        if request.prefix == SettingsIconAssets.prefix, request.path.count == 1, let icon = request.path[0].removingPercentEncoding {
            // Content addressed: one PNG serves every later request for the ref.
            let key = SettingsIconAssets.prefix + "/" + icon
            if let data = cache[key] { return PageResource(data: data, mimeType: "image/png") }
            guard let data = await iconPNG?(icon) else { return nil }
            cache[key] = data
            return PageResource(data: data, mimeType: "image/png")
        }
        // Settings > Menus: a row's SF Symbol (MenuSymbolImages); the category sidebar's, bold.
        if let weight = MenuSymbolImages.weight(prefix: request.prefix), request.path.count == 1, let name = request.path[0].removingPercentEncoding {
            let key = request.prefix + "/" + name
            if let data = cache[key] { return PageResource(data: data, mimeType: "image/png") }
            guard let data = await MenuSymbolImages().png(name, weight: weight) else { return nil }
            cache[key] = data
            return PageResource(data: data, mimeType: "image/png")
        }
        guard request.prefix == Self.prefix, request.path.count == 1,
              let id = request.path[0].removingPercentEncoding, let selection = BackdropSelection(id: id),
              allowed.contains(id) || refreshedAllowed(id) || userImages?.contains(selection) == true else { return nil }
        if case .live(let slug) = selection, let wallpaper = LiveWallpaper.named(slug) {
            let data = await BackdropImageStore.shared.livePrograms.stillPNG(wallpaper, width: 240, height: 135, tokens: ThemeScope.app.tokens)
            return data.map { PageResource(data: $0, mimeType: "image/png") }
        }
        if let data = cache[id] { return PageResource(data: data, mimeType: "image/png") }
        // Art reads its bundled thumbnail, so works that are not downloaded yet still show. A file
        // (a photo can be tens of megabytes) decodes off the main actor; the desktop picture,
        // which only the main actor can resolve, draws here.
        let data: Data?
        if let url = selection.thumbnailURL {
            // A side-framed work's tile shows what the window shows: its painting, filled.
            let work = if case .art(let art) = selection { art.workRect } else { BackdropWorkFill.whole }
            data = await Task.detached { Self.thumbnail(at: url, work: work) }.value
        } else {
            data = await selection.image().flatMap(Self.thumbnail)?.pngDataOffMain()
        }
        guard let data else { return nil }
        cache[id] = data
        return PageResource(data: data, mimeType: "image/png")
    }

    /// Re-reads the catalog for an id it did not have when the page opened.
    private func refreshedAllowed(_ id: String) -> Bool {
        guard let currentChoices else { return false }
        allowed = Set(currentChoices().map(\.id))
        return allowed.contains(id)
    }

    /// A PNG at most 240 pixels wide of the image file at `url`, decoded by ImageIO at that size;
    /// a video's first frame. Of a side-framed `work`, the part a view of the image's own shape
    /// shows when the work is aspect-filled over it, as the window shows it (``BackdropWorkFill``).
    nonisolated static func thumbnail(at url: URL, work: CGRect) -> Data? {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: 240] as CFDictionary
        guard let image = AppleWallpapers.isVideo(url.path) ? BackdropImageStore.poster(url, maxPixelSize: 240)
            : CGImageSourceCreateWithURL(BackdropShaderRenderer.prepared(url) as CFURL, nil).flatMap({ CGImageSourceCreateThumbnailAtIndex($0, 0, options) }) else { return nil }
        let size = CGSize(width: image.width, height: image.height)
        let part = BackdropWorkFill.shown(work: work, image: size, view: size)
        let pixels = CGRect(x: part.minX * size.width, y: part.minY * size.height, width: part.width * size.width, height: part.height * size.height)
        return (work == BackdropWorkFill.whole ? image : image.cropping(to: pixels.integral) ?? image).pngData()
    }

    /// A 240-point-wide image, encoded as PNG off the main actor by the caller (the grid shows tiles about 112 points wide on a 2x display).
    static func thumbnail(_ image: NSImage) -> CGImage? {
        let width: CGFloat = 240
        let size = image.size.width > 0 ? NSSize(width: width, height: (width * image.size.height / image.size.width).rounded()) : NSSize(width: width, height: 135)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage
    }
}
