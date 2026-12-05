public import AppKit
import CmuxNextDesign
import UniformTypeIdentifiers

/// Help > Send Feedback (`sendFeedback`): cmux Classic's feedback composer in the cmux dialog style. Your
/// email (remembered), a message with its n/4000 count, up to 10 images, then Send, which posts to cmux.com's
/// feedback route (``FeedbackClient``) and shows the thanks. Escape and Cancel close it. The App presents it.
@MainActor
public final class SendFeedbackView: NSView {
    /// Cancel, Done or Escape (the presenter dismisses the overlay).
    public var onClose: (() -> Void)?
    /// Picks images and calls back with their files (an `NSOpenPanel`; tests answer at once).
    public typealias ImageChooser = @MainActor (_ done: @escaping @MainActor ([URL]) -> Void) -> Void

    let settings: FeedbackSettings
    let client: FeedbackClient
    private let defaults: UserDefaults
    private let metadata: @MainActor () -> FeedbackAppMetadata
    private let chooseImages: ImageChooser

    private(set) var draft = FeedbackDraft()
    private(set) var isSubmitting = false
    private(set) var didSend = false
    /// The red line's text, nil while it is hidden.
    private(set) var problemText: String?
    /// The send in flight (tests await it).
    private(set) var sending: Task<Void, Never>?
    /// The picked images being read (tests await it).
    private(set) var adding: Task<Void, Never>?

    let titleLabel = ChromeLabel(wrappingLabelWithString: FeedbackStrings.title)
    let noteLabel = ChromeLabel(wrappingLabelWithString: FeedbackStrings.note)
    let emailCaption = ChromeLabel(labelWithString: FeedbackStrings.email)
    let emailField = ThemedTextField(string: "")
    let messageCaption = ChromeLabel(labelWithString: FeedbackStrings.message)
    let counterLabel = ChromeLabel(labelWithString: "")
    let messageView = FeedbackMessageTextView()
    let messageScroll = OverlayScrollView()
    let attachButton = ThemedBezelButton(title: FeedbackStrings.attachImages, target: nil, action: nil)
    let attachHint = ChromeLabel(labelWithString: FeedbackStrings.attachmentsHint)
    let attachmentList = NSStackView()
    let problemLabel = ChromeLabel(wrappingLabelWithString: "")
    let cancelButton: CmuxDialogButtonView
    let sendButton: CmuxDialogButtonView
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
                metadata: @escaping @MainActor () -> FeedbackAppMetadata = { FeedbackAppMetadata.current() },
                chooseImages: ImageChooser? = nil) {
        self.settings = settings
        self.client = client
        self.defaults = defaults
        self.metadata = metadata
        self.chooseImages = chooseImages ?? Self.openPanelChooser
        surface = Glass.makeOverlayPanel(cornerRadius: Metrics.buttonContainer(padding: Metrics.space5).outerRadius,
                                         interactive: true, tone: .neutralGlass(.transient))
        cancelButton = CmuxDialogButtonView(CmuxDialogButton(id: "cancel", title: FeedbackStrings.cancel, role: .cancel),
                                            hint: .escape, target: nil, action: #selector(SendFeedbackView.closePressed))
        sendButton = CmuxDialogButtonView(CmuxDialogButton(id: "send", title: FeedbackStrings.send, role: .default),
                                          hint: .return, target: nil, action: #selector(SendFeedbackView.submit))
        doneButton = CmuxDialogButtonView(CmuxDialogButton(id: "done", title: FeedbackStrings.done, role: .default),
                                          hint: .return, target: nil, action: #selector(SendFeedbackView.closePressed))
        super.init(frame: .zero)
        draft.email = defaults.string(forKey: settings.storedEmailKey) ?? ""
        for button in [cancelButton, sendButton, doneButton] { button.target = self }
        attachButton.target = self
        attachButton.action = #selector(attachPressed)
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
        refresh()
    }

    func messageChanged() {
        draft.message = messageView.string
        refresh()
    }

    /// Reads the picked files off the main thread, then adds them (``addReadImages(_:)``).
    func addImages(_ urls: [URL]) {
        adding = Task { [weak self] in
            let read = await FeedbackAttachment.read(urls)
            self?.addReadImages(read)
        }
    }

    /// Adds read images Classic's way: one already attached is skipped, past the limit stops with
    /// "You can attach up to 10 images.", and one that could not be read says so and the rest still attach.
    func addReadImages(_ read: [(url: URL, attachment: FeedbackAttachment?)]) {
        var known = Set(draft.attachments.map(\.standardizedPath))
        var issue: String?
        for (url, attachment) in read {
            let path = url.standardizedFileURL.path
            if known.contains(path) { continue }
            if draft.attachments.count >= settings.maxAttachmentCount {
                issue = FeedbackStrings.tooManyImages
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
            problemText = FeedbackStrings.message(for: problem)
            refresh()
            return
        }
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

    @objc private func attachPressed() {
        chooseImages { [weak self] urls in self?.addImages(urls) }
    }

    public override func cancelOperation(_ sender: Any?) { onClose?() }

    /// Return presses Done once sent, and Send while a button has the keyboard; in the message Return types a
    /// line break (Command-Return sends).
    public override func keyDown(with event: NSEvent) {
        if [36, 76].contains(event.keyCode), window?.firstResponder is NSButton {
            if didSend { closePressed() } else { submit() }
        } else {
            super.keyDown(with: event)
        }
    }

    public override var acceptsFirstResponder: Bool { true }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
        surface.applyTheme()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    /// The system Open panel for images, with Classic's title and button.
    static let openPanelChooser: ImageChooser = { done in
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image]
        panel.title = FeedbackStrings.attachImagesTitle
        panel.prompt = FeedbackStrings.attachImagesPrompt
        panel.begin { response in
            if response == .OK { done(panel.urls) }
        }
    }
}
