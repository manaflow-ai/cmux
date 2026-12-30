public import AppKit
import CmuxTheme

/// The one Sign In button: every place that says to sign in shows it beside the words, so the
/// person signs in with one click instead of looking for where to (Lawrence, msg 3790).
///
/// It draws as a dialog's default button (``CmuxDialogButtonLook`` `.default`: the theme's solid
/// accent fill and its on-accent ink, 4.5:1 in light and dark) at the density's control size
/// (``SignInButtonMetrics``). The caller passes what signing in means there (cmux, a harness, a
/// provider); the button only runs it.
///
/// ```swift
/// let button = SignInButton { services.signIn() }
/// stack.addArrangedSubview(button)
/// ```
@MainActor
public final class SignInButton: ClickableButton {
    /// The default title, "Sign In".
    public nonisolated static var defaultTitle: String { String(localized: "signIn.button", defaultValue: "Sign In", bundle: .localizedModule) }
    /// The identifier every Sign In button carries, so automation and tests find it.
    public static let identifier = NSUserInterfaceItemIdentifier("cmux.signIn.button")

    /// What a click runs.
    public var onSignIn: @MainActor () -> Void
    /// The title shown.
    public private(set) var signInTitle: String
    private struct TitleRenderKey: Equatable {
        let text: String
        let textSize: CGFloat
        let ink: ThemeRGB
    }
    private struct LayoutSizeKey: Equatable {
        let text: String
        let textSize: CGFloat
        let paddingX: CGFloat
        let height: CGFloat
    }

    /// The density the button reads its sizes from; nil reads the app's (``DensityTokens/active``).
    public var density: DensityTokens? { didSet { if density != oldValue { refresh() } } }
    private var isHovering = false { didSet { if isHovering != oldValue { refresh() } } }
    private var tracking: NSTrackingArea?
    private lazy var heightConstraint = heightAnchor.constraint(equalToConstant: metrics.height)
    private var renderedTitleKey: TitleRenderKey?
    private var sizedLayoutKey: LayoutSizeKey?
    private var cachedTitleWidth: (text: String, textSize: CGFloat, width: CGFloat)?
    var makeAttributedTitle: @MainActor (String, NSFont, NSColor) -> NSAttributedString = { text, font, ink in
        NSAttributedString(string: text, attributes: [.foregroundColor: ink, .font: font])
    }
    var measureTitleWidth: @MainActor (NSAttributedString) -> CGFloat = { ceil($0.size().width) }

    /// A button titled `title` that runs `onSignIn` when clicked.
    /// - Parameters:
    ///   - title: The title, "Sign In" by default; a place may name what it signs in to ("Sign In to Claude").
    ///   - onSignIn: Starts the sign-in this place needs.
    public init(title: String = SignInButton.defaultTitle, onSignIn: @escaping @MainActor () -> Void) {
        signInTitle = title
        self.onSignIn = onSignIn
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .regularSquare
        focusRingType = .exterior
        wantsLayer = true
        identifier = Self.identifier
        setAccessibilityLabel(title)
        target = self
        action = #selector(click)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        heightConstraint.isActive = true
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Draws the disabled title in the look's disabled ink, not AppKit's faded label.
    public override class var cellClass: AnyClass? {
        get { OwnInkButtonCell.self }
        set {}
    }

    /// The sizes the button draws at now.
    public var metrics: SignInButtonMetrics {
        SignInButtonMetrics(density: density ?? DensityTokens.active, cornerRadius: Metrics.buttonCornerRadius, scale: Metrics.scale(1), cache: Metrics.memo.core)
    }

    /// Shows a new title in place.
    public func retitle(_ title: String) {
        guard title != signInTitle else { return }
        signInTitle = title
        setAccessibilityLabel(title)
        refresh()
    }

    @objc private func click() { onSignIn() }

    public override var isEnabled: Bool { didSet { if isEnabled != oldValue { refresh() } } }
    public override var isHighlighted: Bool { didSet { if isHighlighted != oldValue { refresh() } } }
    public override var acceptsFirstResponder: Bool { true }
    public override var canBecomeKeyView: Bool { true }

    public override var intrinsicContentSize: NSSize {
        let metrics = metrics
        let matchesRendered = renderedTitleKey?.text == signInTitle && renderedTitleKey?.textSize == metrics.textSize
        let width: CGFloat
        if matchesRendered, let cached = cachedTitleWidth, cached.text == signInTitle, cached.textSize == metrics.textSize {
            width = cached.width
        } else {
            width = measureTitleWidth(attributedTitle)
            if matchesRendered {
                cachedTitleWidth = (signInTitle, metrics.textSize, width)
            }
        }
        return NSSize(width: width + metrics.paddingX * 2, height: metrics.height)
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeInKeyWindow])
    }

    public override func mouseEntered(with event: NSEvent) { isHovering = true }
    public override func mouseExited(with event: NSEvent) { isHovering = false }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refresh()
    }

    /// The colors the button draws in now: a dialog's default button in its theme scope.
    var look: CmuxDialogButtonLook {
        let state: CmuxDialogButtonLook.State = isHighlighted ? .pressed : isHovering ? .hover : .rest
        return performWithTheme {
            let tokens = ThemeContext.active ?? ThemeScope.app.tokens
            // A Sign In button sits on a page or pane, not a dialog card: its disabled fill fades toward the window.
            return CmuxDialogButtonLook(role: .default, tokens: tokens, state: state, isEnabled: isEnabled,
                                        card: CmuxDialogButtonLook.windowSurfaces(tokens))
        }
    }

    func refresh() {
        let metrics = metrics
        let state: CmuxDialogButtonLook.State = isHighlighted ? .pressed : isHovering ? .hover : .rest
        performWithTheme {
            let tokens = ThemeContext.active ?? ThemeScope.app.tokens
            let look = CmuxDialogButtonLook(role: .default, tokens: tokens, state: state, isEnabled: isEnabled,
                                            card: CmuxDialogButtonLook.windowSurfaces(tokens))
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.backgroundColor = look.fill.nsColor.cgColor
            layer?.cornerRadius = metrics.cornerRadius
            CATransaction.commit()
            let titleKey = TitleRenderKey(text: signInTitle, textSize: metrics.textSize, ink: look.title)
            let titleStringMismatch = attributedTitle.string != signInTitle
            if renderedTitleKey != titleKey || titleStringMismatch {
                let previousTitleKey = renderedTitleKey
                let font = NSFont.systemFont(ofSize: metrics.textSize, weight: .semibold)
                attributedTitle = makeAttributedTitle(signInTitle, font, look.title.nsColor)
                renderedTitleKey = titleKey
                if titleStringMismatch || previousTitleKey?.text != signInTitle || previousTitleKey?.textSize != metrics.textSize {
                    cachedTitleWidth = nil
                }
            }
        }
        if heightConstraint.constant != metrics.height { heightConstraint.constant = metrics.height }
        let layoutKey = LayoutSizeKey(text: signInTitle, textSize: metrics.textSize, paddingX: metrics.paddingX, height: metrics.height)
        if sizedLayoutKey != layoutKey {
            sizedLayoutKey = layoutKey
            invalidateIntrinsicContentSize()
        }
    }
}
