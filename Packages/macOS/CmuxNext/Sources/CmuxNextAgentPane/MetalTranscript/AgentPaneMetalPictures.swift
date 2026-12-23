import AppKit
#if DEBUG || CMUX_BENCH_HOOKS
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import ImageIO

/// Loads a reply's pictures for the Metal transcript as they near the screen, through the pane's own `image.load`
/// (``AgentPaneModel/loadReplyImage(_:auto:)``): the same folders, sites and settings as the page's.
@MainActor
struct AgentPaneMetalPictures {
    let pane: AgentPaneView
    let view: MetalTranscriptNSView

    /// The most a picture draws: 480 by 360 points at 2x, and a wide one across a row's 968.
    nonisolated static let mostPixels = 1936
    /// The most of one the page made to be drawn as it is: a tall diagram's.
    nonisolated static let mostSent = 4096

    /// `clicked`: the person asked for it ("Load image"); else it loads only where the page would load it by itself.
    func load(_ src: String, clicked: Bool = false) {
        // task-owner: one picture's load; a transcript that is gone by then takes nothing
        Task { [weak pane = pane, weak view = view] in
            guard let pane else { return }
            let url: String?
            if src.hasPrefix("data:") { url = src } else { url = await Self.address(pane.model.loadReplyImage(src, auto: !clicked)) }
            guard let url, let picture = await Self.decode(url) else { return }
            view?.surface.setPicture(picture.pixels, size: picture.size, for: src)
            view?.setNeedsRedraw()
        }
    }

    /// Pictures prompts were sent with and charts, as the page gave them.
    func take(_ sent: [AgentPaneMetalPageBatch.Picture]) {
        // task-owner: one answer's pictures; a transcript that is gone by then takes nothing
        Task { [weak view = view] in
            for picture in sent {
                guard let url = picture.data, let made = await Self.decode(url, most: Self.mostSent) else { continue }
                view?.surface.setPicture(made.pixels, size: CGSize(width: picture.w, height: picture.h), for: RichPicture.sent(picture.id))
                view?.setNeedsRedraw()
            }
        }
    }

    /// The data URL in a reply to `image.load`.
    private static func address(_ reply: [String: Any]) -> String? {
        (reply["value"] as? [String: Any])?["src"] as? String
    }

    /// The picture in a data URL, no longer than `most` pixels on a side, and its own size.
    @concurrent
    nonisolated static func decode(_ url: String, most: Int = mostPixels) async -> (pixels: TranscriptPixels, size: CGSize)? {
        guard let data = bytes(in: url) else { return nil }
        // ImageIO reads no SVG (the host sends one without its scripts and links).
        if url.hasPrefix("data:image/svg+xml") { return drawing(data) }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = facts[kCGImagePropertyPixelWidth] as? Double, let height = facts[kCGImagePropertyPixelHeight] as? Double,
              width * height <= Double(AgentPaneReplyImages.maximumPixels) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: most]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary), let pixels = TranscriptPixels(image) else { return nil }
        // A photo's own turn (EXIF 5 to 8 lie on their side), as a browser's natural size has it.
        let turned = (facts[kCGImagePropertyOrientation] as? Int).map { $0 >= 5 } ?? false
        return (pixels, turned ? CGSize(width: height, height: width) : CGSize(width: width, height: height))
    }

    /// What a data URL holds: base64, or its characters as they are, any of them as `%` and two hex digits.
    nonisolated static func bytes(in url: String) -> Data? {
        guard let comma = url.firstIndex(of: ",") else { return nil }
        let content = url[url.index(after: comma)...]
        guard !url[..<comma].hasSuffix(";base64") else { return Data(base64Encoded: String(content)) }
        let written = Array(content.utf8)
        var data = Data(capacity: written.count), at = 0
        while at < written.count {
            if written[at] == UInt8(ascii: "%"), at + 2 < written.count, let byte = UInt8(String(decoding: written[at + 1...at + 2], as: UTF8.self), radix: 16) {
                data.append(byte)
                at += 3
            } else {
                data.append(written[at])
                at += 1
            }
        }
        return data
    }

    /// An SVG drawn at 2x, no larger than any picture here.
    private nonisolated static func drawing(_ data: Data) -> (pixels: TranscriptPixels, size: CGSize)? {
        guard let drawing = NSImage(data: data), drawing.size.width > 0, drawing.size.height > 0 else { return nil }
        let size = drawing.size, scale = min(2, CGFloat(mostPixels) / max(size.width, size.height))
        guard let context = CGContext(data: nil, width: max(1, Int(size.width * scale)), height: max(1, Int(size.height * scale)), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        drawing.draw(in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage().flatMap(TranscriptPixels.init).map { ($0, size) }
    }
}
#endif
