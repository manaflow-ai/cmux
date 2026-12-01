import AppKit
import UniformTypeIdentifiers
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
    private let buttons = NSStackView()
    /// A link to another app: the app's icon and name over the question.
    private let appIcon = NSImageView()
    private let appName = ChromeLabel(labelWithString: "")
    private let header = NSStackView()
    /// The "Always allow" check on the left, the answers on the right.
    private let footer = NSStackView()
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

        appIcon.imageScaling = .scaleProportionallyUpOrDown
        appIcon.translatesAutoresizingMaskIntoConstraints = false
        let names = NSStackView(views: [appName, messageLabel])
        names.orientation = .vertical
        names.alignment = .leading
        names.spacing = 2
        header.orientation = .horizontal
        header.alignment = .centerY
        header.addArrangedSubview(appIcon)
        header.addArrangedSubview(names)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.addArrangedSubview(alwaysCheck)
        footer.addArrangedSubview(spacer)
        footer.addArrangedSubview(buttons)

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(header)
        stack.addArrangedSubview(inputField)
        stack.addArrangedSubview(userField)
        stack.addArrangedSubview(passwordField)
        stack.addArrangedSubview(footer)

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
        NSLayoutConstraint.activate([
            density.bind(footer.widthAnchor.constraint(equalTo: stack.widthAnchor)) { -BrowserMetrics.overlayPadding * 2 },
            density.bind(appIcon.widthAnchor.constraint(equalToConstant: 0)) { BrowserMetrics.controlHeight * 1.4 },
            appIcon.heightAnchor.constraint(equalTo: appIcon.widthAnchor),
        ])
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
            appName.font = BrowserMetrics.emphasizedFont
            header.spacing = BrowserMetrics.itemSpacing
            footer.spacing = BrowserMetrics.itemSpacing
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
            // Under an app's name the question is the secondary line.
            messageLabel.textColor = appName.isHidden ? Palette.textPrimary : Palette.textSecondary
            appName.textColor = Palette.textPrimary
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
        appIcon.isHidden = true
        appName.isHidden = true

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
            }
            if kind == .screenShare {
                addButton(Strings.screenShareDontAllow, prominent: false, response: .deny)
                addButton(Strings.screenShareAllow, prominent: true, response: .allowOnce)
            } else if [.automaticDownloads, .clipboard, .location, .notifications].contains(kind) {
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
        case .openExternalApp(let app, let scheme):
            messageLabel.stringValue = Strings.externalAppPrompt(origin: prompt.origin, app: app)
            appName.stringValue = app
            appName.isHidden = false
            appIcon.image = Self.icon(scheme: scheme)
            appIcon.isHidden = appIcon.image == nil
            alwaysCheck.title = Strings.externalAppAlwaysAllow
            alwaysCheck.state = .off
            // A page with no origin offers no "Always allow" (BrowserExternalApps).
            alwaysCheck.isHidden = prompt.origin.isEmpty
            addButton(Strings.cancel, prominent: false, response: .cancel)
            addButton(Strings.externalAppOpen, prominent: true, response: nil)
        case .noAppForScheme(let scheme):
            messageLabel.stringValue = Strings.externalAppNone(origin: prompt.origin, scheme: scheme)
            addButton(Strings.ok, prominent: true, response: .accept)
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
        if !inputField.isHidden {
            FocusRoute(.system, "a page's prompt").moveKeyboard(in: window, to: inputField)
        } else if !userField.isHidden {
            FocusRoute(.system, "a page's sign-in prompt").moveKeyboard(in: window, to: userField)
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
        } else if case .verificationOffer(let offer) = prompt.kind {
            // Return answers the prominent button: Fill Code, or Open Link when there is no code.
            prompt.respond(offer.code != nil ? .accept : .allowOnce)
        } else {
            prompt.respond(.text(inputField.stringValue))
        }
    }

    /// The icon of the app that opens `scheme` links, else the generic app icon.
    static func icon(scheme: String) -> NSImage? {
        guard let url = URL(string: "\(scheme):"), let app = NSWorkspace.shared.urlForApplication(toOpen: url) else {
            return NSWorkspace.shared.icon(for: .applicationBundle)
        }
        return NSWorkspace.shared.icon(forFile: app.path)
    }

    private func addButton(_ title: String, prominent: Bool, response: BrowserPromptResponse?) {
        let button = PromptResponseButton(title: title, prominent: prominent, action: #selector(respond(_:)), target: self)
        button.response = response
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
}
