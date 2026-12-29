import AppKit
import CmuxNextDesign

/// Text button for prompts and error pages. `prominent` uses a stronger
/// gray fill instead of the system accent.
class ChromeTextButton: ClickableButton {
    private let density = DensityBinding()
    private let prominent: Bool
    private var hover: PointerHover?
    private var isHovering: Bool { hover?.isHovering ?? false }
    private var titleText = ""
    private(set) var cachedTitleKey: (text: String, font: NSFont, ink: NSColor)?
    private(set) var cachedIntrinsicWidth: (text: String, font: NSFont, padding: CGFloat, width: CGFloat)?

    init(title: String, prominent: Bool, action: Selector?, target: AnyObject?) {
        self.prominent = prominent
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .regularSquare
        self.action = action
        self.target = target
        wantsLayer = true
        density.bind(heightAnchor.constraint(equalToConstant: 0)) { BrowserMetrics.controlHeight }.isActive = true
        titleText = title
        density.update { [weak self] in
            guard let self else { return }
            layer?.cornerRadius = Metrics.buttonCornerRadius(proportionalTo: BrowserMetrics.controlHeight)
            applyTitle()
            invalidateIntrinsicContentSize()
        }
        density.start()
        hover = PointerHover(self) { [weak self] _ in self?.updateFill(animated: true) }
        updateFill()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isHighlighted: Bool { didSet { if isHighlighted != oldValue { updateFill() } } }

    /// The themed title: a plain `title` write would be replaced by the old
    /// text at the next repaint (hover, appearance change).
    override var title: String {
        get { titleText }
        set {
            guard newValue != titleText else { return }
            titleText = newValue
            cachedIntrinsicWidth = nil
            applyTitle()
            invalidateIntrinsicContentSize()
        }
    }

    override var intrinsicContentSize: NSSize {
        let font = prominent ? BrowserMetrics.emphasizedFont : BrowserMetrics.bodyFont
        let padding = BrowserMetrics.overlayPadding
        if let cached = cachedIntrinsicWidth,
           cached.text == titleText,
           cached.font == font,
           cached.padding == padding {
            return NSSize(width: cached.width, height: BrowserMetrics.controlHeight)
        }
        let size = attributedTitle.size()
        let width = ceil(size.width) + padding * 2
        cachedIntrinsicWidth = (titleText, font, padding, width)
        return NSSize(width: width, height: BrowserMetrics.controlHeight)
    }

    override func viewDidHide() {
        super.viewDidHide()
        hover?.refresh()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        hover?.refresh()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateFill()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hover?.refresh()
        updateFill()
    }

    private func applyTitle() {
        performWithTheme {
            let ink = Palette.textPrimary
            let font = prominent ? BrowserMetrics.emphasizedFont : BrowserMetrics.bodyFont
            if cachedTitleKey?.text == titleText, cachedTitleKey?.font == font, cachedTitleKey?.ink == ink {
                return
            }
            let sizeChanged = cachedTitleKey?.text != titleText || cachedTitleKey?.font != font
            cachedTitleKey = (titleText, font, ink)
            if sizeChanged { cachedIntrinsicWidth = nil }
            attributedTitle = NSAttributedString(string: titleText, attributes: [
                .foregroundColor: ink,
                .font: font,
            ])
        }
    }

    private func updateFill(animated: Bool = false) {
        performWithTheme {
            var color = prominent ? Palette.selectionFill : Palette.hoverFill
            if isHighlighted || isHovering {
                color = prominent ? Palette.focusRing.withAlphaComponent(0.35) : Palette.selectionFill
            }
            if let layer { ChromeHover.paint(layer, color, animated: animated && window != nil, pressed: isHighlighted) }
        }
        applyTitle()
    }
}
