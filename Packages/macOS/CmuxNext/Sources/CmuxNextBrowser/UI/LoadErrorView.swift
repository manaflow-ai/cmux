import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextWakeups

/// Shown over the content when a load fails. An untrusted certificate
/// shows the full-page interstitial instead: Back to Safety is the default
/// (prominent, and Return on the page), and Proceed for that host shows
/// only after Show Details (Chrome, Safari).
///
/// A network failure (``BrowserLoadError/isTransientNetworkFailure``) has no Try Again: the page reloads by itself
/// while in sight (`PageStatusViews`' ``AutoRetry``, Chrome's `NetErrorAutoReloader`), and the toolbar's Reload stays.
/// Leo, 2026-11-22: "vacuous decisions like that should be just done". Try Again shows only when loading again would
/// send a form (``BrowserLoadError/sentForm``), which the person chooses.
final class LoadErrorView: NSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct ThemeKey: Equatable {
        let background: ColorKey
        let primary: ColorKey
        let secondary: ColorKey
        let scale: CGFloat
    }

    var onRetry: (() -> Void)?
    /// The page came into sight or left it: shown (not hidden), in a window not covered or minimized.
    var onSightChanged: ((Bool) -> Void)?
    var onBack: (() -> Void)?
    var onProceed: (() -> Void)?
    /// Whether the warning page offers Proceed; an organization can refuse it.
    var offersProceed: () -> Bool = { true }
    private let titleLabel = ChromeLabel(labelWithString: Strings.loadFailedTitle)
    private let messageLabel = ChromeLabel(wrappingLabelWithString: "")
    // Targets are set in init (no IUOs).
    // retry-prompt-ok: shown only when loading again would send a form (BrowserLoadError.sentForm, BR-R1)
    let retryButton = ChromeTextButton(title: Strings.tryAgain, prominent: true, action: #selector(LoadErrorView.retry), target: nil)
    let backButton = ChromeTextButton(title: Strings.certificateBackToSafety, prominent: true, action: #selector(LoadErrorView.goBack), target: nil)
    let proceedButton = ChromeTextButton(title: "", prominent: false, action: #selector(LoadErrorView.proceed), target: nil)
    let detailsButton = ChromeTextButton(title: Strings.certificateShowDetails, prominent: false, action: nil, target: nil)
    let detailsLabel = ChromeLabel(wrappingLabelWithString: "")
    private(set) var showsDetails = false
    private(set) var isCertificateInterstitial = false
    private let density = DensityBinding()
    private weak var followedWindow: NSWindow?
    private var reportedSight: Bool?
    private var appliedError: BrowserLoadError?
    private var appliedThemeKey: ThemeKey?
    var onShowWrite: (@MainActor () -> Void)?
    var onUpdateColors: (@MainActor () -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        messageLabel.alignment = .center
        let retry = retryButton, back = backButton, proceed = proceedButton
        for button in [retry, back, proceed] { button.target = self }
        detailsButton.action = #selector(toggleDetails)
        detailsButton.target = self
        detailsLabel.alignment = .center
        let stack = NSStackView(views: [titleLabel, messageLabel, retry, back, detailsButton, detailsLabel, proceed])
        stack.orientation = .vertical
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            density.bind(stack.centerYAnchor.constraint(equalTo: centerYAnchor)) { -BrowserMetrics.toolbarHeight },
            density.bind(stack.widthAnchor.constraint(lessThanOrEqualToConstant: 0)) { BrowserMetrics.promptMaxWidth },
        ])
        density.update { [titleLabel, messageLabel, detailsLabel] in
            if titleLabel.font != BrowserMetrics.errorTitleFont { titleLabel.font = BrowserMetrics.errorTitleFont }
            if messageLabel.font != BrowserMetrics.bodyFont { messageLabel.font = BrowserMetrics.bodyFont }
            if messageLabel.preferredMaxLayoutWidth != BrowserMetrics.promptMaxWidth {
                messageLabel.preferredMaxLayoutWidth = BrowserMetrics.promptMaxWidth
            }
            if detailsLabel.font != BrowserMetrics.bodyFont { detailsLabel.font = BrowserMetrics.bodyFont }
            if detailsLabel.preferredMaxLayoutWidth != BrowserMetrics.promptMaxWidth {
                detailsLabel.preferredMaxLayoutWidth = BrowserMetrics.promptMaxWidth
            }
            if stack.spacing != BrowserMetrics.overlayPadding { stack.spacing = BrowserMetrics.overlayPadding }
        }
        density.start()
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ error: BrowserLoadError) {
        if appliedError == error, !isHidden, !showsDetails {
            updateColors()
            return
        }
        appliedError = error
        let host = error.failingURL?.host()
        isCertificateInterstitial = error.isCertificateError && host != nil
        if isCertificateInterstitial, let host {
            if titleLabel.stringValue != Strings.certificateTitle { titleLabel.stringValue = Strings.certificateTitle }
            let msg = Strings.certificateMessage(host: host)
            if messageLabel.stringValue != msg { messageLabel.stringValue = msg }
            let proceedTitle = Strings.certificateProceed(host: host)
            if proceedButton.title != proceedTitle { proceedButton.title = proceedTitle }
            let details = Strings.certificateDetails(host: host, reason: error.message)
            if detailsLabel.stringValue != details { detailsLabel.stringValue = details }
        } else {
            if titleLabel.stringValue != Strings.loadFailedTitle { titleLabel.stringValue = Strings.loadFailedTitle }
            if messageLabel.stringValue != error.message { messageLabel.stringValue = error.message }
        }
        // retry-prompt-ok: loading again would send a form or reload a form's result (BR-R1); every other failure
        // reloads by itself (a network failure) or is the toolbar Reload's.
        let retryHidden = isCertificateInterstitial || !error.sentForm
        if retryButton.isHidden != retryHidden { retryButton.isHidden = retryHidden }
        let backHidden = !isCertificateInterstitial
        if backButton.isHidden != backHidden { backButton.isHidden = backHidden }
        showsDetails = false
        applyDetails()
        if isHidden { isHidden = false }
        onShowWrite?()
        updateColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let followedWindow { FrameScheduler.unfollowSight(of: followedWindow, owner: self) }
        followedWindow = window
        // The app's one occlusion observer tells this view (minimizing changes occlusion too).
        if let window { FrameScheduler.followSight(of: window, owner: self) { [weak self] in self?.reportSight() } }
        updateColors()
        reportSight()
    }

    override func viewDidHide() {
        super.viewDidHide()
        reportSight()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        reportSight()
    }

    /// Tells `onSightChanged` when the page's sight changed.
    private func reportSight() {
        let inSight = !isHiddenOrHasHiddenAncestor && window.map { !FrameScheduler.windowIsOutOfSight($0) } == true
        guard inSight != reportedSight else { return }
        reportedSight = inSight
        onSightChanged?(inSight)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    /// Opaque theme color: the failed page must not show through.
    private func updateColors() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let background = Palette.pageBackground
            let primary = Palette.textPrimary
            let secondary = Palette.textSecondary
            let key: ThemeKey?
            if let bgKey = ColorKey(background),
               let primaryKey = ColorKey(primary),
               let secondaryKey = ColorKey(secondary) {
                key = ThemeKey(background: bgKey, primary: primaryKey, secondary: secondaryKey, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedThemeKey == key { return }
            layer?.backgroundColor = background.cgColor
            titleLabel.textColor = primary
            messageLabel.textColor = secondary
            detailsLabel.textColor = secondary
            appliedThemeKey = key
            onUpdateColors?()
        }
    }

    #if DEBUG
    /// The title and message shown (`debug.browser.page_status`).
    var debugText: String { "\(titleLabel.stringValue)\n\(messageLabel.stringValue)" }
    #endif

    @objc private func retry() { onRetry?() }
    @objc private func goBack() { onBack?() }
    @objc private func proceed() { onProceed?() }

    @objc private func toggleDetails() {
        showsDetails.toggle()
        applyDetails()
    }

    /// Proceed and the details show only on the interstitial, after Show Details.
    private func applyDetails() {
        let detailsHidden = !isCertificateInterstitial
        if detailsButton.isHidden != detailsHidden { detailsButton.isHidden = detailsHidden }
        let buttonTitle = showsDetails ? Strings.certificateHideDetails : Strings.certificateShowDetails
        if detailsButton.title != buttonTitle { detailsButton.title = buttonTitle }
        let labelHidden = !(isCertificateInterstitial && showsDetails)
        if detailsLabel.isHidden != labelHidden { detailsLabel.isHidden = labelHidden }
        let proceedHidden = labelHidden || !offersProceed()
        if proceedButton.isHidden != proceedHidden { proceedButton.isHidden = proceedHidden }
    }

    /// Return on the interstitial goes Back to Safety. A key handler on the
    /// page, not a button key equivalent: a window-wide Return equivalent
    /// would also catch Return typed in another pane.
    override var acceptsFirstResponder: Bool { isCertificateInterstitial }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function])
        if isCertificateInterstitial, modifiers.isEmpty, event.keyCode == 36 || event.keyCode == 76 {
            goBack()
        } else {
            super.keyDown(with: event)
        }
    }
}
