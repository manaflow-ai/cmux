import Foundation

/// User-facing strings of attachment rows (Resources/Localizable.xcstrings).
/// Nonisolated: file chips are laid out on the main actor and drawn off it.
enum AttachmentStrings {
    static var kindPDF: String { String(localized: "attachment.kind.pdf", defaultValue: "PDF Document", bundle: HomeRenderLocalization.bundle) }
    static var kindArchive: String { String(localized: "attachment.kind.archive", defaultValue: "Archive", bundle: HomeRenderLocalization.bundle) }
    static var kindImage: String { String(localized: "attachment.kind.image", defaultValue: "Image", bundle: HomeRenderLocalization.bundle) }
    static var kindVideo: String { String(localized: "attachment.kind.video", defaultValue: "Video", bundle: HomeRenderLocalization.bundle) }
    static var kindAudio: String { String(localized: "attachment.kind.audio", defaultValue: "Audio", bundle: HomeRenderLocalization.bundle) }
    static var kindText: String { String(localized: "attachment.kind.text", defaultValue: "Text Document", bundle: HomeRenderLocalization.bundle) }
    static var kindDocument: String { String(localized: "attachment.kind.document", defaultValue: "Document", bundle: HomeRenderLocalization.bundle) }

    /// VoiceOver label of an image bubble: "Photo, beach.jpg".
    static func photo(_ name: String) -> String {
        String(format: String(localized: "ax.attachment.photo", defaultValue: "Photo, %@", bundle: HomeRenderLocalization.bundle), name)
    }

    /// VoiceOver label of a video bubble: "Video, demo.mov".
    static func video(_ name: String) -> String {
        String(format: String(localized: "ax.attachment.video", defaultValue: "Video, %@", bundle: HomeRenderLocalization.bundle), name)
    }

    /// VoiceOver label of a file chip: "report.pdf, PDF Document, 1.2 MB".
    static func file(name: String, kind: String, size: String) -> String {
        String(format: String(localized: "ax.attachment.file", defaultValue: "%1$@, %2$@, %3$@", bundle: HomeRenderLocalization.bundle), name, kind, size)
    }
}
