#if os(iOS)
import CoreTransferable
import CmuxMobileModel
import Foundation
import UniformTypeIdentifiers

/// Read inside the picker's access window. A long video must not be materialized in memory.
struct FeedbackMedia: Transferable, Sendable {
    let attachment: FeedbackAttachment

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { try Self.read($0.file, fromPhotos: true) }
        FileRepresentation(importedContentType: .movie) { try Self.read($0.file, fromPhotos: true) }
    }

    @concurrent static func file(_ url: URL) async throws -> FeedbackMedia {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try read(url, fromPhotos: false)
    }

    private static func read(_ url: URL, fromPhotos: Bool) throws -> FeedbackMedia {
        let info = try url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey])
        let limit = FeedbackClient.maxAttachmentBytes
        guard (info.fileSize ?? 0) <= limit else { throw FeedbackSubmissionError.attachmentTooLarge }
        guard let type = info.contentType ?? UTType(filenameExtension: url.pathExtension),
              let mime = type.preferredMIMEType else { throw FeedbackSubmissionError.unsupportedAttachmentType }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: limit + 1), !data.isEmpty else { throw CocoaError(.fileReadUnknown) }
        guard data.count <= limit else { throw FeedbackSubmissionError.attachmentTooLarge }
        let name = type.conforms(to: .movie) ? "Video" : "Photo"
        let ext = type.preferredFilenameExtension ?? url.pathExtension
        return FeedbackMedia(attachment: FeedbackAttachment(data: data,
            fileName: fromPhotos ? "\(name).\(ext)" : url.lastPathComponent, mimeType: mime))
    }
}
#endif
