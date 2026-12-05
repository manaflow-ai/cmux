import CmuxNextCompat
public import Foundation
import UniformTypeIdentifiers

/// An image the sender picked: its file, name, size and MIME type, read from the file's resource values.
public nonisolated struct FeedbackAttachment: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let url: URL
    public let fileName: String
    public let fileSize: Int64
    public let mimeType: String

    /// The file's standardized path, which the composer uses to skip an image picked twice.
    public var standardizedPath: String { url.standardizedFileURL.path }

    /// The size as Finder shows it ("1.2 MB").
    public var displaySize: String { ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file) }

    /// Reads the file's name, size and type; a folder or a file that cannot be read throws.
    public init(url: URL) throws {
        let values = try url.blockingResourceValues(forKeys: [.contentTypeKey, .fileSizeKey, .isRegularFileKey, .nameKey])
        guard values.isRegularFile != false else { throw CocoaError(.fileReadUnknown) }
        self.init(
            url: url,
            fileName: values.name ?? url.lastPathComponent,
            fileSize: Int64(values.fileSize ?? 0),
            mimeType: values.contentType?.preferredMIMEType ?? "application/octet-stream"
        )
    }

    /// Reads each file's attachment off the main thread (nil for a file that cannot be attached), in order.
    @concurrent
    public static func read(_ urls: [URL]) async -> [(url: URL, attachment: FeedbackAttachment?)] {
        urls.map { ($0, try? FeedbackAttachment(url: $0)) }
    }

    /// An attachment from known values (tests).
    public init(id: UUID = UUID(), url: URL, fileName: String, fileSize: Int64, mimeType: String) {
        self.id = id
        self.url = url
        self.fileName = fileName
        self.fileSize = fileSize
        self.mimeType = mimeType
    }
}

/// An attachment ready for the request body: the file's own bytes, or a downsampled JPEG of it.
nonisolated struct PreparedFeedbackAttachment: Sendable, Equatable {
    let fileName: String
    let mimeType: String
    let data: Data
}
