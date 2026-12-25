import AppKit
import CmuxEgress
import CmuxNextWakeups
public import Foundation
import ImageIO
public import Observation
import UniformTypeIdentifiers

/// Profile pictures by URL: an HTTPS picture fetched once (tried again on a backoff, about 5 s,
/// 25 s and 2 min, when the fetch fails, so a launch before the network is up does not leave the
/// initials for the app's lifetime), or a `data:image/...;base64,` URL, the form Stack Auth stores an uploaded picture
/// in, decoded in place. Observable, so the profile control and Settings > Accounts swap the initials
/// for the picture when it arrives (Leo 2026-10-20: the footer showed "L" for a signed-in account).
@MainActor @Observable
public final class AccountAvatarImages {
    public static let shared = AccountAvatarImages()
    public private(set) var data: [String: Data] = [:]
    /// Compact PNG `data:` URLs for web pages whose CSP allows only inline images (`img-src 'self' data:`).
    public private(set) var dataURLs: [String: String] = [:]
    @ObservationIgnored private var requested: Set<String> = []
    private nonisolated static let maxBytes = 2 << 20
    /// Pixel cap for web-page avatar thumbnails (32 pt slot at up to 4x).
    private nonisolated static let webAvatarMaxPixels = 128
    /// Fetches of one picture before it gives up, the first included.
    private static let attempts = 4

    public init() {}

    /// Starts loading `url` once and returns its compact PNG `data:` URL once ready.
    public func dataURL(for url: String?) -> String? {
        load(url)
        guard let url else { return nil }
        return dataURLs[url]
    }

    /// Starts loading `url` once; `data[url]` and `dataURLs[url]` fill in when it arrives.
    public func load(_ url: String?) {
        guard let url, !requested.contains(url) else { return }
        if let inline = Self.inlineURL(url) {
            requested.insert(url)
            let payload = String(inline)
            // task-owner: one decode + thumbnail encode per inline avatar URL, run off the main actor
            // (an image encode on the main thread hung NIGHTLY 2.1 s, hang-watch 3cbda935f7)
            Task.detached(priority: .userInitiated) { [weak self] in
                guard let bytes = Self.decodeInline(payload[...]) else { return }
                let encoded = Self.webDataURL(from: bytes)
                await self?.storeLoaded(url: url, bytes: bytes, encoded: encoded)
            }
            return
        }
        guard let remote = URL(string: url), remote.scheme == "https" else { return }
        requested.insert(url)
        // task-owner: one bounded fetch per picture URL for the app's lifetime, with a few spaced retries
        Task { [weak self] in
            var backoff = Backoff(initial: .seconds(5), maximum: .seconds(120), multiplier: 5)
            for attempt in 1...Self.attempts {
                if let bytes = await Self.fetch(remote) {
                    // task-owner: one thumbnail encode per fetched avatar URL, awaited immediately below
                    let encoded = await Task.detached(priority: .utility) { Self.webDataURL(from: bytes) }.value
                    self?.data[url] = bytes
                    if let encoded { self?.dataURLs[url] = encoded }
                    return
                }
                guard attempt < Self.attempts, self != nil else { return }
                // concurrency-allow: Backoff.wait is an async sleep after a failure, not a blocking wait.
                do { try await backoff.wait(owner: "sidebar.accountAvatar") } catch { return }
            }
        }
    }

    private func storeLoaded(url: String, bytes: Data, encoded: String?) {
        data[url] = bytes
        if let encoded { dataURLs[url] = encoded }
    }

    @concurrent private nonisolated static func fetch(_ remote: URL) async -> Data? {
        guard let (bytes, response) = try? await CmuxEgress.shared(site: "CmuxNextAccounts.AccountAvatarImages").data(from: remote),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return isPicture(bytes) ? bytes : nil
    }

    /// Encodes `bytes` as a compact PNG `data:` URL capped at ``webAvatarMaxPixels`` on its long edge,
    /// applying EXIF orientation so portrait photos render upright.
    nonisolated static func webDataURL(from bytes: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: webAvatarMaxPixels,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let png = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(png as CFMutableData, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return "data:image/png;base64," + (png as Data).base64EncodedString()
    }

    /// The base64 payload of a `data:image/<type>;base64,<payload>` URL; nil for any other URL.
    nonisolated static func inlineURL(_ url: String) -> Substring? {
        guard url.hasPrefix("data:image/"), let comma = url.firstIndex(of: ",") else { return nil }
        let header = url[url.index(url.startIndex, offsetBy: 5)..<comma]
        guard header.split(separator: ";").contains("base64") else { return nil }
        return url[url.index(after: comma)...]
    }

    /// The picture's bytes from an inline URL's payload, when they decode to an image within the size cap.
    nonisolated static func decodeInline(_ payload: Substring) -> Data? {
        guard payload.count <= maxBytes * 4 / 3 + 4,
              let bytes = Data(base64Encoded: String(payload), options: .ignoreUnknownCharacters) else { return nil }
        return isPicture(bytes) ? bytes : nil
    }

    private nonisolated static func isPicture(_ bytes: Data) -> Bool {
        guard bytes.count <= maxBytes else { return false }
        if let source = CGImageSourceCreateWithData(bytes as CFData, nil), CGImageSourceGetCount(source) > 0,
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
           let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 {
            return true
        }
        return NSImage(data: bytes) != nil
    }
}
