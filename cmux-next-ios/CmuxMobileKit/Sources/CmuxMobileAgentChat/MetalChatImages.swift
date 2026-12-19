// DEBUG and Demo builds only: the Metal transcript prototype (CmuxMetalTranscript) behind `chat.metal`.
#if DEBUG && os(iOS)
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import ImageIO
import UIKit

/// The prompts' image attachments for the Metal transcript: each decoded once, off the main thread, into the
/// surface's image for its item. An attachment without its bytes (a recorded prompt's, on
/// the Mac) is asked of the session's source, as the UIKit thumbnails ask it.
@MainActor
struct MetalChatImages {
    private var requested: Set<String> = []

    /// The image's size in pixels from its header, without decoding it.
    nonisolated static func pixelSize(_ attachment: AgentAttachment) -> CGSize? {
        guard let data = attachment.data, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return CGSize(width: width, height: height)
    }

    /// A thumbnail at most 1200 px on its long side (the transcript draws it 200 pt wide at most).
    nonisolated static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 1200,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// The sent bubble's frame for a turn's images: 200 by 150 for one, 96 square for several (SentAttachmentThumbnails).
    nonisolated static func frame(images: Int) -> CGSize {
        images == 1 ? CGSize(width: 200, height: 150) : CGSize(width: 96, height: 96)
    }

    /// The middle of `image` at `aspect` (width over height): the frame is filled, as UIKit's `.fill` thumbnail is.
    nonisolated static func crop(_ image: CGImage, aspect: CGFloat) -> CGImage {
        let width = CGFloat(image.width), height = CGFloat(image.height)
        guard width > 0, height > 0 else { return image }
        var rect = CGRect(x: 0, y: 0, width: width, height: height)
        if width / height > aspect {
            rect.size.width = (height * aspect).rounded()
            rect.origin.x = ((width - rect.width) / 2).rounded()
        } else {
            rect.size.height = (width / aspect).rounded()
            rect.origin.y = ((height - rect.height) / 2).rounded()
        }
        return image.cropping(to: rect) ?? image
    }

    /// `itemIDs`: each attachment's item id (`MetalChatRows.items`).
    mutating func load(turns: [AgentTurn], itemIDs: [String: String], into view: MetalTranscriptUIView,
                       source: any AgentSessionSource) {
        for turn in turns {
            let frame = Self.frame(images: turn.attachments.filter { $0.kind == .image }.count)
            let aspect = frame.width / frame.height
            for attachment in turn.attachments where attachment.kind == .image && !requested.contains(attachment.id) {
                guard let id = itemIDs[attachment.id] else { continue }
                requested.insert(attachment.id)
                Task { [weak view] in
                    var data = attachment.data
                    if data == nil { data = await source.attachmentData(attachment) }
                    guard let data else { return }
                    let image = await Task.detached(priority: .userInitiated) { DecodedImage(image: Self.decode(data).map { Self.crop($0, aspect: aspect) }) }.value.image
                    guard let image, let view else { return }
                    view.surface.setImage(image, forItemID: id)
                    view.setNeedsRedraw()
                }
            }
        }
    }
}
/// A decoded image handed from the decoding task to the main actor (CGImage is immutable).
private struct DecodedImage: @unchecked Sendable {
    let image: CGImage?
}
#endif
