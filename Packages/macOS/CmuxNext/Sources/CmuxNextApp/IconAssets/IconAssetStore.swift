import CmuxEgress; import CmuxNextDaemon; import CmuxNextIcons; import CoreGraphics; import Foundation; import ImageIO; import UniformTypeIdentifiers

/// Where an icon picker session stores an Image or SVG asset: the picked object's owner, its
/// daemon's blob store (`icon-assets-v1`). The daemon sanitizes and validates an SVG again and
/// returns the icon value (`image:` / `svg:sha256-<hex>`) the object's icon field then takes.
struct IconAssetStore {
    let put: @MainActor (_ mediaType: String, _ data: Data) async throws -> String

    /// The store of `daemon`, or nil when it has no blob store (an older or remote daemon): the
    /// picker then keeps its Image and SVG tabs off.
    @MainActor static func owner(_ daemon: DaemonService?) -> IconAssetStore? {
        guard let daemon, daemon.supports(DaemonCapability.iconAssets.rawValue) else { return nil }
        return IconAssetStore { [weak daemon] mediaType, data in
            guard let connection = daemon?.connection else { throw DaemonError.notConnected }
            return try await IconAssetClient(connection).put(mediaType: mediaType, data: data).icon
        }
    }
}

/// The asset kinds of the picker page (`AssetKind` in webviews/src/icon-picker/AssetTab.tsx):
/// what bytes each takes and how a downloaded file becomes one.
nonisolated enum IconAssetKind: String {
    case image, svg

    /// Longest side of a stored raster icon, as the page scales them (`MAX_IMAGE_SIDE`).
    static let maxImageSide = 256
    /// Largest image download read, before scaling (`MAX_IMAGE_INPUT_BYTES`).
    static let maxImageDownloadBytes = 20 * 1024 * 1024
    /// The owners' limits: an SVG icon (`MAX_SVG_ICON_BYTES`) and a stored raster (`MAX_RASTER_BYTES`).
    static let maxSVGBytes = 64 * 1024
    static let maxRasterBytes = 256 * 1024

    /// Largest download of this kind: an SVG over the owner's limit is refused before it is read.
    var maxDownloadBytes: Int { self == .svg ? Self.maxSVGBytes : Self.maxImageDownloadBytes }

    /// The media type of `data` as this kind, or nil when the bytes are not one: an SVG is text
    /// starting with `<` (the owner checks the rest); an image is PNG, JPEG or WebP by its signature.
    func mediaType(of data: Data) -> String? {
        switch self {
        case .svg:
            return IconAssetDecode.isSVGText(data) ? "image/svg+xml" : nil
        case .image:
            return data.withUnsafeBytes { r -> String? in
                let n = r.count
                if n >= 8, r[0] == 0x89, r[1] == 0x50, r[2] == 0x4E, r[3] == 0x47, r[4] == 0x0D, r[5] == 0x0A, r[6] == 0x1A, r[7] == 0x0A { return "image/png" }
                if n >= 3, r[0] == 0xFF, r[1] == 0xD8, r[2] == 0xFF { return "image/jpeg" }
                if n >= 12, r[0] == 0x52, r[1] == 0x49, r[2] == 0x46, r[3] == 0x46, r[8] == 0x57, r[9] == 0x45, r[10] == 0x42, r[11] == 0x50 { return "image/webp" }
                return nil
            }
        }
    }

    /// A downloaded file as this kind: an SVG as is; an image of a type the page accepts, scaled
    /// down to ``maxImageSide`` as PNG (what the page sends for a chosen file), smaller when that
    /// PNG would not fit the owner's limit.
    func prepare(downloaded data: Data) -> (mediaType: String, data: Data)? {
        if self == .svg { return data.count <= Self.maxSVGBytes ? mediaType(of: data).map { ($0, data) } : nil }
        for side in [Self.maxImageSide, Self.maxImageSide / 2, Self.maxImageSide / 4] {
            guard let image = IconAssetDecode.thumbnail(data, types: IconAssetDecode.pickerTypes, maxPixelSize: side), let png = Self.png(image) else { return nil }
            if png.count <= Self.maxRasterBytes { return ("image/png", png) }
        }
        return nil
    }

    private static func png(_ image: CGImage) -> Data? {
        let png = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? png as Data : nil
    }

    /// Downloads `url` for this kind: https only, redirects too; no cookies or cache; 30 s at most;
    /// no more than ``maxDownloadBytes`` read. The page never fetches remote content; the host
    /// does, then stores what it got like a chosen file. Off the main actor: the read and the
    /// scaling never block it.
    @concurrent func download(_ url: URL) async throws -> (mediaType: String, data: Data) {
        guard url.scheme?.lowercased() == "https" else { throw IconAssetDownloadError.notHTTPS }; CmuxEgress.allowNamed(url)  // an icon the person's own project or page names
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15; configuration.timeoutIntervalForResource = 30
        let session = CmuxEgress.session(site: "CmuxNextApp.IconAssetStore", configuration: configuration, delegate: HTTPSOnlyRedirects(), delegateQueue: nil)
        // Cancels a body still arriving when the read stops early (too large, cancelled).
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: url)
        guard (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false else { throw IconAssetDownloadError.failed }
        let limit = maxDownloadBytes
        guard response.expectedContentLength <= limit else { throw IconAssetDownloadError.tooLarge }
        // Read up to the limit only: a server that sends more is refused, not buffered.
        var data = Data()
        for try await byte in bytes { data.append(byte); guard data.count <= limit else { throw IconAssetDownloadError.tooLarge } }
        guard let prepared = prepare(downloaded: data) else { throw IconAssetDownloadError.notThisKind }
        return prepared
    }
}

/// Follows a redirect only to another https URL. The completion-handler form: Swift 6.3's
/// SILGen crashes on the async form's Objective-C thunk.
private nonisolated final class HTTPSOnlyRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(request.url?.scheme?.lowercased() == "https" ? request : nil)
    }
}

nonisolated enum IconAssetDownloadError: Error { case notHTTPS, failed, tooLarge, notThisKind }
