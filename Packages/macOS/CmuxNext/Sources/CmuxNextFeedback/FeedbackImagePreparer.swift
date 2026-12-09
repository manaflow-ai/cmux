import AVFoundation
import CmuxNextCompat
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Fits the picked images and videos into one request: the largest file first, each given an even share
/// of what is left of the budget; an image or video already under its share in a type the route accepts goes
/// as it is; larger images are downsampled to JPEG and larger videos are compressed to MP4 via
/// `AVAssetExportSession`. Runs off the main thread (`FeedbackClient` calls it from a `@concurrent` function).
nonisolated struct FeedbackImagePreparer: Sendable {
    /// Image types the route keeps (`allowedImageTypes` in `web/app/api/feedback/route.ts`).
    static let passthroughMIMETypes: Set<String> = [
        "image/gif", "image/heic", "image/heif", "image/jpeg", "image/png", "image/tiff", "image/webp",
    ]
    /// Video types the route keeps (`allowedVideoTypes` in `web/app/api/feedback/route.ts`).
    static let passthroughVideoMIMETypes: Set<String> = [
        "video/mp4", "video/quicktime", "video/webm", "video/x-m4v",
    ]
    static let dimensions = [2_800, 2_400, 2_000, 1_600, 1_280, 1_024, 768, 640, 512]
    static let qualities: [CGFloat] = [0.82, 0.72, 0.62, 0.52, 0.42, 0.32]
    static let videoPresets = [AVAssetExportPresetMediumQuality, AVAssetExportPresetLowQuality]

    let budget: Int

    @concurrent
    func prepare(_ attachments: [FeedbackAttachment]) async throws(FeedbackSubmissionError) -> [PreparedFeedbackAttachment] {
        guard !attachments.isEmpty else { return [] }
        let largestFirst = attachments.indices.sorted { attachments[$0].fileSize > attachments[$1].fileSize }
        var prepared: [Int: PreparedFeedbackAttachment] = [:]
        var remaining = budget
        var left = attachments.count
        for index in largestFirst {
            let share = max(1, remaining / max(left, 1))
            let one = try await Self.prepare(attachments[index], maximumByteCount: share)
            prepared[index] = one
            remaining -= one.data.count
            left -= 1
        }
        let ordered = attachments.indices.compactMap { prepared[$0] }
        guard ordered.reduce(0, { $0 + $1.data.count }) <= budget else { throw .attachmentPreparationFailed }
        return ordered
    }

    @concurrent
    static func prepare(_ attachment: FeedbackAttachment,
                        maximumByteCount: Int) async throws(FeedbackSubmissionError) -> PreparedFeedbackAttachment {
        if attachment.isVideo {
            return try await prepareVideo(attachment, maximumByteCount: maximumByteCount)
        }
        if attachment.fileSize > 0, attachment.fileSize <= Int64(maximumByteCount),
           passthroughMIMETypes.contains(attachment.mimeType),
           let data = try? Data(blockingContentsOf: attachment.url, options: .mappedIfSafe),
           !data.isEmpty, data.count <= maximumByteCount {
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

    @concurrent
    private static func prepareVideo(_ attachment: FeedbackAttachment,
                                     maximumByteCount: Int) async throws(FeedbackSubmissionError) -> PreparedFeedbackAttachment {
        if attachment.fileSize > 0, attachment.fileSize <= Int64(maximumByteCount),
           passthroughVideoMIMETypes.contains(attachment.mimeType),
           let data = try? Data(blockingContentsOf: attachment.url, options: .mappedIfSafe),
           !data.isEmpty, data.count <= maximumByteCount {
            return PreparedFeedbackAttachment(fileName: attachment.fileName, mimeType: attachment.mimeType, data: data)
        }
        let asset = AVURLAsset(url: attachment.url)
        for preset in videoPresets {
            guard !Task.isCancelled else { throw .attachmentPreparationFailed }
            guard let session = AVAssetExportSession(asset: asset, presetName: preset),
                  await session.compatibleFileTypes.contains(.mp4) else { continue }
            session.shouldOptimizeForNetworkUse = true
            // Skip presets whose estimated size is far above the budget so long clips jump straight to lower quality
            // without churning large temp files (never set fileLengthLimit, which silently truncates the end of a clip).
            if let estimated = try? await session.estimatedOutputFileLengthInBytes,
               estimated > Int64(maximumByteCount) * 2 {
                continue
            }
            let outputURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("cmux-feedback-video-\(UUID().uuidString).mp4")
            defer { try? FileManager.checked.removeItem(at: outputURL) }
            do {
                try await session.export(to: outputURL, as: .mp4)
                let data = try Data(blockingContentsOf: outputURL)
                if !data.isEmpty, data.count <= maximumByteCount {
                    return PreparedFeedbackAttachment(fileName: mp4Name(attachment.fileName), mimeType: "video/mp4", data: data)
                }
            } catch is CancellationError {
                throw .attachmentPreparationFailed
            } catch {
                continue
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

    /// "clip.mov" becomes "clip.mp4"; an empty name becomes "feedback-video.mp4".
    static func mp4Name(_ fileName: String) -> String {
        let base = (fileName as NSString).deletingPathExtension
        return "\(base.isEmpty ? "feedback-video" : base).mp4"
    }
}
