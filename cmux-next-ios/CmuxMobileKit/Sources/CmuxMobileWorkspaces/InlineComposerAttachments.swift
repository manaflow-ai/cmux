#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileModel
import CmuxSpinner
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private let theme = CmuxMobileTheme.standard

/// What the inline composer's attach menu adds to the draft (``WorkspaceCreator/taskDraft``'s
/// photos and files): photos (the library's, the camera's, the clipboard's) go to the agent as
/// images with the first message; videos from the library and files are uploaded to the chat's
/// folder on the Mac and named in it (``AgentTask``), as the chat composer sends a video. Aziz,
/// 2026-12-14: "attach things like files and images", "photos videos and files and camera".
/// The camera takes photos only: recording a video with its sound needs the microphone, which
/// the app doesn't ask for (no NSMicrophoneUsageDescription since 2026-12-03).
@MainActor
struct InlineComposerAttaching {
    let creator: WorkspaceCreator

    var photosFull: Bool { creator.taskDraft.images.count >= TaskDraft.imageLimit }
    var filesFull: Bool { creator.taskDraft.files.count >= TaskDraft.fileLimit }
    /// The library picker's most picks: the room left for photos and for videos (files) together.
    var libraryRoom: Int {
        max(1, TaskDraft.imageLimit - creator.taskDraft.images.count + TaskDraft.fileLimit - creator.taskDraft.files.count)
    }

    /// Picked photos and videos, up to their limits: a photo encoded as agents take one, a video
    /// read as a file (copied out of the picker, at most ``TaskDraft/maxFileBytes``). `loading`
    /// counts the ones still being read (send waits for them). Returns why the last one wasn't
    /// added.
    func addLibraryItems(_ items: [PhotosPickerItem], loading: Binding<Int>) async -> String? {
        var refusal: String?
        loading.wrappedValue += items.count
        for item in items {
            defer { loading.wrappedValue -= 1 }
            if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                guard !filesFull else { refusal = "A task takes up to \(TaskDraft.fileLimit) files and videos."; continue }
                guard let movie = try? await item.loadTransferable(type: PickedMovie.self) else {
                    refusal = "Couldn't read the video."
                    continue
                }
                let read = await TaskFileReader.read(movie.url)
                // The copy is read into the draft (or refused): it isn't needed after.
                try? FileManager.default.removeItem(at: movie.url.deletingLastPathComponent())
                switch read {
                case .success(let file) where !filesFull: creator.taskDraft.files.append(file)
                case .success: break
                case .failure(let reason): refusal = reason.message
                }
                continue
            }
            guard !photosFull else { refusal = "A task takes up to \(TaskDraft.imageLimit) photos."; continue }
            guard let data = try? await item.loadTransferable(type: Data.self),
                  let image = await TaskImageEncoder.encode(data),
                  !photosFull else { continue }
            creator.taskDraft.images.append(image)
        }
        return refusal
    }

    /// A photo the camera took, encoded as a picked one is.
    func addCameraPhoto(_ photo: UIImage, loading: Binding<Int>) async {
        guard !photosFull, let data = photo.jpegData(compressionQuality: 0.9) else { return }
        loading.wrappedValue += 1
        defer { loading.wrappedValue -= 1 }
        guard let image = await TaskImageEncoder.encode(data), !photosFull else { return }
        creator.taskDraft.images.append(image)
    }

    /// The pasteboard's images, encoded as picked photos are.
    func pastePhotos(loading: Binding<Int>) async {
        let room = TaskDraft.imageLimit - creator.taskDraft.images.count
        let datas = (UIPasteboard.general.images ?? []).prefix(max(0, room)).compactMap { $0.pngData() }
        loading.wrappedValue += datas.count
        for data in datas {
            defer { loading.wrappedValue -= 1 }
            guard let image = await TaskImageEncoder.encode(data),
                  creator.taskDraft.images.count < TaskDraft.imageLimit else { continue }
            creator.taskDraft.images.append(image)
        }
    }

    /// Picked files, each read inside its security scope off the main actor, up to the limit and
    /// size. Returns why the last one wasn't added (too large, unreadable, over the limit).
    func addFiles(_ urls: [URL], loading: Binding<Int>) async -> String? {
        var refusal: String?
        let room = TaskDraft.fileLimit - creator.taskDraft.files.count
        let picked = Array(urls.prefix(max(0, room)))
        loading.wrappedValue += picked.count
        for url in picked {
            defer { loading.wrappedValue -= 1 }
            switch await TaskFileReader.read(url) {
            case .success(let file):
                guard creator.taskDraft.files.count < TaskDraft.fileLimit else { continue }
                creator.taskDraft.files.append(file)
            case .failure(let reason):
                refusal = reason.message
            }
        }
        if urls.count > room { refusal = "A task takes up to \(TaskDraft.fileLimit) files and videos." }
        return refusal
    }
}

/// The attach menu's three pickers on the composer: the library (photos and videos), the camera
/// and Files. Each adds to the draft through ``InlineComposerAttaching``.
struct InlineComposerPickers: ViewModifier {
    let attaching: InlineComposerAttaching
    @Binding var photos: Bool
    @Binding var camera: Bool
    @Binding var files: Bool
    @Binding var loading: Int
    @Binding var refusal: String?
    @State private var photoItems: [PhotosPickerItem] = []

    func body(content: Content) -> some View {
        content
            .lazyPhotosPicker(isPresented: $photos, selection: $photoItems,
                              maxSelectionCount: attaching.libraryRoom, matching: .any(of: [.images, .videos]))
            .fullScreenCover(isPresented: $camera) {
                CameraPicker { photo in
                    // task-owner: the camera photo's encode.
                    Task { await attaching.addCameraPhoto(photo, loading: $loading) }
                }
                .ignoresSafeArea()
            }
            .fileImporter(isPresented: $files, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result else { return }
                // task-owner: the files' reads, for this pick only.
                Task { refusal = await attaching.addFiles(urls, loading: $loading) }
            }
            .onChange(of: photoItems) { _, items in
                guard !items.isEmpty else { return }
                photoItems = []
                // task-owner: the photos' and videos' reads, for this pick only.
                Task { refusal = await attaching.addLibraryItems(items, loading: $loading) }
            }
    }
}

/// The open card's strip of what the draft carries: photo thumbnails and file chips, each with
/// its remove button, and a placeholder for each one still loading. Scrolls sideways.
struct InlineComposerAttachmentStrip: View {
    @Bindable var creator: WorkspaceCreator
    let loading: Int
    let disabled: Bool

    /// A photo's side: tall enough to tell photos apart at a glance (Aziz, 2026-12-14, on the
    /// reference: "i like the height they use for the images").
    static let photoSide: CGFloat = 100
    /// A file chip's height: its type tile and two lines.
    static let fileHeight: CGFloat = 60
    static let corner: CGFloat = 16

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(creator.taskDraft.images) { image in
                    InlineComposerPhoto(image: image, disabled: disabled) {
                        creator.taskDraft.images.removeAll { $0.id == image.id }
                    }
                }
                ForEach(creator.taskDraft.files) { file in
                    InlineComposerFile(file: file, disabled: disabled) {
                        creator.taskDraft.files.removeAll { $0.id == file.id }
                    }
                }
                ForEach(0..<loading, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: Self.corner, style: .continuous)
                        .fill(Color.cmuxMobileFill)
                        .frame(width: Self.photoSide, height: Self.photoSide)
                        .overlay { CmuxSpinner() }
                        .accessibilityLabel("Adding attachment")
                }
            }
            .padding(.horizontal, 12)
        }
        .scrollClipDisabled()
        .accessibilityIdentifier("workspaces.inlineComposer.attachments")
    }
}

/// The remove glyph, drawn inside its attachment (never over the card's edge), a 44 pt target
/// around it. `onPhoto` puts it on a dark disc that reads over any photo.
private struct InlineComposerRemove: View {
    let label: String
    let disabled: Bool
    var onPhoto = false
    let action: () -> Void

    var body: some View {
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

/// One attached photo, its remove button inside its top corner.
struct InlineComposerPhoto: View {
    let image: TaskImage
    let disabled: Bool
    let remove: () -> Void
    @State private var thumbnail: UIImage?

    var body: some View {
        let side = InlineComposerAttachmentStrip.photoSide
        Group {
            if let thumbnail {
                Image(uiImage: thumbnail).resizable().scaledToFill()
            } else {
                Color.cmuxMobileFill
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: InlineComposerAttachmentStrip.corner, style: .continuous))
        .overlay(alignment: .topTrailing) {
            // 44 pt target, glyph 6 pt in from the corner.
            InlineComposerRemove(label: "Remove photo", disabled: disabled, onPhoto: true, action: remove)
                .padding(-5)
        }
        .task(id: image.id) { thumbnail = await Self.thumbnail(image.data) }
        // One element per photo (its remove button inside), so the id names the photo once.
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Photo")
        .accessibilityIdentifier("workspaces.inlineComposer.photo")
    }

    @concurrent
    static func thumbnail(_ data: Data) async -> UIImage? {
        UIImage(data: data)?.preparingThumbnail(of: CGSize(width: 300, height: 300))
    }
}

/// A file's kind as the strip draws it: a tile color, a glyph and a short label.
struct InlineComposerFileKind: Equatable {
    let color: Color
    let symbol: String
    let label: String

    init(name: String) {
        let ext = (name as NSString).pathExtension.lowercased()
        let label = ext.isEmpty ? "FILE" : String(ext.uppercased().prefix(4))
        switch ext {
        case "pdf":
            self.init(Color(red: 0.86, green: 0.24, blue: 0.22), "doc.richtext.fill", "PDF")
        case _ where AgentVideo.isVideoName(name):
            self.init(Color(red: 0.42, green: 0.36, blue: 0.90), "play.fill", label)
        case "png", "jpg", "jpeg", "heic", "gif", "webp", "tiff", "svg":
            self.init(Color(red: 0.16, green: 0.62, blue: 0.48), "photo.fill", label)
        case "csv", "xls", "xlsx", "numbers", "tsv":
            self.init(Color(red: 0.18, green: 0.58, blue: 0.30), "tablecells.fill", label)
        case "zip", "gz", "tar", "tgz", "7z", "rar", "xz":
            self.init(Color(red: 0.55, green: 0.47, blue: 0.38), "archivebox.fill", label)
        case "swift", "rs", "ts", "tsx", "js", "jsx", "py", "go", "rb", "c", "h", "cpp", "m", "java", "kt",
             "sh", "zsh", "json", "yaml", "yml", "toml", "html", "css", "sql", "zig":
            self.init(Color(red: 0.20, green: 0.45, blue: 0.92), "chevron.left.forwardslash.chevron.right", label)
        case "md", "txt", "rtf", "doc", "docx", "pages", "log":
            self.init(Color(red: 0.30, green: 0.52, blue: 0.86), "doc.text.fill", label)
        default:
            self.init(Color(red: 0.47, green: 0.49, blue: 0.54), "doc.fill", label)
        }
    }

    private init(_ color: Color, _ symbol: String, _ label: String) {
        self.color = color
        self.symbol = symbol
        self.label = label
    }
}

/// One attached file or video: its kind's tile, its name over its kind and size, and its remove
/// button inside the chip's trailing edge.
struct InlineComposerFile: View {
    let file: TaskFile
    let disabled: Bool
    let remove: () -> Void

    var body: some View {
        let kind = InlineComposerFileKind(name: file.name)
        HStack(spacing: 10) {
            InlineComposerFileTile(kind: kind)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name)
                    .font(theme.type.meta.weight(.semibold))
                    .foregroundStyle(theme.colors.label.color)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(kind.label) · \(Self.size(file.data.count))")
                    .font(.caption2)
                    .foregroundStyle(theme.colors.label2.color)
                    .lineLimit(1)
            }
            .frame(maxWidth: 140, alignment: .leading)
            InlineComposerRemove(label: "Remove \(file.name)", disabled: disabled, action: remove)
                .padding(.horizontal, -8)
        }
        .padding(.leading, 10)
        .padding(.trailing, 12)
        .frame(height: InlineComposerAttachmentStrip.fileHeight)
        .background(
            Color.cmuxMobileFill,
            in: RoundedRectangle(cornerRadius: InlineComposerAttachmentStrip.corner, style: .continuous)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspaces.inlineComposer.file")
    }

    static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

/// A file kind's tile: a rounded square in the kind's color, a white glyph over a short label.
struct InlineComposerFileTile: View {
    let kind: InlineComposerFileKind

    var body: some View {
        VStack(spacing: 1) {
            Image(systemName: kind.symbol)
                .font(.system(size: 14, weight: .semibold))
            Text(kind.label)
                .font(.system(size: 8, weight: .heavy, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .foregroundStyle(.white)
        .frame(width: 40, height: 40)
        .background(
            kind.color.gradient,
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .accessibilityHidden(true)
    }
}

/// Reads a picked file: off the main actor, inside its security scope, refusing one past
/// `TaskDraft.maxFileBytes`.
struct TaskFileReader {
    struct Refusal: Error { let message: String }

    @concurrent
    static func read(_ url: URL) async -> Result<TaskFile, Refusal> {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let name = url.lastPathComponent
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= TaskDraft.maxFileBytes else {
            return .failure(Refusal(message: "\(name) is larger than \(TaskDraft.maxFileBytes >> 20) MB."))
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count <= TaskDraft.maxFileBytes else {
            return .failure(Refusal(message: "Couldn't read \(name)."))
        }
        return .success(TaskFile(name: name, data: data))
    }
}

/// A picked photo as an agent takes it: JPEG, its long side at most 2048 px (HEIC and others
/// re-encoded), drawn off the main thread.
struct TaskImageEncoder {
    static let longSide: CGFloat = 2048
    /// One photo's most bytes as picked; past it, it is re-encoded (about 2 MB as base64).
    static let maxBytes = 1_500_000

    @concurrent
    static func encode(_ data: Data) async -> TaskImage? {
        guard let image = UIImage(data: data) else { return nil }
        let size = image.size
        let scale = min(1, longSide / max(size.width, size.height, 1))
        // Small JPEG/PNG/GIF/WebP go as they are; anything else or larger is drawn again as JPEG,
        // so six photos stay well inside one message to the Mac.
        if scale == 1, data.count <= maxBytes, TaskImage(data: data).mimeType != nil { return TaskImage(data: data) }
        let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let jpeg = UIGraphicsImageRenderer(size: target, format: format).jpegData(withCompressionQuality: 0.85) { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return TaskImage(data: jpeg)
    }
}
#endif
