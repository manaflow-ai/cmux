import AppKit
import CmuxNextDesign

/// Glass bar that asks the first pending prompt of the tab: a permission
/// request (camera, microphone, location, clipboard, notifications, downloads), a JavaScript alert, confirm, or text input, HTTP
/// authentication (user name and password), or a link to another app
/// (Open, with "Always allow" for the site).
final class PromptBarView: NSView {
    private(set) var prompt: BrowserPrompt?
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

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false

        messageLabel.maximumNumberOfLines = 6

        for field in [inputField, userField, passwordField] as [NSTextField] {
            field.wantsLayer = true
            field.delegate = self
        }
        userField.setPlaceholder(Strings.authUserName)
        passwordField.setPlaceholder(Strings.authPassword)
        applyColors()

        buttons.setHuggingPriority(.required, for: .horizontal)

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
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
        ])
        density.bind(picker.widthAnchor.constraint(equalTo: stack.widthAnchor)) { -BrowserMetrics.overlayPadding * 2 }.isActive = true
        for field in [inputField, userField, passwordField] as [NSTextField] {
            NSLayoutConstraint.activate([
                density.bind(field.widthAnchor.constraint(equalTo: stack.widthAnchor)) { -BrowserMetrics.overlayPadding * 2 },
                density.bind(field.heightAnchor.constraint(equalToConstant: 0)) { BrowserMetrics.controlHeight },
            ])
        }
        density.update { [weak self] in
            guard let self else { return }
            let padding = BrowserMetrics.overlayPadding
            messageLabel.font = BrowserMetrics.bodyFont
            alwaysCheck.font = BrowserMetrics.bodyFont
            messageLabel.preferredMaxLayoutWidth = BrowserMetrics.promptMaxWidth - padding * 2
            for field in [inputField, userField, passwordField] as [NSTextField] {
                field.layer?.cornerRadius = Metrics.buttonCornerRadius
            }
            buttons.spacing = BrowserMetrics.itemSpacing
            stack.spacing = padding
            stack.edgeInsets = NSEdgeInsets(top: padding, left: padding, bottom: padding, right: padding)
            glass.cornerRadius = BrowserMetrics.promptCornerRadius
        }
        density.start()
    }

    /// The message wraps at the width the bar may take: `promptMaxWidth`,
    /// or less in a narrower pane (its container, else the bar itself),
    /// minus the padding. Never the label's own last width: a short earlier
    /// message (or a narrow first pass) would stick, and a long question
    /// would wrap one character per line.
    override func layout() {
        super.layout()
        let room = superview.map { $0.bounds.width - BrowserMetrics.overlayInset * 2 } ?? bounds.width
        let width = min(BrowserMetrics.promptMaxWidth, room) - BrowserMetrics.overlayPadding * 2
        if width > 0, abs(messageLabel.preferredMaxLayoutWidth - width) > 0.5 {
            messageLabel.preferredMaxLayoutWidth = width
            needsLayout = true
        }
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
            messageLabel.textColor = Palette.textPrimary
            glass?.applyTheme()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ prompt: BrowserPrompt) {
        guard prompt !== self.prompt else { return }
        self.prompt = prompt
        buttons.arrangedSubviews.forEach { $0.removeFromSuperview() }
        inputField.isHidden = true
        userField.isHidden = true
        passwordField.isHidden = true
        alwaysCheck.isHidden = true
        picker.isHidden = true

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
            messageLabel.stringValue = Strings.externalAppPrompt(origin: prompt.origin, app: app)
            alwaysCheck.title = Strings.externalAppAlwaysAllow
            alwaysCheck.state = .off
            // A page with no origin offers no "Always allow" (BrowserExternalApps).
            alwaysCheck.isHidden = prompt.origin.isEmpty
            addButton(Strings.cancel, prominent: false, response: .cancel)
            addButton(Strings.externalAppOpen, prominent: true, response: nil)
        case .noAppForScheme(let scheme):
            messageLabel.stringValue = Strings.externalAppNone(origin: prompt.origin, scheme: scheme)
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
        if !inputField.isHidden {
            FocusRoute(.system, "a page's prompt").moveKeyboard(in: window, to: inputField)
        } else if !userField.isHidden {
            FocusRoute(.system, "a page's sign-in prompt").moveKeyboard(in: window, to: userField)
        } else if !picker.isHidden {
            FocusRoute(.system, "a page's screen share prompt").moveKeyboard(in: window, to: picker)
        } else {
            FocusRoute(.system, "a page's prompt bar").moveKeyboard(in: window, to: self)
        }
    }

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if handlePromptKey(event) { return }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        cancelPrompt()
    }

    private func handlePromptKey(_ event: NSEvent) -> Bool {
        guard !isHidden, prompt != nil, !event.isARepeat else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if [36, 76].contains(event.keyCode), flags.isDisjoint(with: [.option, .control]) {
            if let focusedButton = window?.firstResponder as? PromptResponseButton, focusedButton.isEnabled, !focusedButton.isProminent {
                respond(focusedButton)
            } else {
                confirmPrompt()
            }
            return true
        }
        if event.keyCode == 53, flags.isEmpty {
            cancelPrompt()
            return true
        }
        return false
    }

    private func confirmPrompt() {
        if let prominent = buttons.arrangedSubviews.compactMap({ $0 as? PromptResponseButton }).last(where: { $0.isEnabled && $0.isProminent }) {
            respond(prominent)
        } else {
            submit()
        }
    }

    private func cancelPrompt() {
        if let cancel = buttons.arrangedSubviews.compactMap({ $0 as? PromptResponseButton }).first(where: { $0.response == .cancel || $0.response == .deny }) {
            respond(cancel)
        } else {
            prompt?.respond(.cancel)
        }
    }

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

    private func addButton(_ title: String, prominent: Bool, response: BrowserPromptResponse?) {
        let button = PromptResponseButton(title: title, prominent: prominent, action: #selector(respond(_:)), target: self)
        button.response = response
        button.isProminent = prominent
        buttons.addArrangedSubview(button)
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
    var isProminent = false
}
