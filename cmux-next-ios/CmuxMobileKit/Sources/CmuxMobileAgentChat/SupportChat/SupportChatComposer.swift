#if os(iOS)
import CmuxMobileDesign
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The support chat's composer: the agent chat composer's own parts (``ChatComposerField``, its
/// metrics, glass card, `+` and send circle, ``AttachmentThumb``) without what only an agent
/// session has (models, modes, queue, slash commands, Stop, uploads to a Mac). Photos come from the
/// photo picker; PDFs and images from Files.
struct SupportChatComposer: View {
    @Binding var text: String
    @Binding var attachments: [SupportOutgoingAttachment]
    @Binding var focused: Bool
    var enabled = true
    let send: () -> Void
    /// A picked file that can't go (too large, unreadable): the screen shows it.
    let refuse: (String) -> Void

    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var photoItems: [PhotosPickerItem] = []

    /// The service's limits (`/v1/support/messages`): 3 attachments of at most 1.5 MB, images or PDF.
    static let maxAttachmentBytes = 1_572_864
    static let maxAttachments = 3

    /// The service takes no message without text: attachments go with a few words.
    private var hasContent: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !attachments.isEmpty { attachmentStrip }
            ChatComposerField(text: $text, placeholder: SupportChatCopy.placeholder, isFocused: $focused,
                              onSend: { if hasContent, enabled { send() } })
                .padding(.horizontal, ChatComposerMetrics.textInset)
                .padding(.top, ChatComposerMetrics.textTop)
                .padding(.bottom, ChatComposerMetrics.textBottom)
            HStack(spacing: 8) {
                plusMenu
                Spacer(minLength: 0)
                if hasContent { sendButton.transition(.scale(scale: 0.6).combined(with: .opacity)) }
            }
            .padding(.horizontal, ChatComposerMetrics.edge)
            .padding(.bottom, ChatComposerMetrics.edge)
            .animation(.cmuxMobileSnappy.unlessReduceMotion, value: hasContent)
        }
        .frame(minHeight: ChatComposerMetrics.draftHeight, alignment: .bottom)
        .fixedSize(horizontal: false, vertical: true)
        .cmuxMobileGlassEffect(.regular, in: .rect(cornerRadius: ChatComposerMetrics.cardRadius, style: .continuous))
        .padding(.horizontal, ChatComposerMetrics.sideMargin(keyboardUp: focused))
        .animation(.cmuxMobileSmooth.unlessReduceMotion, value: focused)
        .animation(.cmuxMobileSnappy.unlessReduceMotion, value: attachments)
        .disabled(!enabled)
        .lazyPhotosPicker(isPresented: $showPhotos, selection: $photoItems, maxSelectionCount: Self.maxAttachments, matching: .images)
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.pdf, .image], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { addFiles(urls) }
        }
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            photoItems = []
            Task { @MainActor in await addPhotos(items) }
        }
    }

    private var plusMenu: some View {
        Menu {
            Button { showPhotos = true } label: {
                Label(SupportChatCopy.photoLibrary, systemImage: "photo.on.rectangle")
            }
            Button { showFiles = true } label: {
                Label(SupportChatCopy.files, systemImage: "folder")
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: ChatComposerMetrics.plusSize, weight: .regular))
                .foregroundStyle(.primary)
                .frame(width: ChatComposerMetrics.target, height: ChatComposerMetrics.target)
                .contentShape(.rect)
        }
        // The `+` in the label's color, as in the agent composer, not the app's tint.
        .tint(.primary)
        .accessibilityLabel(SupportChatCopy.add)
        .accessibilityIdentifier("supportChat.composer.add")
    }

    private var sendButton: some View {
        Button {
            if hasContent { send() }
        } label: {
            Image(systemName: "arrow.up")
                .font(.system(size: ChatComposerMetrics.arrowSize, weight: .medium))
                .foregroundStyle(Color.cmuxMobileOnAccent)
                .frame(width: ChatComposerMetrics.sendCircle, height: ChatComposerMetrics.sendCircle)
                .cmuxMobilePressBackground(Color.cmuxMobileAccent, in: .circle)
                .padding((ChatComposerMetrics.target - ChatComposerMetrics.sendCircle) / 2)
                .contentShape(.circle)
        }
        .buttonStyle(.cmuxPressFillInLabel)
        .accessibilityLabel(SupportChatCopy.send)
        .accessibilityIdentifier("supportChat.composer.send")
    }

    private var attachmentStrip: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                // visible-only: at most 3 attachments per message (the service refuses more), so the strip never holds a long list.
                ForEach(attachments) { attachment in
                    AttachmentThumb(attachment: attachment.thumb, remove: {
                        attachments.removeAll { $0.id == attachment.id }
                    })
                    .transition(.scale(scale: 0.8).combined(with: .opacity))
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
        }
        .scrollIndicators(.hidden)
    }

    private func addPhotos(_ items: [PhotosPickerItem]) async {
        for item in items {
            guard attachments.count < Self.maxAttachments else { return refuse(SupportChatCopy.tooMany) }
            guard let picked = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: picked),
                  let data = Self.fittedJPEG(image) else {
                refuse(SupportChatCopy.unreadablePhoto)
                continue
            }
            // Every photo goes as a JPEG under the size limit, which every mail client shows.
            attachments.append(SupportOutgoingAttachment(name: "Photo \(attachments.count + 1).jpg", mime: "image/jpeg", data: data))
        }
    }

    private func addFiles(_ urls: [URL]) {
        for url in urls {
            guard attachments.count < Self.maxAttachments else { return refuse(SupportChatCopy.tooMany) }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
                refuse(SupportChatCopy.unreadableFile(url.lastPathComponent))
                continue
            }
            let name = url.lastPathComponent
            if let mime = Self.fileMIME(data), data.count <= Self.maxAttachmentBytes {
                attachments.append(SupportOutgoingAttachment(name: name, mime: mime, data: Data(data)))
            } else if let image = UIImage(data: data), let jpeg = Self.fittedJPEG(image) {
                // A large or unusual image (HEIC, TIFF) goes as a JPEG that fits.
                let base = (name as NSString).deletingPathExtension
                attachments.append(SupportOutgoingAttachment(name: base + ".jpg", mime: "image/jpeg", data: jpeg))
            } else {
                refuse(Self.fileMIME(data) == nil ? SupportChatCopy.unreadableFile(name) : SupportChatCopy.tooLarge)
            }
        }
    }

    /// The MIME type of PNG, JPEG, GIF or PDF bytes, by their signature (what the service checks);
    /// nil for anything else.
    static func fileMIME(_ data: Data) -> String? {
        let head = [UInt8](data.prefix(8))
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "image/png" }
        if head.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if head.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "image/gif" }
        if head.starts(with: [0x25, 0x50, 0x44, 0x46, 0x2D]) { return "application/pdf" }
        return nil
    }

    /// The image as a JPEG under ``maxAttachmentBytes``: its longest side at most 2048 pt, then
    /// smaller and lower quality until it fits. Nil if it never does.
    static func fittedJPEG(_ image: UIImage) -> Data? {
        var side: CGFloat = 2048
        for quality in [0.8, 0.7, 0.6, 0.5, 0.4] {
            let longest = max(image.size.width, image.size.height)
            let scale = longest > side ? side / longest : 1
            let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
            if let data = resized.jpegData(compressionQuality: quality), data.count <= maxAttachmentBytes { return data }
            side *= 0.75
        }
        return nil
    }
}

extension SupportOutgoingAttachment {
    /// The agent composer's chip for it (``AttachmentThumb``).
    var thumb: AgentAttachment {
        AgentAttachment(id: id, kind: isImage ? .image : .file, name: name, data: data, byteCount: data.count)
    }
}
#endif
