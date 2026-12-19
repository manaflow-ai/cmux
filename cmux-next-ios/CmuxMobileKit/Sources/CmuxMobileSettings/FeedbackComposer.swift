#if os(iOS)
import CmuxSpinner
import CmuxMobileDesign
import CmuxMobileModel
import Combine
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import UIKit

private let feedbackTheme = CmuxMobileTheme.standard

/// Owned by the Settings root, so scrolling a row offscreen or searching cannot
/// lose the draft, start a second send, or detach the request from its status.
@MainActor @Observable
final class FeedbackDraft {
    struct Submission: Identifiable {
        let id = UUID()
        let email: String
        let message: String
        let attachments: [FeedbackAttachment]
        let metadata: FeedbackAppMetadata
    }

    enum Status { case idle, sent, failed }

    var message = "" { didSet { if status != .idle { status = .idle } } }
    var replyEmail = "" { didSet { if status != .idle { status = .idle } } }
    var attachments: [FeedbackAttachment] = [] { didSet { if status != .idle { status = .idle } } }
    private(set) var pending: Submission?
    private(set) var status = Status.idle
    private(set) var uploadProgress: Double?

    static func isValid(message: String, email: String) -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.utf16.count <= FeedbackClient.messageLimit && FeedbackClient.isValidEmail(email)
    }

    static func attachmentError(for attachment: FeedbackAttachment, existing: [FeedbackAttachment]) -> String? {
        if existing.count >= FeedbackClient.maxAttachmentCount { return FeedbackStrings.tooManyAttachments }
        if !["image/gif", "image/heic", "image/heif", "image/jpeg", "image/png", "image/tiff", "image/webp",
             "video/mp4", "video/quicktime", "video/webm", "video/x-m4v"].contains(attachment.mimeType.lowercased()) {
            return FeedbackStrings.unsupportedAttachment
        }
        if attachment.data.count > FeedbackClient.maxAttachmentBytes { return FeedbackStrings.attachmentTooLarge }
        if existing.reduce(attachment.data.count, { $0 + $1.data.count }) > FeedbackClient.maxTotalAttachmentBytes {
            return FeedbackStrings.attachmentsTooLarge
        }
        return nil
    }

    func enqueue(email: String, metadata: FeedbackAppMetadata = .current()) {
        guard pending == nil, Self.isValid(message: message, email: email),
              attachments.count <= FeedbackClient.maxAttachmentCount,
              attachments.reduce(0, { $0 + $1.data.count }) <= FeedbackClient.maxTotalAttachmentBytes else { return }
        status = .idle
        uploadProgress = attachments.isEmpty ? nil : 0
        pending = Submission(email: email, message: message, attachments: attachments, metadata: metadata)
    }

    func submit(_ request: Submission, client: FeedbackClient = FeedbackClient()) async {
        guard pending?.id == request.id else { return }
        #if DEBUG && targetEnvironment(simulator)
        // Exercise the actual client with a controlled response, never email a UI-test draft.
        let mode = ProcessInfo.processInfo.environment["CMUX_MOBILE_FEEDBACK_DEMO"]
        if mode == "sending" { return } // Keep the fixture pending until the test closes the app.
        let client = mode == nil ? client : FeedbackClient(transport: { request in
            guard let url = request.url, let response = HTTPURLResponse(
                url: url, statusCode: mode == "success" ? 200 : 503, httpVersion: nil, headerFields: nil
            ) else { throw FeedbackSubmissionError.invalidResponse }
            return (Data(#"{"ok":true}"#.utf8), response)
        })
        #endif
        defer {
            if pending?.id == request.id {
                pending = nil
                uploadProgress = nil
            }
        }
        do {
            try await client.submit(email: request.email, message: request.message, metadata: request.metadata,
                                    attachments: request.attachments) { [weak self] progress in
                Task { @MainActor in
                    guard let self, self.pending?.id == request.id else { return }
                    self.uploadProgress = progress
                }
            }
            guard !Task.isCancelled, pending?.id == request.id, message == request.message else { return }
            message = ""
            attachments = []
            status = .sent
            feedbackTheme.haptics.success()
        } catch {
            guard !Task.isCancelled, pending?.id == request.id else { return }
            status = .failed
            feedbackTheme.haptics.error()
        }
    }
}

struct FeedbackComposer: View {
    @Binding var message: String
    @Binding var replyEmail: String
    @Binding var attachments: [FeedbackAttachment]
    let email: String?
    let metadata: FeedbackAppMetadata
    let sending: Bool
    let uploadProgress: Double?
    let result: FeedbackDraft.Status
    let enqueue: (String, FeedbackAppMetadata) -> Void
    let reveal: () -> Void
    @State private var focused = false
    @FocusState private var editingEmail: Bool
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var attachmentError: String?

    private var accountEmail: String? {
        guard let email = email?.trimmingCharacters(in: .whitespacesAndNewlines),
              FeedbackClient.isValidEmail(email) else { return nil }
        return email
    }

    private var replyTo: String { accountEmail ?? replyEmail.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var attachmentValidationError: String? {
        if let attachmentError { return attachmentError }
        if attachments.count > FeedbackClient.maxAttachmentCount { return FeedbackStrings.tooManyAttachments }
        if attachments.contains(where: { $0.data.count > FeedbackClient.maxAttachmentBytes }) { return FeedbackStrings.attachmentTooLarge }
        if attachments.reduce(0, { $0 + $1.data.count }) > FeedbackClient.maxTotalAttachmentBytes { return FeedbackStrings.attachmentsTooLarge }
        return nil
    }
    private var canSend: Bool {
        !sending && attachmentValidationError == nil && FeedbackDraft.isValid(message: message, email: replyTo)
    }

    private struct MetadataRow: Identifiable {
        let id: String
        let name: String
        let value: String
    }

    private var metadataRows: [MetadataRow] {
        [
            MetadataRow(id: "app-version", name: "App version", value: metadata.versionDisplay),
            MetadataRow(id: "app-build", name: "App build", value: metadata.appBuild.isEmpty ? "Unavailable" : metadata.appBuild),
            MetadataRow(id: "build-type", name: "Build type", value: metadata.buildType.isEmpty ? "Unavailable" : metadata.buildType),
            MetadataRow(id: "ios-version", name: "iOS version", value: metadata.osVersion.isEmpty ? "Unavailable" : metadata.osVersion),
            MetadataRow(id: "device-model", name: "Device model", value: metadata.deviceModel.isEmpty ? "Unavailable" : metadata.deviceModel),
            MetadataRow(id: "locale", name: "Locale", value: metadata.localeIdentifier.isEmpty ? "Unavailable" : metadata.localeIdentifier),
            MetadataRow(id: "paired-mac", name: "Paired Mac app version", value: metadata.pairedMacAppVersion.isEmpty ? "Unavailable" : metadata.pairedMacAppVersion),
            MetadataRow(id: "connection", name: "Connection state", value: metadata.connectionState.isEmpty ? "Not connected" : metadata.connectionState),
            MetadataRow(id: "errors", name: "Recent error codes", value: metadata.recentErrorCodes.isEmpty ? "None observed" : metadata.recentErrorCodes.joined(separator: ", ")),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if accountEmail == nil {
                TextField(FeedbackStrings.replyEmail, text: $replyEmail)
                    .disabled(sending)
                    .focused($editingEmail)
                    .textContentType(.emailAddress)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .background(feedbackTheme.colors.fill.color, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .accessibilityIdentifier("settings.feedback.email")
            }

            VStack(alignment: .leading, spacing: 0) {
                attachmentControls
                if !attachments.isEmpty { attachmentStrip }
                FeedbackComposerField(text: $message, placeholder: FeedbackStrings.placeholder,
                                      isFocused: $focused, onSend: send)
                    .disabled(sending)
                    .padding(.horizontal, FeedbackMetrics.textInset)
                    .padding(.top, FeedbackMetrics.textTop)
                    .padding(.bottom, FeedbackMetrics.textBottom)

                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    if sending, let uploadProgress, !attachments.isEmpty {
                        ProgressView(value: uploadProgress)
                            .progressViewStyle(.linear)
                            .frame(width: 76)
                            .accessibilityLabel(FeedbackStrings.uploading)
                            .accessibilityValue("\(Int((uploadProgress * 100).rounded()))%")
                    } else if sending {
                        CmuxSpinner(tint: feedbackTheme.colors.label2.color, role: .inline)
                            .controlSize(.small)
                            .accessibilityLabel(FeedbackStrings.sending)
                    }
                    sendButton
                }
                .padding(.horizontal, FeedbackMetrics.edge)
                .padding(.bottom, FeedbackMetrics.edge)
            }
            .frame(minHeight: FeedbackMetrics.draftHeight, alignment: .bottom)
            .fixedSize(horizontal: false, vertical: true)
            // The inset around the text and the empty space beside the arrow
            // are part of the field. Leave text selection and the button to UIKit.
            .background {
                Color.clear
                    .contentShape(.rect)
                    .onTapGesture { if !sending { focused = true } }
                    .accessibilityHidden(true)
            }
            .cmuxMobileGlassEffect(.regular, in: RoundedRectangle(cornerRadius: FeedbackMetrics.cardRadius, style: .continuous))

            status
                .padding(.horizontal, FeedbackMetrics.textInset)

            metadataDisclosure
                .padding(.horizontal, FeedbackMetrics.textInset)
        }
        .lazyPhotosPicker(isPresented: $showPhotos, selection: $photoItems, maxSelectionCount: FeedbackClient.maxAttachmentCount,
                          matching: .any(of: [.images, .videos]))
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.image, .movie], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            for url in urls { addFile(url) }
        }
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            Task { await loadPhotos(items) }
        }
        .onChange(of: attachments) { _, current in
            if current.isEmpty { attachmentError = nil }
        }
        #if DEBUG
        // UI-only fixtures make every attachment state reviewable on a simulator
        // without reading a real photo library or sending test content.
        .task {
            guard attachments.isEmpty else { return }
            switch ProcessInfo.processInfo.environment["CMUX_MOBILE_FEEDBACK_DEMO_ATTACH"] {
            case "1":
                attachments = [
                    FeedbackAttachment(data: UIImage(systemName: "photo")?.pngData() ?? Data([0x89, 0x50, 0x4E, 0x47]),
                                       fileName: "Photo.png", mimeType: "image/png"),
                    FeedbackAttachment(data: Data([0x00, 0x01, 0x02, 0x03]), fileName: "Screen recording.mov", mimeType: "video/quicktime"),
                    FeedbackAttachment(data: Data([0xFF, 0xD8, 0xFF]), fileName: "From Files.jpg", mimeType: "image/jpeg"),
                ]
            case "limit":
                attachments = [FeedbackAttachment(data: Data(repeating: 0, count: FeedbackClient.maxAttachmentBytes + 1),
                                                   fileName: "Too large.jpg", mimeType: "image/jpeg")]
            default:
                break
            }
        }
        #endif
        // List follows the caret alone. Keep the whole row, including the arrow,
        // visible when the keyboard changes the viewport or the draft grows.
        .onChange(of: focused || editingEmail) { _, editing in
            if editing { reveal() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
            if focused || editingEmail { reveal() }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { old, new in
            if focused && new > old { reveal() }
        }
    }

    private var sendButton: some View {
        Button(action: send) {
            Image(systemName: "arrow.up")
                .font(.system(size: FeedbackMetrics.arrowSize, weight: .medium))
                .foregroundStyle(canSend ? Color.cmuxMobileOnAccent : Color(uiColor: .tertiaryLabel))
                .frame(width: FeedbackMetrics.sendCircle, height: FeedbackMetrics.sendCircle)
                .cmuxMobilePressBackground(canSend ? Color.cmuxMobileAccent : Color.cmuxMobileFill, in: .circle)
                .padding((FeedbackMetrics.target - FeedbackMetrics.sendCircle) / 2)
                .contentShape(.circle)
        }
        .buttonStyle(.cmuxPressFillInLabel)
        .disabled(!canSend)
        .accessibilityLabel(FeedbackStrings.send)
        .accessibilityIdentifier("settings.feedback.send")
    }

    private var attachmentControls: some View {
        HStack(spacing: 8) {
            Button {
                showPhotos = true
            } label: {
                Label(FeedbackStrings.photos, systemImage: "photo.on.rectangle")
            }
            .accessibilityIdentifier("settings.feedback.photos")

            Button {
                showFiles = true
            } label: {
                Label(FeedbackStrings.files, systemImage: "paperclip")
            }
            .accessibilityIdentifier("settings.feedback.files")

            Spacer(minLength: 0)
                Text("\(attachments.count)/\(FeedbackClient.maxAttachmentCount)")
                .font(feedbackTheme.type.meta)
                .foregroundStyle(feedbackTheme.colors.label2)
                .accessibilityIdentifier("settings.feedback.attachmentCount")
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(feedbackTheme.colors.label2)
        .disabled(sending || attachments.count >= FeedbackClient.maxAttachmentCount)
        .padding(.horizontal, FeedbackMetrics.textInset)
        .padding(.top, 10)
    }

    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // visible-only: the server and UI cap this horizontal strip at 10 attachments.
                ForEach(attachments) { attachment in
                    FeedbackAttachmentChip(attachment: attachment) {
                        attachments.removeAll { $0.id == attachment.id }
                    }
                }
            }
            .padding(.horizontal, FeedbackMetrics.textInset)
            .padding(.top, 8)
        }
        .accessibilityIdentifier("settings.feedback.attachments")
    }

    private var metadataDisclosure: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 4) {
                Text(FeedbackStrings.metadataBody)
                    .font(feedbackTheme.type.meta)
                    .foregroundStyle(feedbackTheme.colors.label2)
                ForEach(metadataRows) { row in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(row.name).foregroundStyle(feedbackTheme.colors.label2)
                        Spacer(minLength: 8)
                        Text(row.value).multilineTextAlignment(.trailing)
                    }
                    .font(feedbackTheme.type.meta)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 2)
        } label: {
            Label(FeedbackStrings.metadataDisclosure, systemImage: "info.circle")
                .font(feedbackTheme.type.meta)
                .foregroundStyle(feedbackTheme.colors.label2)
        }
        .accessibilityIdentifier("settings.feedback.metadata")
    }

    private func addFile(_ url: URL) {
        let hasSecurityScope = url.startAccessingSecurityScopedResource()
        defer { if hasSecurityScope { url.stopAccessingSecurityScopedResource() } }
        do {
            let values = try url.resourceValues(forKeys: [.contentTypeKey, .fileSizeKey])
            if let fileSize = values.fileSize, fileSize > FeedbackClient.maxAttachmentBytes {
                attachmentError = FeedbackStrings.attachmentTooLarge
                return
            }
            if let fileSize = values.fileSize,
               attachments.reduce(fileSize, { $0 + $1.data.count }) > FeedbackClient.maxTotalAttachmentBytes {
                attachmentError = FeedbackStrings.attachmentsTooLarge
                return
            }
            let data = try Data(contentsOf: url)
            let mimeType = values.contentType?.preferredMIMEType ?? ""
            let attachment = FeedbackAttachment(data: data, fileName: url.lastPathComponent, mimeType: mimeType)
            if let error = FeedbackDraft.attachmentError(for: attachment, existing: attachments) {
                attachmentError = error
            } else {
                attachments.append(attachment)
                attachmentError = nil
            }
        } catch {
            attachmentError = FeedbackStrings.cannotReadAttachment
        }
    }

    private func loadPhotos(_ items: [PhotosPickerItem]) async {
        photoItems = []
        let remaining = max(0, FeedbackClient.maxAttachmentCount - attachments.count)
        for item in items.prefix(remaining) {
            guard let data = try? await item.loadTransferable(type: Data.self), !data.isEmpty else {
                attachmentError = FeedbackStrings.cannotReadAttachment
                continue
            }
            let type = item.supportedContentTypes.first(where: { $0.conforms(to: .movie) || $0.conforms(to: .image) })
            let mimeType = type?.preferredMIMEType ?? (type?.conforms(to: .movie) == true ? "video/quicktime" : "image/jpeg")
            let filename = type?.conforms(to: .movie) == true ? "Video-\(attachments.count + 1).mov" : "Photo-\(attachments.count + 1).jpg"
            let attachment = FeedbackAttachment(data: data, fileName: filename, mimeType: mimeType)
            if let error = FeedbackDraft.attachmentError(for: attachment, existing: attachments) {
                attachmentError = error
            } else {
                attachments.append(attachment)
                attachmentError = nil
            }
        }
    }

    @ViewBuilder private var status: some View {
        Group {
            if let attachmentValidationError {
                Text(attachmentValidationError).foregroundStyle(feedbackTheme.colors.danger.color)
            } else if message.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count > FeedbackClient.messageLimit {
                Text(FeedbackStrings.tooLong).foregroundStyle(feedbackTheme.colors.danger.color)
            } else if sending, !attachments.isEmpty {
                Text(FeedbackStrings.uploading)
            } else if sending {
                Text(FeedbackStrings.sending)
            } else {
                switch result {
                case .idle: Text(FeedbackStrings.footer)
                case .sent: Text(FeedbackStrings.sent).foregroundStyle(feedbackTheme.colors.success.color)
                case .failed: Text(FeedbackStrings.error).foregroundStyle(feedbackTheme.colors.danger.color)
                }
            }
        }
        .font(feedbackTheme.type.meta)
        .foregroundStyle(feedbackTheme.colors.label2)
        .accessibilityIdentifier("settings.feedback.status")
    }

    private func send() {
        guard canSend else { return }
        focused = false
        editingEmail = false
        enqueue(replyTo, metadata)
    }
}

enum FeedbackStrings {
    static let replyEmail = String(localized: "mobile.feedback.replyEmail", defaultValue: "Reply email", bundle: .module)
    static let placeholder = String(localized: "mobile.feedback.placeholder", defaultValue: "Tell us what you think", bundle: .module)
    static let footer = String(localized: "mobile.feedback.footer", defaultValue: "Your feedback is sent to cmux with this app’s version.", bundle: .module)
    static let sending = String(localized: "mobile.feedback.sending", defaultValue: "Sending…", bundle: .module)
    static let sent = String(localized: "mobile.feedback.sent", defaultValue: "Feedback sent. Thanks for helping improve cmux.", bundle: .module)
    static let error = String(localized: "mobile.feedback.error", defaultValue: "Couldn’t send feedback. Check your connection and try again.", bundle: .module)
    static let send = String(localized: "mobile.feedback.title", defaultValue: "Send feedback", bundle: .module)
    static let tooLong = String(localized: "mobile.feedback.tooLong", defaultValue: "Shorten your feedback to 4,000 characters or fewer.", bundle: .module)
    static let photos = String(localized: "mobile.feedback.photos", defaultValue: "Photos & videos", bundle: .module)
    static let files = String(localized: "mobile.feedback.files", defaultValue: "Files", bundle: .module)
    static let uploading = String(localized: "mobile.feedback.uploading", defaultValue: "Uploading attachments…", bundle: .module)
    static let metadataDisclosure = String(localized: "mobile.feedback.metadataDisclosure", defaultValue: "What’s included", bundle: .module)
    static let metadataBody = String(localized: "mobile.feedback.metadataBody", defaultValue: "Your cmux app version, build, device OS, and language are included to help us reproduce the issue. Photos and videos are sent only when you attach them.", bundle: .module)
    static let tooManyAttachments = String(localized: "mobile.feedback.tooManyAttachments", defaultValue: "Add up to 10 photos or videos.", bundle: .module)
    static let attachmentTooLarge = String(localized: "mobile.feedback.attachmentTooLarge", defaultValue: "Each attachment must be 4 MB or smaller.", bundle: .module)
    static let attachmentsTooLarge = String(localized: "mobile.feedback.attachmentsTooLarge", defaultValue: "Attachments must total 4 MB or less.", bundle: .module)
    static let unsupportedAttachment = String(localized: "mobile.feedback.unsupportedAttachment", defaultValue: "That file type can’t be attached. Choose an image or video.", bundle: .module)
    static let cannotReadAttachment = String(localized: "mobile.feedback.cannotReadAttachment", defaultValue: "Couldn’t read that attachment.", bundle: .module)
}

private struct FeedbackAttachmentChip: View {
    let attachment: FeedbackAttachment
    let remove: () -> Void

    private var preview: UIImage? { UIImage(data: attachment.data) }
    private var isVideo: Bool { attachment.mimeType.hasPrefix("video/") }

    var body: some View {
        HStack(spacing: 6) {
            Group {
                if let preview {
                    Image(uiImage: preview).resizable().scaledToFill()
                } else {
                    Image(systemName: isVideo ? "video.fill" : "doc.fill")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 34, height: 34)
            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            Text(attachment.fileName)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .frame(maxWidth: 104, alignment: .leading)

            Button(action: remove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(attachment.fileName)")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .background(feedbackTheme.colors.fill.color, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(attachment.fileName)
        .accessibilityIdentifier("settings.feedback.attachment.\(attachment.fileName)")
    }
}

private enum FeedbackMetrics {
    static let target: CGFloat = 44
    static let edge: CGFloat = 1
    static let draftHeight: CGFloat = 92
    static let cardRadius: CGFloat = 20
    static let textInset: CGFloat = 16
    static let textTop: CGFloat = 18
    static let textBottom: CGFloat = 8
    static let sendCircle: CGFloat = 32
    static let arrowSize: CGFloat = 16
}

private struct FeedbackComposerField: UIViewRepresentable {
    @Binding var text: String
    let placeholder: String
    @Binding var isFocused: Bool
    let onSend: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func makeUIView(context: Context) -> FeedbackComposerTextView {
        let view = FeedbackComposerTextView()
        view.delegate = context.coordinator
        view.onSend = { [weak coordinator = context.coordinator] in coordinator?.parent.onSend() }
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.textColor = .label
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.returnKeyType = .default
        view.text = text
        view.placeholder = placeholder
        view.accessibilityLabel = FeedbackStrings.send
        view.accessibilityIdentifier = "settings.feedback.field"
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.required, for: .vertical)
        return view
    }

    func updateUIView(_ view: FeedbackComposerTextView, context: Context) {
        context.coordinator.parent = self
        if view.isEditable != context.environment.isEnabled { view.isEditable = context.environment.isEnabled }
        if context.coordinator.lastTypeSize != dynamicTypeSize {
            context.coordinator.lastTypeSize = dynamicTypeSize
            view.font = .preferredFont(forTextStyle: .body)
            view.refreshPlaceholderFont()
            view.invalidateIntrinsicContentSize()
        }
        if view.text != text {
            view.text = text
            view.invalidateIntrinsicContentSize()
        }
        if view.placeholder != placeholder { view.placeholder = placeholder }
        if isFocused != view.isFirstResponder {
            Task { @MainActor [weak view, weak coordinator = context.coordinator] in
                guard let view, let focus = coordinator?.parent.isFocused else { return }
                if focus, !view.isFirstResponder {
                    if view.window == nil { view.focusWhenInWindow = true } else { view.becomeFirstResponder() }
                } else if !focus {
                    view.focusWhenInWindow = false
                    if view.isFirstResponder { view.resignFirstResponder() }
                }
            }
        }
    }

    static func dismantleUIView(_ view: FeedbackComposerTextView, coordinator: Coordinator) {
        guard coordinator.parent.isFocused else { return }
        let focus = coordinator.parent.$isFocused
        Task { @MainActor in if focus.wrappedValue { focus.wrappedValue = false } }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: FeedbackComposerTextView, context: Context) -> CGSize? {
        uiView.fittingSize(proposedWidth: proposal.width)
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: FeedbackComposerField
        var lastTypeSize: DynamicTypeSize?

        init(parent: FeedbackComposerField) { self.parent = parent }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            guard text == "\n", let view = textView as? ComposerReturnTextView else { return true }
            return view.returnShouldInsert(text)
        }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text
            (textView as? ComposerReturnTextView)?.updatePlaceholder()
            textView.invalidateIntrinsicContentSize()
            (textView as? ComposerReturnTextView)?.followCaret()
        }

        func textViewDidBeginEditing(_ textView: UITextView) { if !parent.isFocused { parent.isFocused = true } }
        func textViewDidEndEditing(_ textView: UITextView) { if parent.isFocused { parent.isFocused = false } }
    }
}

private final class FeedbackComposerTextView: ComposerReturnTextView {
    var focusWhenInWindow = false

    init() {
        super.init(policy: ComposerReturnPolicy(style: .chat, maxLines: ComposerFieldHeight.defaultMaxLines))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, focusWhenInWindow else { return }
        focusWhenInWindow = false
        becomeFirstResponder()
    }
}
#endif
