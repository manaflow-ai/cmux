public import CmuxHomeCore
import Foundation

/// The localized inbox preview of an attachment-only message
/// (`InboxRow.previewAttachments`): "Photo", "2 photos", "Video",
/// "Voice message", "File". The owner sends no text for these.
public struct HomeAttachmentSummary {
    public init() {}
    public static func label(_ preview: AttachmentPreview) -> String {
        let n = max(1, preview.count)
        switch (preview.kind, n) {
        case (.photo, 1): return String(localized: "preview.photo", defaultValue: "Photo", bundle: HomeRenderLocalization.bundle)
        case (.photo, _): return String(localized: "preview.photos", defaultValue: "\(n) photos", bundle: HomeRenderLocalization.bundle)
        case (.video, 1): return String(localized: "preview.video", defaultValue: "Video", bundle: HomeRenderLocalization.bundle)
        case (.video, _): return String(localized: "preview.videos", defaultValue: "\(n) videos", bundle: HomeRenderLocalization.bundle)
        case (.audio, 1): return String(localized: "preview.audio", defaultValue: "Voice message", bundle: HomeRenderLocalization.bundle)
        case (.audio, _): return String(localized: "preview.audios", defaultValue: "\(n) voice messages", bundle: HomeRenderLocalization.bundle)
        case (.file, 1): return String(localized: "preview.file", defaultValue: "File", bundle: HomeRenderLocalization.bundle)
        case (.file, _): return String(localized: "preview.files", defaultValue: "\(n) files", bundle: HomeRenderLocalization.bundle)
        }
    }
}
