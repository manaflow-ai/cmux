public import Foundation

/// `{sha256, byte_count, mime_type}` of a poster or preview in an upload `begin`.
public struct ConversationDerivedImageDeclaration: Encodable, Sendable, Hashable {
    public var sha256: String
    public var byteCount: Int
    public var mimeType: String

    public init(sha256: String, byteCount: Int, mimeType: String) {
        self.sha256 = sha256
        self.byteCount = byteCount
        self.mimeType = mimeType
    }

    enum CodingKeys: String, CodingKey {
        case sha256
        case byteCount = "byte_count"
        case mimeType = "mime_type"
    }
}

/// Step builders for the generated `conversation-attachment-upload` request.
extension ConversationAttachmentUploadRequest {
    /// Declares the file a later `chunk` sequence sends.
    public static func begin(conversation: String, attachment: ConversationAttachment) -> Self {
        var request = Self(op: "begin")
        request.conversation = conversation
        request.sha256 = attachment.hash
        request.byteCount = attachment.byteCount
        request.mimeType = attachment.mimeType
        request.name = attachment.name
        request.width = attachment.width
        request.height = attachment.height
        request.durationMs = attachment.durationMs
        request.poster = attachment.poster.map { ConversationDerivedImageDeclaration(sha256: $0.hash, byteCount: $0.byteCount, mimeType: $0.mimeType) }
        request.preview = attachment.preview.map { ConversationDerivedImageDeclaration(sha256: $0.hash, byteCount: $0.byteCount, mimeType: $0.mimeType) }
        return request
    }

    public static func chunk(upload: String, piece: ConversationAttachmentVariant, offset: Int, bytes: Data) -> Self {
        var request = Self(op: "chunk")
        request.upload = upload
        request.piece = piece
        request.offset = offset
        request.data = bytes.base64EncodedString()
        return request
    }

    public static func commit(upload: String) -> Self {
        var request = Self(op: "commit")
        request.upload = upload
        return request
    }

    public static func cancel(upload: String) -> Self {
        var request = Self(op: "cancel")
        request.upload = upload
        return request
    }
}
