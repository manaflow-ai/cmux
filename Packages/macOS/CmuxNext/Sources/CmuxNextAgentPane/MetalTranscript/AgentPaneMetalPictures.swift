import AppKit
#if DEBUG || CMUX_BENCH_HOOKS
import CmuxMetalTranscript
import ImageIO

/// Loads a reply's pictures for the Metal transcript as they near the screen, through the pane's own `image.load`
/// (``AgentPaneView/loadReplyImage(_:auto:)``): the same folders, sites and settings as the page's.
@MainActor
struct AgentPaneMetalPictures {
    let pane: AgentPaneView
    let view: MetalTranscriptNSView

    /// The most a picture draws: 480 by 360 points at 2x, and a wide one across a row's 968.
    nonisolated static let mostPixels = 1936

    /// `clicked`: the person asked for it ("Load image"); else it loads only where the page would load it by itself.
    func load(_ src: String, clicked: Bool = false) {
        // task-owner: one picture's load; a transcript that is gone by then takes nothing
        Task { [weak pane = pane, weak view = view] in
            guard let pane else { return }
            let url: String?
            if src.hasPrefix("data:") { url = src } else { url = await Self.address(pane.loadReplyImage(src, auto: !clicked)) }
            guard let url, let picture = await Self.decode(url) else { return }
            view?.surface.setPicture(picture.image, size: picture.size, for: src)
            view?.setNeedsRedraw()
        }
    }

    /// The data URL in a reply to `image.load`.
    private static func address(_ reply: [String: Any]) -> String? {
        (reply["value"] as? [String: Any])?["src"] as? String
    }

    /// The picture in a data URL, no larger than it draws, and its own size.
    @concurrent
    nonisolated static func decode(_ url: String) async -> (image: CGImage, size: CGSize)? {
        guard let comma = url.firstIndex(of: ","), url[..<comma].hasSuffix(";base64"), let data = Data(base64Encoded: String(url[url.index(after: comma)...])),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = facts[kCGImagePropertyPixelWidth] as? Double, let height = facts[kCGImagePropertyPixelHeight] as? Double,
              width * height <= Double(AgentPaneReplyImages.maximumPixels) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: mostPixels]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        // A photo's own turn (EXIF 5 to 8 lie on their side), as a browser's natural size has it.
        let turned = (facts[kCGImagePropertyOrientation] as? Int).map { $0 >= 5 } ?? false
        return (image, turned ? CGSize(width: height, height: width) : CGSize(width: width, height: height))
    }
}
#endif
