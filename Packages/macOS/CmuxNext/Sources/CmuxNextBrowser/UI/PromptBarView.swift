import AppKit
import CmuxNextDesign

/// Glass bar that asks the first pending prompt of the tab: a permission
/// request (camera, microphone, location, clipboard, notifications, downloads), a JavaScript alert, confirm, or text input, HTTP
/// authentication (user name and password), or a link to another app
/// (Open, with "Always allow" for the site).
final class PromptBarView: NSView {
    private(set) var prompt: BrowserPrompt?
    let messageLabel = ChromeLabel(wrappingLabelWithString: "")
    let detailLabel = ChromeLabel(wrappingLabelWithString: "")
    private let inputField = ChromeTextField()
    /// HTTP authentication fields.
    let userField = ChromeTextField()
    let passwordField = ChromeSecureTextField()
    /// "Always allow" of a link to another app.
    let alwaysCheck = ThemedCheckbox(checkboxWithTitle: "", target: nil, action: nil)
    /// A page's screen share: the Screen Sharing helper's displays and windows.
    private let picker = ScreenSharePickerView()
    private let buttonRow = NSView()
    let buttons = NSStackView()
    private let stack = NSStackView()
    private let density = DensityBinding()
    /// The bar's material: glass, or opaque under Reduce Transparency.
    private(set) var glass: OverlaySurfaceView?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        messageLabel.maximumNumberOfLines = 6
        detailLabel.maximumNumberOfLines = 6
        detailLabel.isHidden = true
        for field in [inputField, userField, passwordField] as [NSTextField] { field.wantsLayer = true; field.delegate = self }
        userField.setPlaceholder(Strings.authUserName)
        passwordField.setPlaceholder(Strings.authPassword)
        applyColors()

        buttonRow.translatesAutoresizingMaskIntoConstraints = false
        buttons.translatesAutoresizingMaskIntoConstraints = false
        buttons.setHuggingPriority(.required, for: .horizontal)
        buttonRow.addSubview(buttons)
        NSLayoutConstraint.activate([buttons.trailingAnchor.constraint(equalTo: buttonRow.trailingAnchor),
                                     buttons.leadingAnchor.constraint(greaterThanOrEqualTo: buttonRow.leadingAnchor),
                                     buttons.topAnchor.constraint(equalTo: buttonRow.topAnchor),
                                     buttons.bottomAnchor.constraint(equalTo: buttonRow.bottomAnchor)])

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        ([messageLabel, detailLabel, inputField, userField, passwordField, alwaysCheck, picker, buttonRow] as [NSView]).forEach(stack.addArrangedSubview)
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
        for fullWidth in [picker, buttonRow] as [NSView] {
            density.bind(fullWidth.widthAnchor.constraint(equalTo: stack.widthAnchor)) { -BrowserMetrics.overlayPadding * 2 }.isActive = true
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
            messageLabel.font = BrowserMetrics.bodyFont
            detailLabel.font = BrowserMetrics.bodyFont
            alwaysCheck.font = BrowserMetrics.bodyFont
            let maxTextWidth = BrowserMetrics.promptMaxWidth - padding * 2
            messageLabel.preferredMaxLayoutWidth = maxTextWidth
            detailLabel.preferredMaxLayoutWidth = maxTextWidth
            for field in [inputField, userField, passwordField] as [NSTextField] { field.layer?.cornerRadius = Metrics.buttonCornerRadius }
            buttons.spacing = Metrics.space2
            stack.spacing = Metrics.space3
            stack.edgeInsets = NSEdgeInsets(top: padding, left: padding, bottom: padding, right: padding)
            glass.cornerRadius = BrowserMetrics.promptCornerRadius
            if let prompt { renderCopy(for: prompt); updateCopySpacing() }
        }
        density.start()
    }

    /// The message wraps at the width the bar may take: `promptMaxWidth`, or less in a narrower pane,
    /// minus the padding. Never the label's own last width.
    override func layout() {
        super.layout()
        let room = superview.map { $0.bounds.width - BrowserMetrics.overlayInset * 2 } ?? bounds.width
        let width = min(BrowserMetrics.promptMaxWidth, room) - BrowserMetrics.overlayPadding * 2
        if width > 0, abs(messageLabel.preferredMaxLayoutWidth - width) > 0.5 {
            messageLabel.preferredMaxLayoutWidth = width
            detailLabel.preferredMaxLayoutWidth = width
            needsLayout = true
        }
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); applyColors() }

    private func applyColors() {
        performWithTheme {
            for field in [inputField, userField, passwordField] as [NSTextField] { field.layer?.backgroundColor = Palette.chromeBackground.cgColor }
            messageLabel.textColor = Palette.textPrimary
            detailLabel.textColor = Palette.textSecondary
            glass?.applyTheme()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ prompt: BrowserPrompt) {
        guard prompt !== self.prompt else { return }
        self.prompt = prompt
        buttons.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for view in [detailLabel, inputField, userField, passwordField, alwaysCheck, picker] as [NSView] { view.isHidden = true }

        renderCopy(for: prompt)
        switch prompt.kind {
        case .permission(let kind):
            if kind == .screenShare {
                addButton(Strings.screenShareDontAllow, prominent: false, response: .deny)
                addButton(Strings.screenShareAllow, prominent: true, response: .allowOnce)
            } else if [.automaticDownloads, .clipboard, .location, .notifications, .localNetwork, .loopbackNetwork].contains(kind) {
                addButton(PageInfoStrings.block, prominent: false, response: .deny)
                addButton(PageInfoStrings.allow, prominent: true, response: .allow)
            } else {
                addButton(PageInfoStrings.promptNeverAllow, prominent: false, response: .deny)
                addButton(PageInfoStrings.promptAllowThisTime, prominent: false, response: .allowOnce)
                addButton(PageInfoStrings.promptAllowWhileVisiting, prominent: true, response: .allow)
            }
        case .alert:
            addButton(Strings.ok, prominent: true, response: .accept)
        case .confirm:
            addButton(Strings.cancel, prominent: false, response: .cancel)
            addButton(Strings.ok, prominent: true, response: .accept)
        case .beforeUnload(let isReload):
            addButton(Strings.cancel, prominent: false, response: .cancel)
            addButton(isReload ? Strings.beforeUnloadReload : Strings.beforeUnloadLeave, prominent: true, response: .accept)
        case .textInput(_, let defaultText):
            inputField.stringValue = defaultText ?? ""
            inputField.isHidden = false
            addButton(Strings.cancel, prominent: false, response: .cancel)
            addButton(Strings.ok, prominent: true, response: nil)
        case .credentials:
            userField.stringValue = ""
            passwordField.stringValue = ""
            userField.isHidden = false
            passwordField.isHidden = false
            addButton(Strings.cancel, prominent: false, response: .cancel)
            addButton(Strings.authSignIn, prominent: true, response: nil)
        case .openExternalApp:
            alwaysCheck.title = Strings.externalAppAlwaysAllow
            alwaysCheck.state = .off
            // A page with no origin offers no "Always allow" (BrowserExternalApps).
            alwaysCheck.isHidden = prompt.origin.isEmpty
            addButton(Strings.cancel, prominent: false, response: .cancel)
            addButton(Strings.externalAppOpen, prominent: true, response: nil)
        case .noAppForScheme:
            addButton(Strings.ok, prominent: true, response: .accept)
        case .screenShareSources(_, let sources, _):
            picker.show(sources)
            picker.isHidden = false
            addButton(Strings.screenShareDontAllow, prominent: false, response: .deny)
            addButton(Strings.screenShareShare, prominent: true, response: nil)
        case .helperCaptureOff(_, let stage):
            switch stage {
            case .ask:
                addButton(Strings.screenShareDontAllow, prominent: false, response: .cancel)
                addButton(Strings.helperCaptureContinue, prominent: true, response: .accept)
            case .needed, .stillOff:
                addButton(Strings.systemCaptureNotNow, prominent: false, response: .cancel)
                addButton(Strings.systemCaptureOpenSettings, prominent: true, response: .accept)
            case .notRunning:
                addButton(Strings.ok, prominent: true, response: .accept)
            }
        case .helperLocationOff(_, let reason):
            if reason == .notRunning { addButton(Strings.ok, prominent: true, response: .accept) } else {
                addButton(Strings.systemCaptureNotNow, prominent: false, response: .cancel)
                addButton(Strings.systemCaptureOpenSettings, prominent: true, response: .accept)
            }
        case .systemCaptureOff:
            addButton(Strings.systemCaptureNotNow, prominent: false, response: .cancel)
            addButton(Strings.systemCaptureOpenSettings, prominent: true, response: .accept)
        case .savePassword(_, let update):
            // An update is for a saved sign-in: Chromium's update bubble has no Never either.
            if !update { addButton(Strings.passwordNever, prominent: false, response: .deny) }
            addButton(Strings.passwordNotNow, prominent: false, response: .cancel)
            addButton(update ? Strings.passwordUpdate : Strings.passwordSave, prominent: true, response: .accept)
        case .verificationOffer(let offer):
            // The code shows here, in chrome the page cannot read; Fill Code types it, never submits.
            addButton(Strings.verificationNotNow, prominent: false, response: .cancel)
            if offer.link != nil { addButton(Strings.verificationOpenLink, prominent: offer.code == nil, response: .allowOnce) }
            if offer.code != nil { addButton(Strings.verificationFillCode, prominent: true, response: .accept) }
        }
        updateCopySpacing()
        if !inputField.isHidden {
            FocusRoute(.system, "a page's prompt").moveKeyboard(in: window, to: inputField)
        } else if !userField.isHidden {
            FocusRoute(.system, "a page's sign-in prompt").moveKeyboard(in: window, to: userField)
        }
    }

    private func renderCopy(for prompt: BrowserPrompt) {
        let site = Self.displayOrigin(prompt.origin)
        switch prompt.kind {
        case .permission(let kind):
            let text = switch kind {
            case .camera: Strings.permissionCamera(site)
            case .microphone: Strings.permissionMicrophone(site)
            case .cameraAndMicrophone: Strings.permissionCameraAndMicrophone(site)
            case .automaticDownloads: Strings.permissionAutomaticDownloads(site)
            case .screenShare: Strings.permissionScreenShare(site)
            case .clipboard: Strings.permissionClipboard(site)
            case .location: Strings.permissionLocation(site)
            case .notifications: Strings.permissionNotifications(site)
            case .localNetwork: Strings.permissionLocalNetwork(site)
            case .loopbackNetwork: Strings.permissionLoopbackNetwork(site)
            }
            setMessage(text, emphasized: [site])
        case .alert(let message), .confirm(let message), .textInput(let message, _):
            setHeadline(Strings.dialogFrom(site), detail: message.isEmpty ? nil : message)
        case .beforeUnload(let isReload):
            setHeadline(isReload ? Strings.beforeUnloadReloadTitle : Strings.beforeUnloadLeaveTitle, detail: Strings.beforeUnloadMessage)
        case .credentials(let host, let realm):
            setMessage(realm.map { Strings.authPromptRealm(host: host, realm: $0) } ?? Strings.authPrompt(host: host),
                       emphasized: [host, realm ?? ""])
        case .openExternalApp(let app, _):
            let text = Strings.externalAppPrompt(origin: site, app: app)
            setMessage(text, emphasized: [site, text.contains("“\(app)”") ? "“\(app)”" : app])
        case .noAppForScheme(let scheme):
            let text = Strings.externalAppNone(origin: site, scheme: scheme)
            setMessage(text, emphasized: [site, text.contains("“\(scheme):”") ? "“\(scheme):”" : "\(scheme):"])
        case .screenShareSources(let helper, _, let justGranted):
            let question = Strings.screenSharePick(site)
            if justGranted { setHeadline(Strings.screenShareHelperReady(helper), detail: question, detailEmphasized: [site]) }
            else { setMessage(question, emphasized: [site]) }
        case .helperCaptureOff(let helper, let stage):
            switch stage {
            case .ask: setMessage(Strings.helperCaptureAsk(helper: helper, origin: site), emphasized: [site, helper])
            case .needed: setMessage(Strings.helperCaptureSteps(helper: helper), emphasized: [helper], paragraphSpacing: Metrics.space1)
            case .stillOff:
                let parts = Self.splitHeadlineAndDetail(Strings.helperCaptureStepsStillOff(helper: helper))
                setHeadline(parts.headline, detail: parts.detail, detailEmphasized: [helper], detailParagraphSpacing: Metrics.space1)
            case .notRunning: setMessage(Strings.helperCaptureNotRunning(helper: helper, origin: site), emphasized: [site, helper])
            }
        case .helperLocationOff(let helper, let reason):
            setMessage(Strings.helperLocationOff(helper: helper, reason: reason, origin: site), emphasized: [site, helper])
        case .systemCaptureOff(let capture):
            setMessage(Strings.systemCaptureOff(capture, origin: site), emphasized: [site])
        case .savePassword(let username, let update):
            let question = update ? Strings.passwordUpdatePrompt(site) : Strings.passwordSavePrompt(site)
            if username.isEmpty { setMessage(question, emphasized: [site]) } else { setHeadline(question, detail: username) }
        case .verificationOffer(let offer):
            let sender = Self.displayOrigin(offer.senderSite)
            let text = offer.code.map { Strings.verificationCodeOffer(site: sender, code: $0) } ?? Strings.verificationLinkOffer(site: sender)
            setMessage(text, emphasized: [sender, offer.code ?? ""])
        }
    }

    private func setMessage(_ text: String, emphasized terms: [String] = [], paragraphSpacing: CGFloat = 0) {
        messageLabel.attributedStringValue = Self.attributed(text, emphasized: terms, baseFont: BrowserMetrics.bodyFont,
                                                             emphasizedFont: BrowserMetrics.emphasizedFont, paragraphSpacing: paragraphSpacing)
        detailLabel.stringValue = ""
        detailLabel.isHidden = true
    }

    private func setHeadline(_ headline: String, detail: String?, detailEmphasized: [String] = [], detailParagraphSpacing: CGFloat = 0) {
        messageLabel.attributedStringValue = Self.attributed(headline, baseFont: BrowserMetrics.emphasizedFont, emphasizedFont: BrowserMetrics.emphasizedFont)
        if let detail, !detail.isEmpty {
            detailLabel.attributedStringValue = Self.attributed(detail, emphasized: detailEmphasized, baseFont: BrowserMetrics.bodyFont,
                                                                emphasizedFont: BrowserMetrics.emphasizedFont, paragraphSpacing: detailParagraphSpacing)
            detailLabel.isHidden = false
        } else {
            detailLabel.stringValue = ""
            detailLabel.isHidden = true
        }
    }

    private func updateCopySpacing() {
        let spacing = !detailLabel.isHidden ? Metrics.space1 : (!alwaysCheck.isHidden ? Metrics.space2 : NSStackView.useDefaultSpacing)
        stack.setCustomSpacing(spacing, after: messageLabel)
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

    private func addButton(_ title: String, prominent: Bool, response: BrowserPromptResponse?) {
        let button = PromptResponseButton(title: title, prominent: prominent, action: #selector(respond(_:)), target: self)
        button.response = response
        buttons.addArrangedSubview(button)
    }

    @objc private func respond(_ sender: PromptResponseButton) {
        if let response = sender.response { prompt?.respond(response) } else { submit() }
    }

    /// Formats a prompt's origin for display: omits `http://`/`https://` and default ports (`:80`, `:443`).
    static func displayOrigin(_ origin: String) -> String {
        guard !origin.isEmpty, let url = URL(string: origin),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host(percentEncoded: false), !host.isEmpty else { return origin }
        let port = url.port.map { ((scheme == "https" && $0 == 443) || (scheme == "http" && $0 == 80)) ? "" : ":\($0)" } ?? ""
        return host + port
    }

    /// Splits a leading headline line from a multi-line body when both parts are non-empty.
    static func splitHeadlineAndDetail(_ text: String) -> (headline: String, detail: String?) {
        guard let newline = text.firstIndex(of: "\n") else { return (text, nil) }
        let headline = String(text[..<newline]).trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = String(text[text.index(after: newline)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (!headline.isEmpty && !detail.isEmpty) ? (headline, detail) : (text, nil)
    }

    /// Builds an attributed prompt message with comfortable line spacing and `emphasizedFont` on key terms.
    static func attributed(_ text: String, emphasized terms: [String] = [], baseFont: NSFont,
                           emphasizedFont: NSFont, lineSpacing: CGFloat = 3, paragraphSpacing: CGFloat = 0) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        if paragraphSpacing > 0 { paragraph.paragraphSpacing = paragraphSpacing }
        let result = NSMutableAttributedString(string: text, attributes: [.font: baseFont, .paragraphStyle: paragraph])
        let source = text as NSString
        var searchStart = 0
        for term in terms where !term.isEmpty {
            let remaining = NSRange(location: searchStart, length: source.length - searchStart)
            var found = remaining.length > 0 ? source.range(of: term, range: remaining) : NSRange(location: NSNotFound, length: 0)
            if found.location == NSNotFound, searchStart > 0 { found = source.range(of: term) }
            if found.location != NSNotFound {
                result.addAttribute(.font, value: emphasizedFont, range: found)
                searchStart = NSMaxRange(found)
            }
        }
        return result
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
