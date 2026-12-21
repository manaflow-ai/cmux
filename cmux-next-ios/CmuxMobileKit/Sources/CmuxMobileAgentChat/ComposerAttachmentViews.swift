#if os(iOS)
import CmuxMobileArtifacts
import CmuxMobileDesign
import CmuxMobileTransport
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// A file's kind as a composer draws it: a tile color, a glyph and a short label ("PDF", "SWIFT").
/// Shared by the Workspaces list's inline composer and the chat's composer and sent bubbles, so a
/// file reads the same before and after it is sent (Aziz, 2026-12-15: "the media preview
/// presentation with the nice pdf labels" in the chat too).
public struct ComposerFileKind: Equatable, Sendable {
    /// What the tile is colored and drawn as, apart from its label (testable without colors).
    public enum Family: String, Equatable, Sendable {
        case pdf, video, image, sheet, archive, code, text, other
    }

    public let family: Family
    public let label: String

    public init(name: String) {
        let ext = (name as NSString).pathExtension.lowercased()
        let label = ext.isEmpty ? "FILE" : String(ext.uppercased().prefix(4))
        switch ext {
        case "pdf":
            self.init(.pdf, "PDF")
        case _ where AgentVideo.isVideoName(name):
            self.init(.video, label)
        case "png", "jpg", "jpeg", "heic", "gif", "webp", "tiff", "svg":
            self.init(.image, label)
        case "csv", "xls", "xlsx", "numbers", "tsv":
            self.init(.sheet, label)
        case "zip", "gz", "tar", "tgz", "7z", "rar", "xz":
            self.init(.archive, label)
        case "swift", "rs", "ts", "tsx", "js", "jsx", "py", "go", "rb", "c", "h", "cpp", "m", "java", "kt",
             "sh", "zsh", "json", "yaml", "yml", "toml", "html", "css", "sql", "zig":
            self.init(.code, label)
        case "md", "txt", "rtf", "doc", "docx", "pages", "log":
            self.init(.text, label)
        default:
            self.init(.other, label)
        }
    }

    private init(_ family: Family, _ label: String) {
        self.family = family
        self.label = label
    }

    public var symbol: String {
        switch family {
        case .pdf: "doc.richtext.fill"
        case .video: "play.fill"
        case .image: "photo.fill"
        case .sheet: "tablecells.fill"
        case .archive: "archivebox.fill"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .text: "doc.text.fill"
        case .other: "doc.fill"
        }
    }

    public var color: Color {
        switch family {
        case .pdf: Color(red: 0.86, green: 0.24, blue: 0.22)
        case .video: Color(red: 0.42, green: 0.36, blue: 0.90)
        case .image: Color(red: 0.16, green: 0.62, blue: 0.48)
        case .sheet: Color(red: 0.18, green: 0.58, blue: 0.30)
        case .archive: Color(red: 0.55, green: 0.47, blue: 0.38)
        case .code: Color(red: 0.20, green: 0.45, blue: 0.92)
        case .text: Color(red: 0.30, green: 0.52, blue: 0.86)
        case .other: Color(red: 0.47, green: 0.49, blue: 0.54)
        }
    }

    /// The chip's second line: "PDF · 1.2 MB", or the kind alone when the size is unknown.
    public static func caption(kind: ComposerFileKind, byteCount: Int?) -> String {
        guard let byteCount else { return kind.label }
        return "\(kind.label) · \(ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file))"
    }
}

/// A file kind's tile: a rounded square in the kind's color, a white glyph over a short label.
public struct ComposerFileTile: View {
    let kind: ComposerFileKind

    public init(kind: ComposerFileKind) { self.kind = kind }

    public var body: some View {
        VStack(spacing: 1) {
            Image(systemName: kind.symbol)
                .font(.system(size: 14, weight: .semibold))
            Text(verbatim: kind.label)
                .font(.system(size: 8, weight: .heavy, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .foregroundStyle(.white)
        .frame(width: 40, height: 40)
        .background(kind.color.gradient, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityHidden(true)
    }
}

/// The remove glyph, drawn inside its attachment (never over the card's edge), a 44 pt target
/// around it. `onPhoto` puts it on a dark disc that reads over any photo.
public struct ComposerAttachmentRemove: View {
    let label: String
    let disabled: Bool
    let onPhoto: Bool
    let action: () -> Void

    public init(label: String, disabled: Bool = false, onPhoto: Bool = false, action: @escaping () -> Void) {
        self.label = label
        self.disabled = disabled
        self.onPhoto = onPhoto
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(onPhoto ? Color.white : theme.colors.label2.color)
                .frame(width: 22, height: 22)
                .background(
                    onPhoto ? AnyShapeStyle(.black.opacity(0.55)) : AnyShapeStyle(theme.colors.label3.color.opacity(0.35)),
                    in: Circle()
                )
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.cmuxPressFill)
        .disabled(disabled)
        .accessibilityLabel(label)
    }
}

/// One attached file: its kind's tile, its name over its kind and size, and (in a composer) its
/// remove button inside the chip's trailing edge. A sent file passes no `remove`.
public struct ComposerFileChip: View {
    public static let height: CGFloat = 60
    public static let corner: CGFloat = 16

    let name: String
    let byteCount: Int?
    let disabled: Bool
    let remove: (() -> Void)?
    /// Its upload to the Mac (the chat composer's, ``AttachmentUploads``): the ring takes the kind
    /// tile's place and the caption says how far it got; the name and remove button stay.
    let upload: AttachmentUploadPhase?
    let cancel: () -> Void
    let retry: () -> Void

    public init(name: String, byteCount: Int?, disabled: Bool = false, remove: (() -> Void)? = nil,
                upload: AttachmentUploadPhase? = nil, cancel: @escaping () -> Void = {}, retry: @escaping () -> Void = {}) {
        self.name = name
        self.byteCount = byteCount
        self.disabled = disabled
        self.remove = remove
        self.upload = upload
        self.cancel = cancel
        self.retry = retry
    }

    private var failed: Bool {
        if case .failed = upload { true } else { false }
    }

    private var uploading: Bool {
        switch upload {
        case .uploading?, .waiting?, .failed?, .cancelled?: true
        case .done?, nil: false
        }
    }

    public var body: some View {
        let kind = ComposerFileKind(name: name)
        HStack(spacing: 10) {
            ComposerFileTile(kind: kind)
                .attachmentUpload(upload, cornerRadius: 8, blursContent: false, cancel: cancel, retry: retry)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name)
                    .font(theme.type.meta.weight(.semibold))
                    .foregroundStyle(theme.colors.label.color)
                    .lineLimit(1)
                    .truncationMode(.middle)
                // One line in every phase: the chip's size never changes.
                // An upload under way says how far it got; done (or none), the kind and size.
                Text(verbatim: uploading ? AttachmentUploadText.detail(upload, byteCount: byteCount) ?? ""
                    : ComposerFileKind.caption(kind: kind, byteCount: byteCount))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(failed ? AnyShapeStyle(Color.red) : AnyShapeStyle(theme.colors.label2.color))
                    .lineLimit(1)
                    .contentTransition(.numericText())
            }
            .frame(maxWidth: 140, alignment: .leading)
            if let remove {
                ComposerAttachmentRemove(label: String(localized: "mobile.agentChat.attachment.removeNamed", defaultValue: "Remove \(name)", bundle: .module),
                                         disabled: disabled, action: remove)
                    .padding(.horizontal, -8)
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, remove == nil ? 14 : 12)
        .frame(height: Self.height)
        .background(Color.cmuxMobileFill, in: RoundedRectangle(cornerRadius: Self.corner, style: .continuous))
    }
}
#endif
