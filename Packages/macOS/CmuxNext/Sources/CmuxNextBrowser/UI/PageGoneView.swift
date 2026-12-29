import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// The "sad tab": the page's content process ended. Covers the content
/// area (child-window pages get an occlusion hole there, so this view is
/// what the pane shows) and offers Reload, which starts a new process on the
/// same URL and history.
final class PageGoneView: NSView {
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
        let tertiary: ColorKey
        let scale: CGFloat
    }

    var onReload: (() -> Void)?
    private let symbol = NSImageView()
    private let titleLabel = ChromeLabel(labelWithString: "")
    private let messageLabel = ChromeLabel(wrappingLabelWithString: "")
    private let codeLabel = NSTextField(labelWithString: "")
    // retry-prompt-ok: the page crashed or was ended from outside (Exit on "Page unresponsive", Activity Monitor); a
    // reload by itself could crash again in a loop or undo that choice. A memory end reloads once by itself (exitRecovery).
    private let reloadButton = ChromeTextButton(title: Strings.pageGoneReload, prominent: true, action: #selector(reload), target: nil)
    private let density = DensityBinding()
    private var appliedExit: BrowserProcessExit?
    private var renderedSymbolSide: CGFloat?
    private var appliedThemeKey: ThemeKey?
    var onShowWrite: (@MainActor () -> Void)?
    var onUpdateColors: (@MainActor () -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityIdentifier(BrowserChromeView.pageGoneIdentifier)
        messageLabel.alignment = .center
        codeLabel.isSelectable = true
        codeLabel.focusRingType = .none
        let reload = reloadButton
        reload.target = self
        reload.setAccessibilityIdentifier(BrowserChromeView.pageGoneReloadIdentifier)
        let stack = NSStackView(views: [symbol, titleLabel, messageLabel, reload, codeLabel])
        stack.orientation = .vertical
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            density.bind(stack.centerYAnchor.constraint(equalTo: centerYAnchor)) { -BrowserMetrics.toolbarHeight },
            density.bind(stack.widthAnchor.constraint(lessThanOrEqualToConstant: 0)) { BrowserMetrics.promptMaxWidth },
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
        ])
        density.update { [weak self, titleLabel, messageLabel, codeLabel, symbol] in
            if titleLabel.font != BrowserMetrics.errorTitleFont { titleLabel.font = BrowserMetrics.errorTitleFont }
            if messageLabel.font != BrowserMetrics.bodyFont { messageLabel.font = BrowserMetrics.bodyFont }
            if codeLabel.font != BrowserMetrics.captionFont { codeLabel.font = BrowserMetrics.captionFont }
            if messageLabel.preferredMaxLayoutWidth != BrowserMetrics.promptMaxWidth {
                messageLabel.preferredMaxLayoutWidth = BrowserMetrics.promptMaxWidth
            }
            let iconSide = CGFloat.iconRowSize(forLabelPointSize: BrowserMetrics.errorTitleFont.pointSize * 1.6)
            if self?.renderedSymbolSide != iconSide || symbol.image == nil {
                // chrome-icons: allow a page body, not toolbar chrome
                symbol.image = NSImage.icon(.statusWarning, size: iconSide)
                self?.renderedSymbolSide = iconSide
            }
            if stack.spacing != BrowserMetrics.overlayPadding { stack.spacing = BrowserMetrics.overlayPadding }
        }
        density.start()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ exit: BrowserProcessExit) {
        if appliedExit == exit, !isHidden {
            updateColors()
            return
        }
        appliedExit = exit
        // A Chromium tab says what Chrome's sad tab says.
        let chromium = exit.engine == .cef
        let nextTitle = chromium ? Strings.pageGoneChromiumTitle : Strings.pageGoneTitle(exit.reason)
        if titleLabel.stringValue != nextTitle { titleLabel.stringValue = nextTitle }
        let nextMessage = chromium ? Strings.pageGoneChromiumMessage : Strings.pageGoneMessage(exit.reason)
        if messageLabel.stringValue != nextMessage { messageLabel.stringValue = nextMessage }
        if let code = exit.codeDescription {
            let nextCode = Strings.pageGoneErrorCode(code)
            if codeLabel.stringValue != nextCode { codeLabel.stringValue = nextCode }
            if codeLabel.isHidden { codeLabel.isHidden = false }
        } else if !codeLabel.isHidden {
            codeLabel.isHidden = true
        }
        if isHidden { isHidden = false }
        onShowWrite?()
        updateColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let background = Palette.pageBackground
            let primary = Palette.textPrimary
            let secondary = Palette.textSecondary
            let tertiary = Palette.textTertiary
            let key: ThemeKey?
            if let bgKey = ColorKey(background),
               let primaryKey = ColorKey(primary),
               let secondaryKey = ColorKey(secondary),
               let tertiaryKey = ColorKey(tertiary) {
                key = ThemeKey(background: bgKey, primary: primaryKey, secondary: secondaryKey,
                               tertiary: tertiaryKey, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedThemeKey == key { return }
            layer?.backgroundColor = background.cgColor
            symbol.contentTintColor = secondary
            titleLabel.textColor = primary
            messageLabel.textColor = secondary
            codeLabel.textColor = tertiary
            appliedThemeKey = key
            onUpdateColors?()
        }
    }

    @objc private func reload() { onReload?() }

    #if DEBUG
    /// `debug.browser.page_status`: the title, the message and the button the sad tab shows.
    var debugText: String { "\(titleLabel.stringValue)\n\(messageLabel.stringValue)\n\(reloadButton.isHidden ? "" : reloadButton.title)" }

    /// Presses Reload through its button, as a click does.
    func pressReload() { reloadButton.performClick(nil) }
    #endif
}
