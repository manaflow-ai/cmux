#if canImport(UIKit)
import CmuxConversationCore
import UIKit

/// Fetches and decodes attachment images off the main thread, sized for display.
@MainActor
final class ConversationImageLoader {
    static let shared = ConversationImageLoader()

    private let cache = NSCache<NSString, UIImage>()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = URLCache(memoryCapacity: 32 << 20, diskCapacity: 256 << 20)
        return URLSession(configuration: configuration)
    }()

    init() {
        cache.totalCostLimit = 48 << 20
    }

    /// `-cmux-conversation-media-load-delay SECONDS` in a DEBUG build: every picture arrives that
    /// much later, so a simulator run shows the tiles' loading state. Zero otherwise.
    private static var debugLoadDelay: Double {
        #if DEBUG
        return max(0, UserDefaults.standard.double(forKey: "cmux-conversation-media-load-delay"))
        #else
        return 0
        #endif
    }

    func cachedImage(for attachment: ConversationAttachment, pixelWidth: CGFloat) -> UIImage? {
        cache.object(forKey: key(attachment, pixelWidth) as NSString)
    }

    func image(for attachment: ConversationAttachment, pixelWidth: CGFloat) async -> UIImage? {
        let key = key(attachment, pixelWidth)
        if let cached = cache.object(forKey: key as NSString) { return cached }
        if let task = inFlight[key] { return await task.value }
        let session = session
        let delay = Self.debugLoadDelay
        let task = Task<UIImage?, Never>.detached(priority: .userInitiated) {
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            let data: Data?
            if attachment.kind == .video {
                // A video draws its poster (made here, or read from the owner), never its bytes.
                data = attachment.video?.poster
            } else if let local = attachment.localData {
                data = local
            } else if let url = attachment.url {
                data = try? await session.data(from: url).0
            } else {
                data = nil
            }
            guard let data, let image = UIImage(data: data) else { return nil }
            let scale = pixelWidth / max(image.size.width * image.scale, 1)
            let target = CGSize(width: image.size.width * min(1, scale), height: image.size.height * min(1, scale))
            let thumbnail = await image.byPreparingThumbnail(ofSize: target) ?? image
            return Self.displayReady(thumbnail)
        }
        inFlight[key] = task
        let image = await task.value
        inFlight[key] = nil
        if let image {
            let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
            cache.setObject(image, forKey: key as NSString, cost: cost)
        }
        return image
    }

    /// The local file ``fileURL(for:data:)`` wrote for the attachment before, or nil: nothing is read.
    func cachedFileURL(for attachment: ConversationAttachment) -> URL? {
        let target = Self.fileTarget(for: attachment)
        return FileManager.default.fileExists(atPath: target.path) ? target : nil
    }

    private static func fileTarget(for attachment: ConversationAttachment) -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConversationAttachments", isDirectory: true)
            .appendingPathComponent(attachment.id.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_"), isDirectory: true)
        let fallbackExtension = attachment.url?.pathExtension.isEmpty == false ? attachment.url!.pathExtension : "jpg"
        let name = attachment.file?.name ?? "Photo.\(fallbackExtension)"
        return folder.appendingPathComponent(name.replacingOccurrences(of: "/", with: "-"))
    }

    /// The attachment's original bytes as a local file named for Quick Look
    /// (a document keeps its name; a photo is "Photo.<ext>"). `provided`: bytes
    /// read elsewhere (a video read from the owner to play).
    func fileURL(for attachment: ConversationAttachment, data provided: Data? = nil) async -> URL? {
        let target = Self.fileTarget(for: attachment)
        let folder = target.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: target.path) { return target }
        let session = session
        return await Task.detached(priority: .userInitiated) { () -> URL? in
            let data: Data?
            if let provided {
                data = provided
            } else if let local = attachment.localData {
                data = local
            } else if let url = attachment.url {
                data = try? await session.data(from: url).0
            } else {
                data = nil
            }
            guard let data else { return nil }
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: target, options: .atomic)
                return target
            } catch {
                return nil
            }
        }.value
    }

    /// The image in Core Animation's own bitmap format (8-bit BGRA, sRGB).
    /// A decoded PNG or a prepared thumbnail can stay in its file's byte
    /// order (RGBX); Core Animation then converts it on the main thread when
    /// the layer first commits, ~8-40 ms for a photo in the frame it scrolls
    /// in or finishes loading. Drawn 1:1 in the same color space, so the
    /// pixels are the same.
    nonisolated private static func displayReady(_ image: UIImage) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.preferredRange = .standard
        if let alpha = image.cgImage?.alphaInfo {
            format.opaque = alpha == .none || alpha == .noneSkipFirst || alpha == .noneSkipLast
        }
        return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
    }

    /// What the picture is decoded from is part of the key: a row first drawn before its bytes are
    /// there (a recording's poster still being read) must not share that load, or its empty
    /// result, with the same row once they are. A slow first load left the tile empty for good.
    private func key(_ attachment: ConversationAttachment, _ pixelWidth: CGFloat) -> String {
        let source: String
        if attachment.kind == .video {
            source = "poster:\(attachment.video?.poster?.count ?? -1)"
        } else if let local = attachment.localData {
            source = "bytes:\(local.count)"
        } else if let url = attachment.url {
            source = "url:\(url.absoluteString)"
        } else {
            source = "none"
        }
        return "\(attachment.id)@\(Int(pixelWidth))#\(source)"
    }
}
#endif
