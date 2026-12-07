public import AppKit
import CmuxNextCompat
import CmuxNextDesign
import ImageIO
import UniformTypeIdentifiers

/// Send Feedback (`sendFeedback`): hairline-canvas composer in the cmux dialog style. Borderless message
/// editor, inline Reply to row, Attach files (images and videos up to 10 files), Cancel and Send (⌘↵).
/// Posts to cmux.com's feedback route (``FeedbackClient``) and shows the thanks. Escape and Cancel close it.
@MainActor
public final class SendFeedbackView: NSView {
    /// Cancel, Done or Escape (the presenter dismisses the overlay).
    public var onClose: (() -> Void)?
    /// Picks images or videos and calls back with their files (an `NSOpenPanel`; tests answer at once).
    public typealias ImageChooser = @MainActor (_ done: @escaping @MainActor ([URL]) -> Void) -> Void

    let settings: FeedbackSettings
    let client: FeedbackClient
    private let defaults: UserDefaults
    private let metadata: @MainActor () -> FeedbackAppMetadata
    private let chooseImages: ImageChooser

    private(set) var draft = FeedbackDraft()
    private(set) var isSubmitting = false
    private(set) var didSend = false
    private(set) var isEmailHighlighted = false
    /// The red line's text, nil while it is hidden.
    private(set) var problemText: String?
    /// The send in flight (tests await it).
    private(set) var sending: Task<Void, Never>?
    /// The picked files being read (tests await it).
    private(set) var adding: Task<Void, Never>?
    /// Per-composer 0700 temp directory for pasted clipboard images, removed on deinit.
    private var pastedTempDir: URL?
    private var pastedImageCount = 0
    private var copyResetTask: Task<Void, Never>?

    let titleLabel = ChromeLabel(labelWithString: FeedbackStrings.title)
    let foundersButton = FeedbackFoundersButton(email: FeedbackSettings().foundersEmail)
    let closeButton = FeedbackHeaderCloseButton()
    let headerDivider = FeedbackHairlineView()
    let replyDivider = FeedbackHairlineView()
    let footerDivider = FeedbackHairlineView()
    let replyRow = NSView()
    let replyFocusRing = NSView()
    let emailCaption = ChromeLabel(labelWithString: FeedbackStrings.replyTo)
    let emailField = ThemedTextField(string: "")
    let counterLabel = ChromeLabel(labelWithString: "")
    let messageView = FeedbackMessageTextView()
    let messageScroll = OverlayScrollView()
    let attachButton = FeedbackAttachButton(title: FeedbackStrings.attachFiles)
    let attachmentList = NSStackView()
    let problemLabel = ChromeLabel(wrappingLabelWithString: "")
    let cancelButton: CmuxDialogButtonView
    let sendButton: CmuxDialogButtonView
    let sendButtonSlot: FeedbackSendButtonSlot
    let successTitle = ChromeLabel(wrappingLabelWithString: FeedbackStrings.successTitle)
    let successBody = ChromeLabel(wrappingLabelWithString: FeedbackStrings.successBody)
    let doneButton: CmuxDialogButtonView
    let form = NSStackView()
    let success = NSStackView()
    let stack = NSStackView()
    /// The modal's material, below the content (like Share cmux): glass, solid only under Reduce Transparency.
    let surface: OverlaySurfaceView

    public init(settings: FeedbackSettings = FeedbackSettings(),
                client: FeedbackClient = FeedbackClient(),
                defaults: UserDefaults = .standard,
                defaultEmail: String? = nil,
                metadata: @escaping @MainActor () -> FeedbackAppMetadata = { FeedbackAppMetadata.current() },
                chooseImages: ImageChooser? = nil) {
        self.settings = settings
        self.client = client
        self.defaults = defaults
        self.metadata = metadata
        self.chooseImages = chooseImages ?? Self.openPanelChooser
        surface = Glass.makeOverlayPanel(cornerRadius: Metrics.buttonContainer(padding: 11 * Typography.userScale).outerRadius,
                                         interactive: true, tone: .neutralGlass(.transient))
        cancelButton = CmuxDialogButtonView(CmuxDialogButton(id: "cancel", title: FeedbackStrings.cancel, role: .cancel),
                                            hint: nil, target: nil, action: #selector(SendFeedbackView.closePressed))
        sendButton = CmuxDialogButtonView(CmuxDialogButton(id: "send", title: FeedbackStrings.send, role: .default),
                                          hint: .command("↵"), target: nil, action: #selector(SendFeedbackView.submit))
        sendButtonSlot = FeedbackSendButtonSlot(button: sendButton)
        doneButton = CmuxDialogButtonView(CmuxDialogButton(id: "done", title: FeedbackStrings.done, role: .default),
                                          hint: .return, target: nil, action: #selector(SendFeedbackView.closePressed))
        super.init(frame: .zero)
        let stored = defaults.string(forKey: settings.storedEmailKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fallback = defaultEmail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        draft.email = stored.isEmpty ? fallback : stored
        foundersButton.email = settings.foundersEmail
        foundersButton.target = self
        foundersButton.action = #selector(copyFoundersPressed)
        closeButton.target = self
        closeButton.action = #selector(closePressed)
        for button in [cancelButton, sendButton, doneButton] { button.target = self }
        sendButtonSlot.onDisabledClick = { [weak self] in self?.submit() }
        emailField.onEditingChange = { [weak self] editing in
            guard let self, !editing, self.isEmailHighlighted else { return }
            self.isEmailHighlighted = false
            self.refresh()
        }
        attachButton.target = self
        attachButton.action = #selector(attachPressed)
        registerForDraggedTypes([.fileURL])
        build()
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilitySubrole(.dialog)
        setAccessibilityLabel(FeedbackStrings.title)
        setAccessibilityModal(true)
        identifier = NSUserInterfaceItemIdentifier("cmux.sendFeedback")
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    nonisolated deinit {
        guard Thread.isMainThread else { return } // main-proof: returns off the main thread
        MainActor.assumeIsolated {
            copyResetTask?.cancel()
            adding?.cancel()
            sending?.cancel()
            guard let dir = pastedTempDir else { return }
            Task.detached(priority: .utility) {
                try? FileManager.checked.removeItem(at: dir)
            }
        }
    }

    // MARK: Editing

    /// Gives the keyboard to the email field when it is empty, else to the message (the presenter, once shown).
    public func focusFirstField() {
        _ = FocusRoute(.system, "the Send Feedback composer opened").moveKeyboard(in: window, to: draft.trimmedEmail.isEmpty ? emailField : messageView)
    }

    /// Sets the email as if typed (tests).
    func setEmail(_ email: String) {
        emailField.stringValue = email
        emailChanged()
    }

    /// Sets the message as if typed (tests).
    func setMessage(_ message: String) {
        messageView.replaceAllTextUndoably(message)
        messageChanged()
    }

    func emailChanged() {
        draft.email = emailField.stringValue
        if isEmailHighlighted && FeedbackDraft.isValidEmail(draft.email) {
            isEmailHighlighted = false
        }
        refresh()
    }

    func messageChanged() {
        draft.message = messageView.string
        if draft.trimmedMessage.isEmpty && isEmailHighlighted {
            isEmailHighlighted = false
        }
        refresh()
    }

    /// Reads the picked files off the main thread, then adds them (``addReadImages(_:)``).
    func addImages(_ urls: [URL]) {
        guard !isSubmitting, !didSend else { return }
        let previous = adding
        adding = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            let read = await FeedbackAttachment.read(urls)
            guard !Task.isCancelled else { return }
            self?.addReadImages(read)
        }
    }

    /// Converts pasted clipboard PNG/TIFF data off the main thread, writes a 0600 file inside a per-composer 0700
    /// temp directory, and attaches it. Cleans up immediately if the composer closed mid-write.
    func addPastedImage(_ image: FeedbackPastedImage) {
        guard !isSubmitting, !didSend else { return }
        pastedImageCount += 1
        let index = pastedImageCount
        let dir = pastedTempDir ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-feedback-paste-\(UUID().uuidString)", isDirectory: true)
        pastedTempDir = dir
        let previous = adding
        adding = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            let url: URL? = await Task.detached(priority: .userInitiated) {
                let pngData: Data? = switch image {
                case let .png(data):
                    data
                case let .tiff(tiffData):
                    Self.pngData(fromTIFF: tiffData)
                }
                guard let pngData, !pngData.isEmpty else { return nil }
                do {
                    try FileManager.checked.createDirectory(
                        at: dir,
                        withIntermediateDirectories: true,
                        attributes: [.posixPermissions: 0o700]
                    )
                    let target = dir.appendingPathComponent("screenshot-\(index).png")
                    try pngData.blockingWrite(to: target, options: .atomic)
                    try? FileManager.checked.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
                    return target
                } catch {
                    return nil
                }
            }.value
            guard let url else { return }
            guard let self, !Task.isCancelled else {
                Task.detached(priority: .utility) { try? FileManager.checked.removeItem(at: url) }
                return
            }
            let read = await FeedbackAttachment.read([url])
            guard !Task.isCancelled else { return }
            self.addReadImages(read)
        }
    }

    private nonisolated static func pngData(fromTIFF data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// Adds read files: one already attached is skipped, past the limit stops with
    /// "You can attach up to 10 files.", and one that could not be read says so and the rest still attach.
    func addReadImages(_ read: [(url: URL, attachment: FeedbackAttachment?)]) {
        var known = Set(draft.attachments.map(\.standardizedPath))
        var issue: String?
        for (url, attachment) in read {
            let path = url.standardizedFileURL.path
            if known.contains(path) { continue }
            if draft.attachments.count >= settings.maxAttachmentCount {
                issue = FeedbackStrings.tooManyFiles
                break
            }
            guard let attachment else {
                issue = FeedbackStrings.invalidImageSelection
                continue
            }
            draft.attachments.append(attachment)
            known.insert(path)
        }
        problemText = issue
        refresh()
    }

    func removeAttachment(id: UUID) {
        draft.attachments.removeAll { $0.id == id }
        problemText = nil
        refresh()
    }

    /// Whether Send is live: a valid draft, nothing sending, not sent yet.
    var canSubmit: Bool { draft.problem(settings) == nil && !isSubmitting && !didSend }

    // MARK: Actions

    @objc func submit() {
        guard !isSubmitting, !didSend else { return }
        if let problem = draft.problem(settings) {
            if problem == .emptyMessage { return }
            if problem == .invalidEmail {
                guard !draft.trimmedMessage.isEmpty else { return }
                isEmailHighlighted = true
                problemText = nil
                refresh()
                _ = FocusRoute(.person, "Send pressed with feedback text while Reply to needs an email")
                    .moveKeyboard(in: window, to: emailField)
                return
            }
            isEmailHighlighted = false
            problemText = FeedbackStrings.message(for: problem)
            refresh()
            return
        }
        isEmailHighlighted = false
        let trimmed = draft.trimmedEmail
        draft.email = trimmed
        emailField.stringValue = trimmed
        defaults.set(trimmed, forKey: settings.storedEmailKey)
        problemText = nil
        isSubmitting = true
        refresh()
        let draft = self.draft, metadata = self.metadata(), client = self.client
        sending = Task { [weak self] in
            let failure: FeedbackSubmissionError?
            do throws(FeedbackSubmissionError) {
                try await client.submit(draft, metadata: metadata)
                failure = nil
            } catch {
                failure = error
            }
            self?.finishSending(failure)
        }
    }

    private func finishSending(_ failure: FeedbackSubmissionError?) {
        isSubmitting = false
        if let failure {
            problemText = FeedbackStrings.message(for: failure)
        } else {
            didSend = true
            draft.attachments = []
        }
        refresh()
        if didSend { _ = FocusRoute(.person, "feedback sent: Done takes Return").moveKeyboard(in: window, to: doneButton) }
    }

    @objc func closePressed() { onClose?() }

    @objc private func copyFoundersPressed() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(settings.foundersEmail, forType: .string)
        foundersButton.showsCopied = true
        copyResetTask?.cancel()
        copyResetTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1_400)) // wakeup-allow: one-shot 1.4s reset of header Copied label after click
            guard !Task.isCancelled else { return }
            self?.foundersButton.showsCopied = false
        }
    }

    @objc private func attachPressed() {
        chooseImages { [weak self] urls in self?.addImages(urls) }
    }

    public override func cancelOperation(_ sender: Any?) { onClose?() }

    /// Command-Return sends (or closes Done) from any field in the composer, including Reply to and Message.
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, [36, 76].contains(event.keyCode) {
            if didSend { closePressed() } else { submit() }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Return presses Done once sent, and Send while a button has the keyboard.
    public override func keyDown(with event: NSEvent) {
        if [36, 76].contains(event.keyCode), window?.firstResponder is NSButton {
            if didSend { closePressed() } else { submit() }
        } else {
            super.keyDown(with: event)
        }
    }

    public override var acceptsFirstResponder: Bool { true }

    // MARK: Drag and drop

    public override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !isSubmitting, !didSend else { return [] }
        return droppedMediaURLs(from: sender).isEmpty ? [] : .copy
    }

    public override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard !isSubmitting, !didSend else { return false }
        let urls = droppedMediaURLs(from: sender)
        guard !urls.isEmpty else { return false }
        addImages(urls)
        return true
    }

    private func droppedMediaURLs(from info: any NSDraggingInfo) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        guard let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] else {
            return []
        }
        return urls.filter(FeedbackMessageTextView.isSupportedMediaURL)
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
        surface.applyTheme()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    /// The system Open panel for images and videos.
    static let openPanelChooser: ImageChooser = { done in
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        var types: [UTType] = [.image, .movie]
        if let webm = UTType(filenameExtension: "webm") { types.append(webm) }
        panel.allowedContentTypes = types
        panel.title = FeedbackStrings.attachFilesTitle
        panel.prompt = FeedbackStrings.attachImagesPrompt
        panel.begin { response in
            if response == .OK { done(panel.urls) }
        }
    }
}
