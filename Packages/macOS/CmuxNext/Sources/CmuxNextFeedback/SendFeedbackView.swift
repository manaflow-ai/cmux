public import AppKit
import CmuxNextCompat
import CmuxNextDesign

nonisolated struct FeedbackCleanupState: Sendable {
    var pastedTempDir: URL?
    var copyReset: Task<Void, Never>?
    var adding: Task<Void, Never>?
    var sending: Task<Void, Never>?
}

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

    var draft = FeedbackDraft()
    private(set) var isSubmitting = false
    private(set) var didSend = false
    struct PaintState: Equatable {
        let isEmailHighlighted: Bool
        let overLimit: Bool
        let increaseContrast: Bool
        let cornerRadius: CGFloat
        let primary: CGColor
        let secondary: CGColor
        let tertiary: CGColor
        let danger: CGColor
        let focusRing: CGColor
        let caret: CGColor
    }

    private(set) var isEmailHighlighted = false
    var appliedPaintState: PaintState?
    /// The red line's text, nil while it is hidden.
    var problemText: String?
    /// The send in flight (tests await it).
    var sending: Task<Void, Never>?
    /// The picked files being read (tests await it).
    var adding: Task<Void, Never>?
    /// Shared cleanup state read safely from nonisolated deinit without MainActor.assumeIsolated.
    nonisolated let cleanup = Mutex(FeedbackCleanupState())
    var pastedImageCount = 0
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
        let dir = cleanup.withLock { state -> URL? in
            state.copyReset?.cancel()
            state.adding?.cancel()
            state.sending?.cancel()
            return state.pastedTempDir
        }
        guard let dir else { return }
        Task.detached(priority: .utility) {
            try? FileManager.checked.removeItem(at: dir)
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
        let sendTask = Task { [weak self] in
            let failure: FeedbackSubmissionError?
            do throws(FeedbackSubmissionError) {
                try await client.submit(draft, metadata: metadata)
                failure = nil
            } catch {
                failure = error
            }
            self?.finishSending(failure)
        }
        sending = sendTask
        cleanup.withLock { $0.sending = sendTask }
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
        let resetTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1_400)) // wakeup-allow: one-shot 1.4s reset of header Copied label after click
            guard !Task.isCancelled else { return }
            self?.foundersButton.showsCopied = false
        }
        copyResetTask = resetTask
        cleanup.withLock { $0.copyReset = resetTask }
    }

    @objc private func attachPressed() {
        chooseImages { [weak self] urls in self?.addImages(urls) }
    }

    public override func cancelOperation(_ sender: Any?) { onClose?() }

    /// Command-Return sends (or closes Done) from any field in the composer, including Reply to and Message.
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, [36, 76].contains(event.keyCode),
           (window?.firstResponder as? NSTextView)?.hasMarkedText() != true {
            if didSend { closePressed() } else { submit() }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Return presses Done once sent, and Send while a button has the keyboard.
    public override func keyDown(with event: NSEvent) {
        let plain = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        if plain, [36, 76].contains(event.keyCode), window?.firstResponder is NSButton {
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

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
        surface.applyTheme()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }
}
