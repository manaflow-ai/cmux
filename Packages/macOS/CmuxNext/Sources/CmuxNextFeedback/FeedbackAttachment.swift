import CmuxNextCompat
public import Foundation
import UniformTypeIdentifiers

/// An image or video the sender picked: its file, name, size and MIME type, read from the file's resource values.
public nonisolated struct FeedbackAttachment: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let url: URL
    public let fileName: String
    public let fileSize: Int64
    public let mimeType: String

    /// Whether this attachment is a video file.
    public var isVideo: Bool { mimeType.hasPrefix("video/") }

    /// The file's standardized path, which the composer uses to skip a file picked twice.
    public var standardizedPath: String { url.standardizedFileURL.path }

    /// The size as Finder shows it ("1.2 MB").
    public var displaySize: String { ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file) }

    /// Reads the file's name, size and type; a folder, audio-only file, or file that cannot be read throws.
    public init(url: URL) throws {
        let values = try url.blockingResourceValues(forKeys: [.contentTypeKey, .fileSizeKey, .isRegularFileKey, .nameKey])
        guard values.isRegularFile != false else { throw CocoaError(.fileReadUnknown) }
        if let contentType = values.contentType, contentType.conforms(to: .audio) {
            throw CocoaError(.fileReadUnknown)
        }
        let isMovieType = values.contentType?.conforms(to: .movie) == true
        let resolvedMime = values.contentType?.preferredMIMEType
            ?? Self.fallbackMIMEType(forExtension: url.pathExtension)
            ?? (isMovieType ? "video/mp4" : "application/octet-stream")
        self.init(
            url: url,
            fileName: values.name ?? url.lastPathComponent,
            fileSize: Int64(values.fileSize ?? 0),
            mimeType: resolvedMime
        )
    }

    private static func fallbackMIMEType(forExtension ext: String) -> String? {
        switch ext.lowercased() {
        case "mp4": "video/mp4"
        case "mov": "video/quicktime"
        case "m4v": "video/x-m4v"
        case "webm": "video/webm"
        default: UTType(filenameExtension: ext)?.preferredMIMEType
        }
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
