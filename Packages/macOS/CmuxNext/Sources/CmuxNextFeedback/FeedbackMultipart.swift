import Foundation

/// The `multipart/form-data` body the feedback route reads (`request.formData()`): text fields, then each image
/// as an `attachments` part, byte for byte what Classic's `FeedbackComposerClient` writes.
nonisolated struct FeedbackMultipart: Sendable {
    let boundary: String

    init(boundary: String = "Boundary-\(UUID().uuidString)") {
        self.boundary = boundary
    }

    var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    func body(fields: [(name: String, value: String)], attachments: [PreparedFeedbackAttachment]) -> Data {
        var body = Data()
        for field in fields {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(field.name)\"\r\n\r\n".utf8))
            body.append(Data(field.value.utf8))
            body.append(Data("\r\n".utf8))
        }
        for attachment in attachments {
            body.append(Data("--\(boundary)\r\n".utf8))
            let name = Self.fileName(attachment.fileName)
            body.append(Data("Content-Disposition: form-data; name=\"attachments\"; filename=\"\(name)\"\r\n".utf8))
            body.append(Data("Content-Type: \(attachment.mimeType)\r\n\r\n".utf8))
            body.append(attachment.data)
            body.append(Data("\r\n".utf8))
        }
        body.append(Data("--\(boundary)--\r\n".utf8))
        return body
    }

    /// The file name with what could close the quoted `filename` or start another header removed: quotes, and
    /// CR, LF and every other control character.
    static func fileName(_ name: String) -> String {
        name.components(separatedBy: .controlCharacters).joined().replacingOccurrences(of: "\"", with: "")
    }
}
