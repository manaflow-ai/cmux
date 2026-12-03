import CmuxDomain
import UIKit

// How a picked photo and a picked file become a task's attachments, off the main actor.

/// A picked photo as an agent takes it: JPEG, its long side at most 2048 px (HEIC and others are
/// drawn again), small JPEG, PNG, GIF and WebP as they are.
enum NewTaskImageEncoder {
    static let longSide: CGFloat = 2048
    /// One photo's most bytes as picked; past it, it is drawn again (about 2 MB as base64).
    static let maxBytes = 1_500_000
    static let quality: CGFloat = 0.85

    @concurrent
    static func encode(_ data: Data) async -> NewTaskAttachment? {
        guard let image = UIImage(data: data) else { return nil }
        let size = image.size
        let scale = min(1, longSide / max(size.width, size.height, 1))
        // Anything else or larger is drawn again as JPEG, so six photos stay well inside one
        // message to the Mac.
        if scale == 1, data.count <= maxBytes, NewTaskAttachment(data: data).imageType != nil {
            return NewTaskAttachment(data: data)
        }
        let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let jpeg = UIGraphicsImageRenderer(size: target, format: format).jpegData(withCompressionQuality: quality) { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return NewTaskAttachment(data: jpeg)
    }

    /// A photo's small picture for the strip above the controls.
    @concurrent
    static func thumbnail(_ data: Data, side: CGFloat) async -> UIImage? {
        UIImage(data: data)?.preparingThumbnail(of: CGSize(width: side, height: side))
    }
}

/// Reads a picked file inside its security scope, refusing one past `NewTaskDraft.maxFileBytes`.
enum NewTaskFileReader {
    struct Refusal: Error { let message: String }

    @concurrent
    static func read(_ url: URL) async -> Result<NewTaskAttachment, Refusal> {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let name = url.lastPathComponent
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= NewTaskDraft.maxFileBytes else {
            return .failure(Refusal(message: "\(name) is larger than \(NewTaskDraft.maxFileBytes >> 20) MB."))
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count <= NewTaskDraft.maxFileBytes else {
            return .failure(Refusal(message: "Couldn't read \(name)."))
        }
        return .success(NewTaskAttachment(name: name, data: data))
    }
}
