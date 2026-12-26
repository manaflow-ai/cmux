import Foundation
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

/// A file attachment's details, as Messages shows them in its document
/// bubble: the name, the type (a uniform type identifier) and the size.
public struct ConversationFileInfo: Sendable, Hashable, Codable {
    /// The file name with its extension, e.g. "Quarterly Report.pdf".
    public var name: String
    /// Uniform type identifier, e.g. "com.adobe.pdf".
    public var uti: String
    public var byteCount: Int64

    public init(name: String, uti: String, byteCount: Int64) {
        self.name = name
        self.uti = uti
        self.byteCount = byteCount
    }

    /// Infers the type from the name's extension, then from `mimeType`;
    /// unknown files are `public.data`.
    public init(name: String, mimeType: String?, byteCount: Int64) {
        self.init(name: name, uti: Self.uti(name: name, mimeType: mimeType), byteCount: byteCount)
    }

#if canImport(UniformTypeIdentifiers)
    public var type: UTType { UTType(uti) ?? .data }

    /// Images sent as files still open in the photo viewer.
    public var isImage: Bool { type.conforms(to: .image) }

    /// A movie (MP4, QuickTime): sent as a video, with its poster.
    public var isVideo: Bool { type.conforms(to: .movie) }

    /// The MIME type the upload declares.
    public var mimeType: String { type.preferredMIMEType ?? "application/octet-stream" }

    /// "PDF Document", "ZIP archive", "Plain Text"... (the system's localized
    /// type description; Messages' document bubble subtitle).
    public var typeDescription: String {
        guard let description = type.localizedDescription, let first = description.first else {
            return URL(fileURLWithPath: name).pathExtension.uppercased()
        }
        // The system's descriptions can start lowercase ("text").
        return first.uppercased() + description.dropFirst()
    }

    static func uti(name: String, mimeType: String?) -> String {
        let ext = URL(fileURLWithPath: name).pathExtension
        if !ext.isEmpty, let type = UTType(filenameExtension: ext), !type.isDynamic { return type.identifier }
        if let mimeType, let type = UTType(mimeType: mimeType), !type.isDynamic { return type.identifier }
        return UTType.data.identifier
    }
#else
    // Linux has no UniformTypeIdentifiers: the types a chat sends, by extension and MIME type, with
    // the identifiers and MIME types the Apple build reads from UTType for them.
    private struct KnownType {
        var uti: String, mime: String, extensions: [String], description: String, image = false, movie = false
    }
    private static let known: [KnownType] = [
        KnownType(uti: "com.adobe.pdf", mime: "application/pdf", extensions: ["pdf"], description: "PDF document"),
        KnownType(uti: "public.zip-archive", mime: "application/zip", extensions: ["zip"], description: "ZIP archive"),
        KnownType(uti: "public.plain-text", mime: "text/plain", extensions: ["txt", "text"], description: "Plain Text"),
        KnownType(uti: "public.json", mime: "application/json", extensions: ["json"], description: "JSON"),
        KnownType(uti: "public.png", mime: "image/png", extensions: ["png"], description: "PNG image", image: true),
        KnownType(uti: "public.jpeg", mime: "image/jpeg", extensions: ["jpg", "jpeg"], description: "JPEG image", image: true),
        KnownType(uti: "com.compuserve.gif", mime: "image/gif", extensions: ["gif"], description: "GIF image", image: true),
        KnownType(uti: "public.heic", mime: "image/heic", extensions: ["heic"], description: "HEIC image", image: true),
        KnownType(uti: "org.webmproject.webp", mime: "image/webp", extensions: ["webp"], description: "WebP image", image: true),
        KnownType(uti: "com.apple.quicktime-movie", mime: "video/quicktime", extensions: ["mov", "qt"], description: "QuickTime movie", movie: true),
        KnownType(uti: "public.mpeg-4", mime: "video/mp4", extensions: ["mp4", "m4v"], description: "MPEG-4 movie", movie: true),
    ]
    private var knownType: KnownType? { Self.known.first { $0.uti == uti } }

    public var isImage: Bool { knownType?.image ?? false }
    public var isVideo: Bool { knownType?.movie ?? false }
    public var mimeType: String { knownType?.mime ?? "application/octet-stream" }
    public var typeDescription: String {
        guard let description = knownType?.description, let first = description.first else {
            return URL(fileURLWithPath: name).pathExtension.uppercased()
        }
        return first.uppercased() + description.dropFirst()
    }

    static func uti(name: String, mimeType: String?) -> String {
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        if !ext.isEmpty, let type = known.first(where: { $0.extensions.contains(ext) }) { return type.uti }
        if let mimeType, let type = known.first(where: { $0.mime == mimeType.lowercased() }) { return type.uti }
        return "public.data"
    }
#endif

    /// "1.2 MB", as Messages and Files format sizes.
    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
    }
}

/// A file picked for sending, waiting for upload.
public struct ConversationPendingFile: Sendable, Hashable, Codable {
    public var data: Data
    public var info: ConversationFileInfo
    /// A video's length, size and poster: the file goes as a video (`ConversationVideoBackend`).
    public var video: ConversationVideoInfo?

    public init(data: Data, info: ConversationFileInfo, video: ConversationVideoInfo? = nil) {
        self.data = data
        self.info = info
        self.video = video
    }

    /// `name`'s type; a picked image becomes a photo attachment instead.
    public init(data: Data, name: String) {
        self.init(data: data, info: ConversationFileInfo(name: name, mimeType: nil, byteCount: Int64(data.count)))
    }
}

extension ConversationMessage {
    /// The message's documents (anything that is not a photo or recording).
    public var fileAttachments: [ConversationAttachment] {
        attachments.filter { $0.kind == .file }
    }
}

/// Backends that carry arbitrary files adopt this beside `ConversationBackend`.
public protocol ConversationFileBackend: ConversationBackend {
    func uploadFileAttachment(_ data: Data, info: ConversationFileInfo) async throws -> ConversationAttachment
}

extension ConversationBackend {
    /// Uploads a document. Backends without file support refuse it, so the
    /// send fails visibly instead of dropping the file.
    public func uploadFile(_ data: Data, info: ConversationFileInfo) async throws -> ConversationAttachment {
        if let files = self as? any ConversationFileBackend {
            return try await files.uploadFileAttachment(data, info: info)
        }
        throw ConversationBackendError(code: -1, message: "file attachments are not supported")
    }
}
