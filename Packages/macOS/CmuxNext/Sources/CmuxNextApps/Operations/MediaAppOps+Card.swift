public import Foundation
import ImageIO
import UniformTypeIdentifiers

extension MediaAppOps {
    /// `media.get` and `media.control` over the Now Playing card's sources (the App passes
    /// `NowPlayingSources`): the track the card shows and its transport, whether the card or the
    /// New Tab player is on or not.
    @MainActor public static func card(_ nowPlaying: @escaping @MainActor @Sendable () -> (track: Track, artworkData: Data?)?,
                                       perform: @escaping @MainActor @Sendable (Command) -> Void) -> MediaAppOps {
        let artwork = ArtworkURL()
        return MediaAppOps(track: {
            nowPlaying().map { var track = $0.track; track.artwork = artwork.url(for: $0.artworkData); return track }
        }, perform: { command in
            guard nowPlaying() != nil else { return false }
            perform(command)
            return true
        })
    }

    /// The artwork as a PNG data URL at most ``side`` pixels on its long edge, redrawn once per image:
    /// cmux's own player hands over a file's embedded art as is. Keeps the last image and its URL.
    @MainActor final class ArtworkURL {
        nonisolated static let side = 176
        private var last: (data: Data, url: String?)?

        func url(for data: Data?) -> String? {
            guard let data else { return nil }
            if let last, last.data == data { return last.url }
            let url = Self.png(data).map { "data:image/png;base64," + $0.base64EncodedString() }
            last = (data, url)
            return url
        }

        /// `data` decoded and drawn at most `side` pixels on its long edge, as PNG; nil when it is not an image.
        nonisolated static func png(_ data: Data) -> Data? {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: side,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            let out = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, image, nil)
            return CGImageDestinationFinalize(destination) ? out as Data : nil
        }
    }
}

extension AppProviderChangeFeed {
    /// `media.changed` whenever what the card's sources play changes (another track, play or pause, a
    /// seek, new artwork), so an extension's player reads `media.get` again instead of polling.
    @MainActor public static func media<Value: Equatable & Sendable>(_ nowPlaying: @escaping @MainActor @Sendable () -> Value) -> AppProviderChangeFeed {
        AppProviderChangeFeed(family: "media", value: nowPlaying)
    }
}
