import Foundation
import UniformTypeIdentifiers

/// A file attachment's details, as Messages shows them in its document
/// bubble: the name, the type (a uniform type identifier) and the size.
public struct ConversationFileInfo: Sendable, Hashable, Codable {
    /// The file name with its extension, e.g. "Quarterly Report.pdf".
    public var name: String
    /// Uniform type identifier, e.g. "com.adobe.pdf".
    public var uti: String
    public var byteCount: Int64
    /// A movie's length in seconds, when known (its bubble says it in place of the size).
    public var duration: Double?

    public init(name: String, uti: String, byteCount: Int64, duration: Double? = nil) {
        self.name = name
        self.uti = uti
        self.byteCount = byteCount
        self.duration = duration
    }

    /// Infers the type from the name's extension, then from `mimeType`;
    /// unknown files are `public.data`.
    public init(name: String, mimeType: String?, byteCount: Int64, duration: Double? = nil) {
        self.init(name: name, uti: Self.uti(name: name, mimeType: mimeType), byteCount: byteCount, duration: duration)
    }

    public var type: UTType { UTType(uti) ?? .data }

    /// Images sent as files still open in the photo viewer.
    public var isImage: Bool { type.conforms(to: .image) }

    /// A movie: its bubble draws a Play mark on its first frame, and Quick Look plays it.
    public var isMovie: Bool { type.conforms(to: .movie) }

    /// "0:10", "1:02:05": a movie's length as Messages and Photos write it; nil when unknown.
    public var formattedLength: String? {
        // A broken movie may claim any length: past about 31 years it is not a length (and Int() would trap).
        guard let duration, duration.isFinite, duration >= 0, duration < 1e9 else { return nil }
        let seconds = Int(duration.rounded(.down))
        let (hours, minutes, rest) = (seconds / 3600, seconds / 60 % 60, seconds % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }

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

    /// "1.2 MB", as Messages and Files format sizes.
    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
    }

    static func uti(name: String, mimeType: String?) -> String {
        let ext = URL(fileURLWithPath: name).pathExtension
        if !ext.isEmpty, let type = UTType(filenameExtension: ext), !type.isDynamic { return type.identifier }
        if let mimeType, let type = UTType(mimeType: mimeType), !type.isDynamic { return type.identifier }
        return UTType.data.identifier
    }
}

/// A file picked for sending, waiting for upload.
public struct ConversationPendingFile: Sendable, Hashable, Codable {
    public var data: Data
    public var info: ConversationFileInfo

    public init(data: Data, info: ConversationFileInfo) {
        self.data = data
        self.info = info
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
