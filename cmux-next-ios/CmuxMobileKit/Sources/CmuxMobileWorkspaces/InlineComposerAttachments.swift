#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileModel
import CmuxSpinner
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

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
            ComposerAttachmentRemove(label: "Remove photo", disabled: disabled, onPhoto: true, action: remove)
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

/// One attached file or video: the chat composer's chip (``ComposerFileChip``: its kind's tile, its
/// name over its kind and size, its remove button inside the chip's trailing edge), so a file reads
/// the same here, in the chat's composer and in its sent bubble.
struct InlineComposerFile: View {
    let file: TaskFile
    let disabled: Bool
    let remove: () -> Void

    var body: some View {
        ComposerFileChip(name: file.name, byteCount: file.data.count, disabled: disabled, remove: remove)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("workspaces.inlineComposer.file")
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
