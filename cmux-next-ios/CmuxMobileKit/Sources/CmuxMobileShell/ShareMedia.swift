#if canImport(UIKit)
import CmuxConversationCore
import CmuxMobileAgentChat
import CmuxMobileTerminal
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A shared photo as each destination takes it. Agents and Chief take PNG, JPEG, GIF and WebP; a
/// photo from the camera is HEIC, and a 48 MP one is large inside a prompt. So a photo of another
/// type, or over `maxPixels` on its long side, or over `maxBytes`, is drawn again as a JPEG at
/// most `maxPixels` long (ImageIO, its orientation applied); any other goes as it is.
enum ShareMedia {
    static let maxPixels = 2560
    static let maxBytes = 6 << 20

    struct Image: Equatable {
        var data: Data
        var width: Int
        var height: Int
        var mimeType: String
        var fileExtension: String
    }

    /// `url`'s photo as it is sent, off the main thread; nil when it is not a readable image.
    static func image(at url: URL) async -> Image? {
        await Task.detached(priority: .userInitiated) { prepare(url) }.value
    }

    nonisolated static func prepare(_ url: URL) -> Image? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        var width = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        var height = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        if orientation >= 5 { swap(&width, &height) }
        let type = (CGImageSourceGetType(source) as String?).flatMap(UTType.init)
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? .max
        let kept: (String, String)? = switch type {
        case UTType.png?: ("image/png", "png")
        case UTType.jpeg?: ("image/jpeg", "jpg")
        case UTType.gif?: ("image/gif", "gif")
        case UTType.webP?: ("image/webp", "webp")
        default: nil
        }
        if let kept, max(width, height) <= maxPixels, bytes <= maxBytes, orientation == 1,
           let data = try? Data(contentsOf: url) {
            return Image(data: data, width: width, height: height, mimeType: kept.0, fileExtension: kept.1)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(maxPixels, max(width, height, 1)),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return Image(data: out as Data, width: image.width, height: image.height, mimeType: "image/jpeg", fileExtension: "jpg")
    }

    static func composeImage(at url: URL) async -> ConversationComposeImage? {
        guard let image = await image(at: url) else { return nil }
        return ConversationComposeImage(data: image.data, width: image.width, height: image.height, mimeType: image.mimeType)
    }

    /// An agent prompt's image: the name keeps the person's, with the extension of what is sent.
    static func agentImage(at url: URL, name: String) async -> AgentAttachment? {
        guard let image = await image(at: url) else { return nil }
        let base = (name as NSString).deletingPathExtension
        return AgentAttachment(kind: .image, name: "\(base.isEmpty ? "Photo" : base).\(image.fileExtension)", data: image.data)
    }

    /// What a terminal gets, then Return (Aziz, 2026-12-21: a share to a terminal is submitted, to
    /// the agent CLI running there or as the shell's command): the message, then the files' quoted
    /// paths on the Mac, so a command reads as typed (`cat 'Crash report.pdf'`) and an agent's
    /// prompt names its files after it.
    static func terminalSend(paths: [String], text: String) -> (line: String, submit: Bool) {
        (terminalLine(paths: paths, text: text), true)
    }

    static func terminalLine(paths: [String], text: String) -> String {
        let quoted = paths.map(ComposerSubmit.shellQuoted).joined(separator: " ")
        return [text.trimmingCharacters(in: .whitespacesAndNewlines), quoted].filter { !$0.isEmpty }.joined(separator: " ")
    }
}
#endif
