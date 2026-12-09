#if os(iOS)
import CmuxMobileArtifacts
import CmuxMobileDesign
import SwiftUI
import UIKit

/// The images a tool call returned (``ACPToolCall/images``: a screenshot, a rendered chart), drawn
/// as the Mac's opened tool row draws them (conversation/ToolRow.tsx `ToolImages`): fixed-shape
/// thumbnails, so one that decodes never moves the transcript, and a tap opens them full screen to
/// swipe between, Share or Save.
struct ToolImageStrip: View {
    let images: [ACPToolImage]
    @State private var preview: FilePreviewRequest?

    var body: some View {
        Group {
            if images.count == 1, let image = images.first {
                tile(image).frame(maxWidth: 280)
            } else {
                // Tiles of at least 140 pt: two on a phone, more on a wider window.
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140, maximum: 220), spacing: 6)], alignment: .leading, spacing: 6) {
                    ForEach(images) { tile($0) }
                }
                .frame(maxWidth: 460, alignment: .leading)
            }
        }
        .filePreview($preview)
    }

    private func tile(_ image: ACPToolImage) -> some View {
        ToolImageThumb(image: image)
            .aspectRatio(3 / 2, contentMode: .fit)
            .clipShape(.rect(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color(uiColor: .separator), lineWidth: 0.5)
            }
            .contentShape(.rect(cornerRadius: 12, style: .continuous))
            .onTapGesture { open(image) }
            .accessibilityElement()
            .accessibilityLabel(Text(images.count == 1
                ? String(localized: "mobile.agentChat.tool.image", defaultValue: "Image the tool returned", bundle: .module)
                : String(localized: "mobile.agentChat.tool.imageNumbered \(image.index + 1)", bundle: .module)))
            .accessibilityAddTraits(.isButton)
            .accessibilityHint(Text(String(localized: "mobile.agentChat.tool.imageHint", defaultValue: "Opens full screen", bundle: .module)))
            .accessibilityIdentifier("tool.image")
    }

    /// Every image of the call, full screen at the tapped one. The bytes decode as the preview
    /// reads them, off the main thread.
    private func open(_ image: ACPToolImage) {
        let byID = Dictionary(images.map { ($0.id, $0.base64) }, uniquingKeysWith: { first, _ in first })
        let files = images.map { LocalFile(id: $0.id, name: $0.fileName, data: nil, isImage: true) }
        preview = FilePreviewRequest(files: files, startingAt: image.id, fetch: { file in
            byID[file.id].flatMap { Data(base64Encoded: $0) }
        })
    }
}

/// One returned image, scaled to fit its tile on the card fill (a tall phone screenshot shows
/// whole). Decoded once per image off the main thread and kept (`ToolImageThumbnails`).
struct ToolImageThumb: View {
    let image: ACPToolImage
    /// The tile's longer side in points: the decode's pixel bound is 3x it.
    var side: CGFloat = 280
    /// Fill the tile (cropped), not fit it whole: the small image at a closed row's edge.
    var fills = false
    /// The decoded thumbnail and the image it is of (a reused row's image can change).
    @State private var decoded: (id: String, image: UIImage)?

    var body: some View {
        let shown = decoded.flatMap { $0.id == image.id ? $0.image : nil } ?? ToolImageThumbnails.cached(image, side: side)
        ZStack {
            Color.cmuxMobileFill
            if let shown {
                Image(uiImage: shown).resizable().aspectRatio(contentMode: fills ? .fill : .fit)
            } else {
                Image(systemName: "photo").font(.title3).foregroundStyle(.secondary)
            }
        }
        .task(id: image.id) {
            guard decoded?.id != image.id, ToolImageThumbnails.cached(image, side: side) == nil else { return }
            let id = image.id
            if let thumb = await ToolImageThumbnails.decode(image, side: side) { decoded = (id, thumb) }
        }
    }
}

/// Returned images' thumbnails, decoded off the main thread and kept by image and size. An
/// `NSCache` bounded by pixel bytes: the transcript asks again for one it let go.
enum ToolImageThumbnails {
    // concurrency-allow: NSCache is documented thread-safe; decodes write it off the main thread.
    nonisolated(unsafe) private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 24 << 20
        return cache
    }()

    private nonisolated static func key(_ id: String, side: CGFloat) -> NSString { "\(id)|\(Int(side))" as NSString }

    static func cached(_ image: ACPToolImage, side: CGFloat) -> UIImage? { cache.object(forKey: key(image.id, side: side)) }

    /// The image's thumbnail at most `side` x 3 pixels on its longer side; nil when its bytes are
    /// no image.
    static func decode(_ image: ACPToolImage, side: CGFloat) async -> UIImage? {
        let id = image.id
        let base64 = image.base64
        return await Task.detached(priority: .userInitiated) {
            let key = key(id, side: side)
            guard let data = Data(base64Encoded: base64), let full = UIImage(data: data) else { return nil }
            let pixels = side * 3
            let scale = min(1, pixels / max(full.size.width, full.size.height, 1))
            let size = CGSize(width: max(1, (full.size.width * scale).rounded()), height: max(1, (full.size.height * scale).rounded()))
            let thumb = full.preparingThumbnail(of: size) ?? full
            let cost = thumb.cgImage.map { $0.bytesPerRow * $0.height } ?? Int(size.width * size.height) * 4
            cache.setObject(thumb, forKey: key, cost: cost)
            return thumb
        }.value
    }
}

/// The small image at a closed tool row's edge, standing for its images until the row opens to
/// them (the Mac's conversation/ToolVisualPreview.tsx `ToolVisualRow`).
struct ToolImageEdge: View {
    let image: ACPToolImage

    var body: some View {
        ToolImageThumb(image: image, side: 34, fills: true)
            .frame(width: 34, height: 24)
            .clipShape(.rect(cornerRadius: 4, style: .continuous))
            .accessibilityHidden(true)
    }
}
#endif
