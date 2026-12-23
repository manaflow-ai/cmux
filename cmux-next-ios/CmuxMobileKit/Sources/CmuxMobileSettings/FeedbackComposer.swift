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

    #if DEBUG && targetEnvironment(simulator)
    init() {
        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_MOBILE_FEEDBACK_DEMO"] != nil else { return }
        if env["CMUX_MOBILE_FEEDBACK_DEMO_ATTACH"] == "1" {
            let image = UIGraphicsImageRenderer(size: CGSize(width: 48, height: 48)).image { ctx in
                UIColor.systemBlue.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 48, height: 48))
                UIImage(systemName: "photo")?.withTintColor(.white, renderingMode: .alwaysOriginal)
                    .draw(in: CGRect(x: 8, y: 10, width: 32, height: 28))
            }.pngData() ?? Data()
            attachments = [
                FeedbackAttachment(data: image, fileName: "Photo.png", mimeType: "image/png"),
                FeedbackAttachment(data: Data([0, 1]), fileName: "Clip.mov", mimeType: "video/quicktime"),
                FeedbackAttachment(data: image, fileName: "Files.png", mimeType: "image/png"),
            ]
        }
        if env["CMUX_MOBILE_FEEDBACK_DEMO_ATTACH"] == "limit" { message = "My screen recording is too large." }
        if env["CMUX_MOBILE_FEEDBACK_DEMO_ATTACH"] == "combined" { message = "Could I pin a workspace?" }
        if env["CMUX_MOBILE_FEEDBACK_DEMO_ATTACH"] == "long" { message = String(String(repeating: "Please keep the last tab selected. ", count: 400).prefix(12_001)) }
    }
    #endif

    func enqueue(email: String, metadata: FeedbackAppMetadata = .current()) {
        guard pending == nil, Self.isValid(message: message, email: email),
              (try? FeedbackClient.validate(attachments)) != nil else { return }
        status = .idle
        uploadProgress = attachments.isEmpty ? nil : 0
        pending = Submission(email: email, message: message, attachments: attachments, metadata: metadata)
    }

    func submit(_ request: Submission, client: FeedbackClient = FeedbackClient()) async {
        guard pending?.id == request.id else { return }
        #if DEBUG && targetEnvironment(simulator)
        // Exercise the actual client with a controlled response, never email a UI-test draft.
        let mode = ProcessInfo.processInfo.environment["CMUX_MOBILE_FEEDBACK_DEMO"]
        if mode == "sending" {
            if !request.attachments.isEmpty { uploadProgress = 0.58 }
            return
        }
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
                    if let previous = self.uploadProgress { self.uploadProgress = max(previous, progress) }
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
    @State private var importing = false
    @State private var showingMetadata = false

    private var accountEmail: String? {
        guard let email = email?.trimmingCharacters(in: .whitespacesAndNewlines),
              FeedbackClient.isValidEmail(email) else { return nil }
        return email
    }

    private var replyTo: String { accountEmail ?? replyEmail.trimmingCharacters(in: .whitespacesAndNewlines) }
    // A failed import never adds the rejected batch to the draft.
    private var canSend: Bool {
        !sending && !importing && FeedbackDraft.isValid(message: message, email: replyTo)
    }

    private struct MetadataRow: Identifiable {
        let id: String
        let name: String
        let value: String
    }

    private var metadataRows: [MetadataRow] {
        let unavailable = String(localized: "mobile.feedback.meta.unavailable", defaultValue: "Unavailable", bundle: .module)
        let none = String(localized: "mobile.feedback.meta.none", defaultValue: "None", bundle: .module)
        return [
            MetadataRow(id: "app-version", name: String(localized: "mobile.feedback.meta.version", defaultValue: "App version", bundle: .module), value: metadata.appVersion),
            MetadataRow(id: "app-build", name: String(localized: "mobile.feedback.meta.build", defaultValue: "App build", bundle: .module), value: metadata.appBuild.isEmpty ? unavailable : metadata.appBuild),
            MetadataRow(id: "bundle", name: String(localized: "mobile.feedback.meta.bundle", defaultValue: "Bundle ID", bundle: .module), value: metadata.bundleIdentifier),
            MetadataRow(id: "build-type", name: String(localized: "mobile.feedback.meta.channel", defaultValue: "Build type", bundle: .module), value: metadata.buildType.isEmpty ? unavailable : metadata.buildType),
            MetadataRow(id: "ios-version", name: String(localized: "mobile.feedback.meta.os", defaultValue: "iOS version", bundle: .module), value: metadata.osVersion.isEmpty ? unavailable : metadata.osVersion),
            MetadataRow(id: "device-model", name: String(localized: "mobile.feedback.meta.model", defaultValue: "Device model", bundle: .module), value: metadata.deviceModel.isEmpty ? unavailable : metadata.deviceModel),
            MetadataRow(id: "locale", name: String(localized: "mobile.feedback.meta.locale", defaultValue: "Locale", bundle: .module), value: metadata.localeIdentifier.isEmpty ? unavailable : metadata.localeIdentifier),
            MetadataRow(id: "paired-mac", name: String(localized: "mobile.feedback.meta.mac", defaultValue: "Paired Mac app version", bundle: .module), value: metadata.pairedMacAppVersion.isEmpty ? unavailable : metadata.pairedMacAppVersion),
            MetadataRow(id: "connection", name: String(localized: "mobile.feedback.meta.connection", defaultValue: "Connection state", bundle: .module), value: metadata.connectionState.isEmpty ? unavailable : metadata.connectionState),
            MetadataRow(id: "errors", name: String(localized: "mobile.feedback.meta.errors", defaultValue: "Recent error codes", bundle: .module), value: metadata.recentErrorCodes.isEmpty ? none : metadata.recentErrorCodes.joined(separator: ", ")),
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
                if !attachments.isEmpty { attachmentStrip }
                FeedbackComposerField(text: $message, placeholder: FeedbackStrings.placeholder,
                                      isFocused: $focused, onSend: send)
                    .disabled(sending)
                    .padding(.horizontal, FeedbackMetrics.textInset)
                    .padding(.top, FeedbackMetrics.textTop)
                    .padding(.bottom, FeedbackMetrics.textBottom)

                HStack(spacing: 0) {
                    attachmentControls
                    Spacer(minLength: 0)
                    if sending, let uploadProgress, !attachments.isEmpty {
                        ProgressView(value: uploadProgress)
                            .progressViewStyle(.linear)
                            .frame(width: 76)
                            .accessibilityIdentifier("settings.feedback.progress")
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
            // Keep a one-point breathing room inside the List row. iOS 26's glass renderer
            // rasterizes the edge outside the host view's bounds, so a shape that touches the
            // row edge loses its anti-aliased side pixels and looks clipped. The row itself
            // remains full-width and aligned with the neighboring Settings cards.
            .cmuxMobileGlassEffect(.regular, in: RoundedRectangle(cornerRadius: FeedbackMetrics.cardRadius, style: .continuous))
            .padding(.horizontal, FeedbackMetrics.edgeBuffer)

            status
                .padding(.horizontal, FeedbackMetrics.textInset)

            metadataDisclosure
                .padding(.horizontal, FeedbackMetrics.textInset)
        }
        // Keep the picker presentation attached to the composer itself. The lazy background
        // modifier is safe for the workspace composers, but a Settings List can recycle that
        // background while the system Photos sheet is being presented, which leaves PhotosUI
        // holding a dead presentation host on iOS 27.2. The native modifier keeps a stable host.
        .photosPicker(isPresented: $showPhotos, selection: $photoItems,
                      maxSelectionCount: max(1, FeedbackClient.maxAttachmentCount - attachments.count),
                      matching: .any(of: [.images, .videos]), preferredItemEncoding: .current)
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.image, .movie], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            importSelection(urls) { url in try await FeedbackMedia.file(url) }
        }
        .onChange(of: message) { attachmentError = nil }
        .onChange(of: replyEmail) { attachmentError = nil }
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            photoItems = []
            importSelection(items) { item in
                guard let media = try await item.loadTransferable(type: FeedbackMedia.self) else {
                    throw CocoaError(.fileReadUnknown)
                }
                return media
            }
        }
        #if DEBUG && targetEnvironment(simulator)
        .onAppear {
            let env = ProcessInfo.processInfo.environment
            guard env["CMUX_MOBILE_FEEDBACK_DEMO"] != nil else { return }
            switch env["CMUX_MOBILE_FEEDBACK_DEMO_ATTACH"] {
            case "limit": attachmentError = FeedbackStrings.attachmentTooLarge
            case "combined": attachmentError = FeedbackStrings.attachmentsTooLarge
            default: break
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
        HStack(spacing: 0) {
            // Match the workspace composer. One paperclip opens the attachment choices instead
            // of putting separate Photos and Files controls in the composer row.
            Menu {
                Button(FeedbackStrings.photos, systemImage: "photo.on.rectangle") { showPhotos = true }
                    .accessibilityIdentifier("settings.feedback.photos")
                Button(FeedbackStrings.files, systemImage: "paperclip") { showFiles = true }
                    .accessibilityIdentifier("settings.feedback.files")
            } label: {
                Image(systemName: "paperclip")
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .accessibilityLabel(FeedbackStrings.attachments)
            .accessibilityIdentifier("settings.feedback.attach")
            if importing {
                CmuxSpinner(tint: feedbackTheme.colors.label2.color, role: .inline)
            } else if !attachments.isEmpty {
                Text("\(attachments.count)/\(FeedbackClient.maxAttachmentCount)")
                    .font(feedbackTheme.type.meta)
                    .accessibilityIdentifier("settings.feedback.attachmentCount")
            }
        }
        .foregroundStyle(feedbackTheme.colors.label2)
        .disabled(sending || importing || attachments.count >= FeedbackClient.maxAttachmentCount)
        .padding(.leading, 4)
    }

    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // visible-only: the server and UI cap this horizontal strip at 10 attachments.
                ForEach(attachments) { attachment in
                    FeedbackAttachmentChip(attachment: attachment) {
                        attachmentError = nil
                        attachments.removeAll { $0.id == attachment.id }
                    }
                }
            }
            .padding(.horizontal, FeedbackMetrics.textInset)
            .padding(.top, 8)
        }
        .disabled(sending || importing)
        .accessibilityIdentifier("settings.feedback.attachments")
    }

    private var metadataDisclosure: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { showingMetadata.toggle() } label: {
                HStack(spacing: 5) {
                    Label(FeedbackStrings.metadataDisclosure, systemImage: "info.circle")
                    Image(systemName: showingMetadata ? "chevron.up" : "chevron.down")
                }
                .font(feedbackTheme.type.meta)
                .foregroundStyle(feedbackTheme.colors.label2)
                .frame(minHeight: 32)
                .contentShape(.rect)
            }
            .buttonStyle(.cmuxPressFill)
            .accessibilityIdentifier("settings.feedback.metadata")
            if showingMetadata {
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
        }
    }

    // Validate the whole batch before changing the draft so a rejected selection is safe to retry.
    private func importSelection<Item>(_ items: [Item], load: @escaping @MainActor (Item) async throws -> FeedbackMedia) {
        guard !sending, !importing, !items.isEmpty else { return }
        guard attachments.count + items.count <= FeedbackClient.maxAttachmentCount else {
            attachmentError = FeedbackStrings.tooManyAttachments
            return
        }
        importing = true
        attachmentError = nil
        Task { @MainActor in
            defer { importing = false }
            var selection = attachments
            do {
                for item in items {
                    let media = try await load(item)
                    selection.append(media.attachment)
                    try FeedbackClient.validate(selection)
                }
                attachments = selection
            } catch FeedbackSubmissionError.attachmentTooLarge {
                attachmentError = FeedbackStrings.attachmentTooLarge
            } catch FeedbackSubmissionError.totalAttachmentsTooLarge {
                attachmentError = FeedbackStrings.attachmentsTooLarge
            } catch FeedbackSubmissionError.unsupportedAttachmentType {
                attachmentError = FeedbackStrings.unsupportedAttachment
            } catch {
                attachmentError = FeedbackStrings.cannotReadAttachment
            }
        }
    }

    @ViewBuilder private var status: some View {
        Group {
            if let attachmentError {
                Text(attachmentError).foregroundStyle(feedbackTheme.colors.danger.color)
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
        attachmentError = nil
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
    static let tooLong = String(localized: "mobile.feedback.tooLong", defaultValue: "Shorten your feedback to 12,000 characters or fewer.", bundle: .module)
    static let photos = String(localized: "mobile.feedback.photos", defaultValue: "Photos & videos", bundle: .module)
    static let files = String(localized: "mobile.feedback.files", defaultValue: "Files", bundle: .module)
    static let attachments = String(localized: "mobile.feedback.attachments", defaultValue: "Add attachment", bundle: .module)
    static let uploading = String(localized: "mobile.feedback.uploading", defaultValue: "Uploading attachments…", bundle: .module)
    static let metadataDisclosure = String(localized: "mobile.feedback.metadataDisclosure", defaultValue: "What’s included", bundle: .module)
    static let metadataBody = String(localized: "mobile.feedback.metadataBody", defaultValue: "Includes app version, build, device OS, and language to help reproduce issues. Photos and videos are sent only when attached.", bundle: .module)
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
                .frame(maxWidth: 80, alignment: .leading)

            Button(action: remove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.cmuxPressFill)
            .accessibilityIdentifier("settings.feedback.remove.\(attachment.fileName)")
            .accessibilityLabel(String(format: String(localized: "mobile.feedback.remove", defaultValue: "Remove %@", bundle: .module), attachment.fileName))
        }
        .padding(.horizontal, 6)
        .background(feedbackTheme.colors.fill.color, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private enum FeedbackMetrics {
    static let target: CGFloat = 44
    static let edge: CGFloat = 1
    static let edgeBuffer: CGFloat = 1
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
