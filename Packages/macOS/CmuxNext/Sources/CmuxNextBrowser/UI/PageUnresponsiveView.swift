import AppKit
import CmuxNextDesign

/// The "Page unresponsive" choice, as a glass card over the page: Wait
/// restarts the engine's hang timer, Exit page ends the renderer (the tab
/// then shows `PageGoneView`). Shown only while the engine reports the hang.
final class PageUnresponsiveView: NSView {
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

    private struct AppliedColorKey: Equatable {
        let primary: ColorKey
        let secondary: ColorKey
        let scale: CGFloat
    }

    var onWait: (() -> Void)?
    var onExit: (() -> Void)?
    private let titleLabel = ChromeLabel(labelWithString: Strings.pageUnresponsiveTitle)
    private let messageLabel = ChromeLabel(wrappingLabelWithString: Strings.pageUnresponsiveMessage)
    private let density = DensityBinding()
    /// The card's material: glass, or opaque under Reduce Transparency.
    private(set) var glass: OverlaySurfaceView?
    private var appliedColorKey: AppliedColorKey?
    var onApplyColors: (@MainActor () -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityIdentifier(BrowserChromeView.pageUnresponsiveIdentifier)
        messageLabel.maximumNumberOfLines = 4
        let exit = ChromeTextButton(title: Strings.pageUnresponsiveExit, prominent: false, action: #selector(exitPage), target: self)
        exit.setAccessibilityIdentifier(BrowserChromeView.pageUnresponsiveExitIdentifier)
        let wait = ChromeTextButton(title: Strings.pageUnresponsiveWait, prominent: true, action: #selector(waitForPage), target: self)
        wait.setAccessibilityIdentifier(BrowserChromeView.pageUnresponsiveWaitIdentifier)
        let buttons = NSStackView(views: [exit, wait])
        let stack = NSStackView(views: [titleLabel, messageLabel, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = OverlayBackingView()
        content.addSubview(stack)
        let glass = Glass.makeOverlayPanel(content: content, cornerRadius: Metrics.buttonContainer(padding: BrowserMetrics.overlayPadding).outerRadius, tone: .neutralGlass(.transient))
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
            density.bind(widthAnchor.constraint(greaterThanOrEqualToConstant: 0).prioritized(.init(450))) { BrowserMetrics.promptMinWidth },
        ])
        density.update { [titleLabel, messageLabel] in
            let padding = BrowserMetrics.overlayPadding
            let titleFont = BrowserMetrics.emphasizedFont
            if titleLabel.font != titleFont { titleLabel.font = titleFont }
            let messageFont = BrowserMetrics.bodyFont
            if messageLabel.font != messageFont { messageLabel.font = messageFont }
            let maxWidth = BrowserMetrics.promptMaxWidth - padding * 2
            if messageLabel.preferredMaxLayoutWidth != maxWidth { messageLabel.preferredMaxLayoutWidth = maxWidth }
            let itemSpacing = BrowserMetrics.itemSpacing
            if buttons.spacing != itemSpacing { buttons.spacing = itemSpacing }
            if stack.spacing != padding { stack.spacing = padding }
            let insets = NSEdgeInsets(top: padding, left: padding, bottom: padding, right: padding)
            if stack.edgeInsets.top != insets.top || stack.edgeInsets.left != insets.left
                || stack.edgeInsets.bottom != insets.bottom || stack.edgeInsets.right != insets.right {
                stack.edgeInsets = insets
            }
            let radius = Metrics.buttonContainer(padding: padding).outerRadius
            if glass.cornerRadius != radius {
                glass.cornerRadius = Metrics.buttonContainer(padding: padding).outerRadius
            }
        }
        density.start()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    func applyColors() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let primary = Palette.textPrimary
            let secondary = Palette.textSecondary
            let key: AppliedColorKey?
            if let primaryKey = ColorKey(primary), let secondaryKey = ColorKey(secondary) {
                key = AppliedColorKey(primary: primaryKey, secondary: secondaryKey, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedColorKey == key { return }
            titleLabel.textColor = primary
            messageLabel.textColor = secondary
            glass?.applyTheme()
            appliedColorKey = key
            onApplyColors?()
        }
    }

    @objc private func waitForPage() { onWait?() }
    @objc private func exitPage() { onExit?() }
}
