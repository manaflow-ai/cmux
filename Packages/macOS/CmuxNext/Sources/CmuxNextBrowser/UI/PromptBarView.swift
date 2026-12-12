import AppKit
import CmuxNextDesign

/// Glass bar that asks the first pending prompt of the tab: a permission
/// request (camera, microphone, location, clipboard, notifications, downloads), a JavaScript alert, confirm, or text input, HTTP
/// authentication (user name and password), or a link to another app
/// (a title, Open, with "Always allow" for the site).
///
/// Every row is as wide as the bar and every label wraps at the width it is given, so a wrapped line never runs
/// into the row under it; the buttons sit at the trailing edge, the prominent one last, in the dialog kit's look
/// (Leo 2026-12-10, of the prompt asking to open Slack: "this is ugly and the layout is bad").
final class PromptBarView: NSView {
    private(set) var prompt: BrowserPrompt?
    /// The question in a few words ("Open Slack?"); hidden for a prompt whose message says it all.
    private let titleLabel = ChromeLabel(wrappingLabelWithString: "")
    private let messageLabel = ChromeLabel(wrappingLabelWithString: "")
    private let inputField = ChromeTextField()
    /// HTTP authentication fields.
    let userField = ChromeTextField()
    let passwordField = ChromeSecureTextField()
    /// "Always allow" of a link to another app.
    private let alwaysCheck = ThemedCheckbox(checkboxWithTitle: "", target: nil, action: nil)
    /// A page's screen share: the Screen Sharing helper's displays and windows.
    private let picker = ScreenSharePickerView()
    private let buttons = NSStackView()
    private let stack = NSStackView()
    private let density = DensityBinding()
    /// The bar's material: glass, or opaque under Reduce Transparency.
    private(set) var glass: OverlaySurfaceView?
    /// The asking site's host and the app of a link to another app: the message is built at the label's width, the
    /// host cut in the middle when it would not fit one line (``layout()``).
    private var externalApp: (host: String, app: String)?
    /// The width the message of ``externalApp`` was last built at.
    private var messageWidth: CGFloat = 0
    /// True while the bar holds the keyboard for its prompt (a link to another app): Return answers the prominent
    /// button, Escape cancels. ``keysReturnTo`` gets them back when the prompt goes.
    private var takesKeys = false
    private weak var keysReturnTo: NSResponder?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false

        titleLabel.maximumNumberOfLines = 3
        messageLabel.maximumNumberOfLines = 6
        titleLabel.isHidden = true
        // Each label wraps at the width the bar gives it (no preferred width): its height always fits its lines.
        // Its one-line width never widens the bar.
        for label in [titleLabel, messageLabel] {
            label.preferredMaxLayoutWidth = 0
            label.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            label.setContentHuggingPriority(.init(1), for: .horizontal)
        }

        for field in [inputField, userField, passwordField] as [NSTextField] {
            field.wantsLayer = true
            field.delegate = self
        }
        userField.setPlaceholder(Strings.authUserName)
        passwordField.setPlaceholder(Strings.authPassword)
        applyColors()

        buttons.orientation = .horizontal

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(messageLabel)
        stack.addArrangedSubview(inputField)
        stack.addArrangedSubview(userField)
        stack.addArrangedSubview(passwordField)
        stack.addArrangedSubview(alwaysCheck)
        stack.addArrangedSubview(picker)
        stack.addArrangedSubview(buttons)
        picker.onChoose = { [weak self] in self?.submit() }

        let content = OverlayBackingView()
        content.addSubview(stack)
        // promptCornerRadius is Metrics.buttonContainer(padding: overlayPadding).outerRadius in BrowserMetrics.swift,
        // which the pre-push gate's changed-files tree leaves out.
        let glass = Glass.makeOverlayPanel(content: content, cornerRadius: BrowserMetrics.promptCornerRadius, tone: .neutralGlass(.transient)) // concentric-allow: derived from buttonContainer in BrowserMetrics

        addSubview(glass)
        self.glass = glass
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            density.bind(widthAnchor.constraint(lessThanOrEqualToConstant: 0)) { BrowserMetrics.promptMaxWidth },
            // Preferred minimum: a pane narrower than it narrows the bar.
            density.bind(widthAnchor.constraint(greaterThanOrEqualToConstant: 0).prioritized(.init(450))) { BrowserMetrics.promptMinWidth },
            // As wide as it may be, one width for every prompt; a narrower pane narrows it (its placement's
            // required inset from the page's edges wins), and the labels wrap at what is left.
            density.bind(widthAnchor.constraint(equalToConstant: 0).prioritized(.init(440))) { BrowserMetrics.promptMaxWidth },
        ])
        // Every row spans the bar inside its padding: the labels wrap at that width, the buttons sit at its trailing edge.
        for row in [picker, titleLabel, messageLabel, buttons] as [NSView] {
            density.bind(row.widthAnchor.constraint(equalTo: stack.widthAnchor)) { -BrowserMetrics.overlayPadding * 2 }.isActive = true
        }
        for field in [inputField, userField, passwordField] as [NSTextField] {
            NSLayoutConstraint.activate([
                density.bind(field.widthAnchor.constraint(equalTo: stack.widthAnchor)) { -BrowserMetrics.overlayPadding * 2 },
                density.bind(field.heightAnchor.constraint(equalToConstant: 0)) { BrowserMetrics.controlHeight },
            ])
        }
        density.update { [weak self] in
            guard let self else { return }
            let padding = BrowserMetrics.overlayPadding
            titleLabel.font = BrowserMetrics.emphasizedFont
            messageLabel.font = BrowserMetrics.bodyFont
            alwaysCheck.font = BrowserMetrics.bodyFont
            messageWidth = 0
            needsLayout = true
            for field in [inputField, userField, passwordField] as [NSTextField] {
                field.layer?.cornerRadius = Metrics.buttonCornerRadius
            }
            buttons.spacing = BrowserMetrics.itemSpacing
            stack.spacing = padding
            // The title and its message read as one block.
            stack.setCustomSpacing(Metrics.space1, after: titleLabel)
            stack.edgeInsets = NSEdgeInsets(top: padding, left: padding, bottom: padding, right: padding)
            glass.cornerRadius = BrowserMetrics.promptCornerRadius
        }
        density.start()
    }

    /// The labels wrap at their own width, which the bar's width sets (each spans the bar inside its padding), so
    /// their heights follow it. It used to fix a wrap width from the container's width less the overlay inset: in a
    /// popup (8 pt from the edges) or any bar narrower than that guess the message measured one line, drew two, and
    /// ran into "Always allow on this site" under it. Here only a link to another app's message is rebuilt at the
    /// new width, its host cut in the middle to fit one line.
    override func layout() {
        super.layout()
        guard let externalApp else { return }
        let width = messageLabel.alignmentRect(forFrame: messageLabel.frame).width
        guard width > 0, abs(width - messageWidth) > 0.5 else { return }
        messageWidth = width
        let font = messageLabel.font ?? BrowserMetrics.bodyFont
        let host = Self.middleTruncated(externalApp.host, toFit: width, font: font)
        messageLabel.stringValue = Strings.externalAppPrompt(origin: host, app: externalApp.app)
        messageLabel.toolTip = host == externalApp.host ? nil : externalApp.host
        super.layout()
    }

    /// The asking site as the prompt names it: the host of an origin URL ("https://acme-team.slack.com" is
    /// "acme-team.slack.com"), the text itself when it is not one, empty for no site.
    static func host(of origin: String) -> String {
        guard !origin.isEmpty, let url = URL(string: origin), url.scheme != nil, let host = url.host(), !host.isEmpty else { return origin }
        return host
    }

    /// `text` cut in the middle with an ellipsis until it fits `width` in `font`, keeping more of its end (a host's
    /// own domain); the text itself when it fits.
    static func middleTruncated(_ text: String, toFit width: CGFloat, font: NSFont) -> String {
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        func fits(_ candidate: String) -> Bool { ceil((candidate as NSString).size(withAttributes: attributes).width) <= width }
        guard width > 0, !fits(text) else { return text }
        let characters = Array(text)
        func cut(keeping count: Int) -> String {
            let head = count * 2 / 5
            return String(characters.prefix(head)) + "…" + String(characters.suffix(count - head))
        }
        var low = 0, high = characters.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if fits(cut(keeping: middle)) { low = middle } else { high = middle - 1 }
        }
        return cut(keeping: low)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        performWithTheme {
            for field in [inputField, userField, passwordField] as [NSTextField] {
                field.layer?.backgroundColor = Palette.chromeBackground.cgColor
            }
            // The title reads first by its weight; the message keeps the primary ink: the theme's secondary ink read
            // too faint on the bar's glass in a light theme (the prompt-external-app scene).
            titleLabel.textColor = Palette.textPrimary
            messageLabel.textColor = Palette.textPrimary
            glass?.applyTheme()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ prompt: BrowserPrompt) {
        guard prompt !== self.prompt else { return }
        self.prompt = prompt
        // The buttons sit in the row's trailing gravity area (``addButton``).
        for view in buttons.views { buttons.removeView(view) }
        buttons.arrangedSubviews.forEach { $0.removeFromSuperview() }
        inputField.isHidden = true
        userField.isHidden = true
        passwordField.isHidden = true
        alwaysCheck.isHidden = true
        picker.isHidden = true
        titleLabel.isHidden = true
        externalApp = nil
        messageLabel.toolTip = nil
        let tookKeys = takesKeys
        takesKeys = false

        switch prompt.kind {
        case .permission(let kind):
            messageLabel.stringValue = switch kind {
            case .camera: Strings.permissionCamera(prompt.origin)
            case .microphone: Strings.permissionMicrophone(prompt.origin)
            case .cameraAndMicrophone: Strings.permissionCameraAndMicrophone(prompt.origin)
            case .automaticDownloads: Strings.permissionAutomaticDownloads(prompt.origin)
            case .screenShare: Strings.permissionScreenShare(prompt.origin)
            case .clipboard: Strings.permissionClipboard(prompt.origin)
            case .location: Strings.permissionLocation(prompt.origin)
            case .notifications: Strings.permissionNotifications(prompt.origin)
            case .localNetwork: Strings.permissionLocalNetwork(prompt.origin)
            case .loopbackNetwork: Strings.permissionLoopbackNetwork(prompt.origin)
            }
            if kind == .screenShare {
                addButton(Strings.screenShareDontAllow, prominent: false, response: .deny)
                addButton(Strings.screenShareAllow, prominent: true, response: .allowOnce)
            } else if [.automaticDownloads, .clipboard, .location, .notifications, .localNetwork, .loopbackNetwork].contains(kind) {
                // Chrome's question: Block or Allow, remembered for the site.
                addButton(PageInfoStrings.block, prominent: false, response: .deny)
                addButton(PageInfoStrings.allow, prominent: true, response: .allow)
            } else {
                // Permission prompt answers: never, this time, while visiting.
                addButton(PageInfoStrings.promptNeverAllow, prominent: false, response: .deny)
                addButton(PageInfoStrings.promptAllowThisTime, prominent: false, response: .allowOnce)
                addButton(PageInfoStrings.promptAllowWhileVisiting, prominent: true, response: .allow)
            }
        case .alert(let message):
            messageLabel.stringValue = "\(Strings.dialogFrom(prompt.origin))\n\(message)"
            addButton(Strings.ok, prominent: true, response: .accept)
        case .confirm(let message):
            messageLabel.stringValue = "\(Strings.dialogFrom(prompt.origin))\n\(message)"
            addButton(Strings.cancel, prominent: false, response: .cancel)
            addButton(Strings.ok, prominent: true, response: .accept)
        case .beforeUnload(let isReload):
            messageLabel.stringValue = "\(isReload ? Strings.beforeUnloadReloadTitle : Strings.beforeUnloadLeaveTitle)\n\(Strings.beforeUnloadMessage)"
            addButton(Strings.cancel, prominent: false, response: .cancel)
            addButton(isReload ? Strings.beforeUnloadReload : Strings.beforeUnloadLeave, prominent: true, response: .accept)
        case .textInput(let message, let defaultText):
            messageLabel.stringValue = "\(Strings.dialogFrom(prompt.origin))\n\(message)"
            inputField.stringValue = defaultText ?? ""
            inputField.isHidden = false
            addButton(Strings.cancel, prominent: false, response: .cancel)
            addButton(Strings.ok, prominent: true, response: nil)
        case .credentials(let host, let realm):
            messageLabel.stringValue = realm.map { Strings.authPromptRealm(host: host, realm: $0) } ?? Strings.authPrompt(host: host)
            userField.stringValue = ""
            passwordField.stringValue = ""
            userField.isHidden = false
            passwordField.isHidden = false
            addButton(Strings.cancel, prominent: false, response: .cancel)
            addButton(Strings.authSignIn, prominent: true, response: nil)
        case .openExternalApp(let app, _):
            // "Open Slack?", then the site by its host: "acme-team.slack.com wants to open “Slack”."
            let host = Self.host(of: prompt.origin)
            titleLabel.stringValue = Strings.externalAppTitle(app: app)
            titleLabel.isHidden = false
            externalApp = (host, app)
            messageWidth = 0
            messageLabel.stringValue = Strings.externalAppPrompt(origin: host, app: app)
            alwaysCheck.title = Strings.externalAppAlwaysAllow
            alwaysCheck.state = .off
            // A page with no origin offers no "Always allow" (BrowserExternalApps).
            alwaysCheck.isHidden = prompt.origin.isEmpty
            // The bar takes the keys: Return opens, Escape cancels, as each button shows.
            takesKeys = true
            addButton(Strings.cancel, prominent: false, response: .cancel, key: .escape)
            addButton(Strings.externalAppOpen, prominent: true, response: nil, key: .return)
        case .noAppForScheme(let scheme):
            messageLabel.stringValue = Strings.externalAppNone(origin: Self.host(of: prompt.origin), scheme: scheme)
            addButton(Strings.ok, prominent: true, response: .accept)
        case .screenShareSources(let helper, let sources, let justGranted):
            let question = Strings.screenSharePick(prompt.origin)
            messageLabel.stringValue = justGranted ? "\(Strings.screenShareHelperReady(helper))\n\(question)" : question
            picker.show(sources)
            picker.isHidden = false
            addButton(Strings.screenShareDontAllow, prominent: false, response: .deny)
            addButton(Strings.screenShareShare, prominent: true, response: nil)
        case .helperCaptureOff(let helper, let stage):
            showHelperNotice(helper: helper, stage: stage, origin: prompt.origin)
        case .helperLocationOff(let helper, let reason):
            messageLabel.stringValue = Strings.helperLocationOff(helper: helper, reason: reason, origin: prompt.origin)
            if reason == .notRunning {
                addButton(Strings.ok, prominent: true, response: .accept)
            } else {
                addButton(Strings.systemCaptureNotNow, prominent: false, response: .cancel)
                addButton(Strings.systemCaptureOpenSettings, prominent: true, response: .accept)
            }
        case .systemCaptureOff(let capture):
            messageLabel.stringValue = Strings.systemCaptureOff(capture, origin: prompt.origin)
            addButton(Strings.systemCaptureNotNow, prominent: false, response: .cancel)
            addButton(Strings.systemCaptureOpenSettings, prominent: true, response: .accept)
        case .savePassword(let username, let update):
            let question = update ? Strings.passwordUpdatePrompt(prompt.origin) : Strings.passwordSavePrompt(prompt.origin)
            messageLabel.stringValue = username.isEmpty ? question : "\(question)\n\(username)"
            // An update is for a saved sign-in: Chromium's update bubble has no Never either.
            if !update { addButton(Strings.passwordNever, prominent: false, response: .deny) }
            addButton(Strings.passwordNotNow, prominent: false, response: .cancel)
            addButton(update ? Strings.passwordUpdate : Strings.passwordSave, prominent: true, response: .accept)
        case .verificationOffer(let offer):
            // The code shows here, in chrome the page cannot read; Fill Code types it, never submits.
            messageLabel.stringValue = offer.code.map { Strings.verificationCodeOffer(site: offer.senderSite, code: $0) }
                ?? Strings.verificationLinkOffer(site: offer.senderSite)
            addButton(Strings.verificationNotNow, prominent: false, response: .cancel)
            if offer.link != nil { addButton(Strings.verificationOpenLink, prominent: offer.code == nil, response: .allowOnce) }
            if offer.code != nil { addButton(Strings.verificationFillCode, prominent: true, response: .accept) }
        }
        applyColors()
        needsLayout = true
        if !inputField.isHidden {
            FocusRoute(.system, "a page's prompt").moveKeyboard(in: window, to: inputField)
        } else if !userField.isHidden {
            FocusRoute(.system, "a page's sign-in prompt").moveKeyboard(in: window, to: userField)
        } else if takesKeys {
            takeKeys()
        } else if tookKeys {
            returnKeys()
        }
    }

    // MARK: Keys

    override var acceptsFirstResponder: Bool { takesKeys }

    /// Takes the keyboard for the prompt once the bar shows (it may be hidden while its prompt is set), remembering
    /// who had it.
    private func takeKeys() {
        guard takesKeys, let window, !isHiddenOrHasHiddenAncestor, !holdsKeys(window) else { return }
        keysReturnTo = window.firstResponder
        FocusRoute(.system, "a page's link to another app").moveKeyboard(in: window, to: self)
    }

    /// Gives the keyboard back to who had it before the prompt, when the bar (or a control in it) still holds it.
    private func returnKeys() {
        guard let window, holdsKeys(window) else { return }
        // A text field's keys are its window's field editor: give them back to the field.
        let back = (keysReturnTo as? NSTextView).flatMap { $0.isFieldEditor ? $0.delegate as? NSView : nil } ?? keysReturnTo
        keysReturnTo = nil
        if let view = back as? NSView, view.window === window, !view.isHiddenOrHasHiddenAncestor {
            FocusRoute(.system, "a page's link to another app answered").moveKeyboard(in: window, to: view)
        } else {
            FocusRoute(.system, "a page's link to another app answered").moveKeyboard(in: window, to: nil)
        }
    }

    private func holdsKeys(_ window: NSWindow) -> Bool {
        guard let view = window.firstResponder as? NSView else { return false }
        return view === self || view.isDescendant(of: self)
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        takeKeys()
    }

    override func viewDidHide() {
        super.viewDidHide()
        returnKeys()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        takeKeys()
    }

    /// Return answers the prominent button, Escape cancels, while the bar (or its checkbox) has the keys.
    override func keyDown(with event: NSEvent) {
        guard takesKeys, prompt != nil else { return super.keyDown(with: event) }
        let plain = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        switch event.keyCode {
        case Self.returnKeyCode where plain, Self.enterKeyCode where plain:
            submit()
        case Self.escapeKeyCode where plain:
            prompt?.respond(.cancel)
        default:
            super.keyDown(with: event)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        guard takesKeys, let prompt else { return }
        prompt.respond(.cancel)
    }

    static let returnKeyCode: UInt16 = 36
    static let enterKeyCode: UInt16 = 76
    static let escapeKeyCode: UInt16 = 53

    /// The answer of the prompt's prominent button: the typed text, the
    /// typed user name and password, or Open (always, when checked).
    func submit() {
        guard let prompt else { return }
        if case .credentials = prompt.kind {
            prompt.respond(.credentials(user: userField.stringValue, password: passwordField.stringValue))
        } else if case .openExternalApp = prompt.kind {
            prompt.respond(alwaysCheck.state == .on ? .allow : .allowOnce)
        } else if case .screenShareSources = prompt.kind {
            guard let id = picker.selectedID else { return }
            prompt.respond(.source(id))
        } else if case .verificationOffer(let offer) = prompt.kind {
            // Return answers the prominent button: Fill Code, or Open Link when there is no code.
            prompt.respond(offer.code != nil ? .accept : .allowOnce)
        } else {
            prompt.respond(.text(inputField.stringValue))
        }
    }

    /// The Screen Sharing helper's grant notice: first the person's OK before macOS asks (Continue), then the steps
    /// to turn the helper on.
    private func showHelperNotice(helper: String, stage: BrowserHelperGrantStage, origin: String) {
        switch stage {
        case .ask:
            messageLabel.stringValue = Strings.helperCaptureAsk(helper: helper, origin: origin)
            addButton(Strings.screenShareDontAllow, prominent: false, response: .cancel)
            addButton(Strings.helperCaptureContinue, prominent: true, response: .accept)
        case .needed, .stillOff:
            messageLabel.stringValue = stage == .needed
                ? Strings.helperCaptureSteps(helper: helper)
                : Strings.helperCaptureStepsStillOff(helper: helper)
            addButton(Strings.systemCaptureNotNow, prominent: false, response: .cancel)
            addButton(Strings.systemCaptureOpenSettings, prominent: true, response: .accept)
        case .notRunning:
            messageLabel.stringValue = Strings.helperCaptureNotRunning(helper: helper, origin: origin)
            addButton(Strings.ok, prominent: true, response: .accept)
        }
    }

    /// Adds a button at the row's trailing edge, after the ones before it (the prominent one goes last). `key`: the
    /// key that presses it while the bar has the keys, shown after its title.
    private func addButton(_ title: String, prominent: Bool, response: BrowserPromptResponse?, key: CmuxDialogKeyHint? = nil) {
        let button = PromptResponseButton(title: title, prominent: prominent, action: #selector(respond(_:)), target: self)
        button.response = response
        button.keyHint = key
        buttons.addView(button, in: .trailing)
    }

    @objc private func respond(_ sender: PromptResponseButton) {
        if let response = sender.response { prompt?.respond(response) } else { submit() }
    }
}

extension PromptBarView: NSTextFieldDelegate {
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            submit()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            prompt?.respond(.cancel)
            return true
        default:
            return false
        }
    }
}

final class PromptResponseButton: ChromeTextButton {
    var response: BrowserPromptResponse?
}
