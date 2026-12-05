import CmuxNextCompat
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Fits the picked images into one request, as Classic does: the largest image first, each given an even share
/// of what is left of the budget; an image already under its share in a type the route accepts goes as it is,
/// any other is downsampled to a JPEG, smaller and lower in quality until it fits. Runs off the main thread
/// (``FeedbackClient`` calls it from a `@concurrent` function): it reads files and decodes images.
nonisolated struct FeedbackImagePreparer: Sendable {
    /// The types the route keeps (`allowedImageTypes` in `web/app/api/feedback/route.ts`).
    static let passthroughMIMETypes: Set<String> = [
        "image/gif", "image/heic", "image/heif", "image/jpeg", "image/png", "image/tiff", "image/webp",
    ]
    static let dimensions = [2_800, 2_400, 2_000, 1_600, 1_280, 1_024, 768, 640, 512]
    static let qualities: [CGFloat] = [0.82, 0.72, 0.62, 0.52, 0.42, 0.32]

    let budget: Int

    func prepare(_ attachments: [FeedbackAttachment]) throws(FeedbackSubmissionError) -> [PreparedFeedbackAttachment] {
        guard !attachments.isEmpty else { return [] }
        let largestFirst = attachments.indices.sorted { attachments[$0].fileSize > attachments[$1].fileSize }
        var prepared: [Int: PreparedFeedbackAttachment] = [:]
        var remaining = budget
        var left = attachments.count
        for index in largestFirst {
            let share = max(1, remaining / max(left, 1))
            let one = try Self.prepare(attachments[index], maximumByteCount: share)
            prepared[index] = one
            remaining -= one.data.count
            left -= 1
        }
        let ordered = attachments.indices.compactMap { prepared[$0] }
        guard ordered.reduce(0, { $0 + $1.data.count }) <= budget else { throw .attachmentPreparationFailed }
        return ordered
    }

    static func prepare(_ attachment: FeedbackAttachment,
                        maximumByteCount: Int) throws(FeedbackSubmissionError) -> PreparedFeedbackAttachment {
        if attachment.fileSize > 0, attachment.fileSize <= Int64(maximumByteCount),
           passthroughMIMETypes.contains(attachment.mimeType),
           let data = try? Data(blockingContentsOf: attachment.url, options: .mappedIfSafe) {
            return PreparedFeedbackAttachment(fileName: attachment.fileName, mimeType: attachment.mimeType, data: data)
        }
        guard let source = CGImageSourceCreateWithURL(attachment.url as CFURL, nil) else { throw .attachmentReadFailed }
        for dimension in dimensions {
            guard let image = thumbnail(source, maxPixelSize: dimension) else { continue }
            for quality in qualities {
                guard let jpeg = jpegData(image, quality: quality), jpeg.count <= maximumByteCount else { continue }
                return PreparedFeedbackAttachment(fileName: jpegName(attachment.fileName), mimeType: "image/jpeg", data: jpeg)
            }
        }
        throw .attachmentPreparationFailed
    }

    private static func thumbnail(_ source: CGImageSource, maxPixelSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func jpegData(_ image: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    /// "shot.png" becomes "shot.jpg"; an empty name becomes "feedback-image.jpg".
    static func jpegName(_ fileName: String) -> String {
        let base = (fileName as NSString).deletingPathExtension
        return "\(base.isEmpty ? "feedback-image" : base).jpg"
    }
}
