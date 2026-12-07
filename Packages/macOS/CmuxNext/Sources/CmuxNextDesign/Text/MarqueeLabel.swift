public import AppKit
public import CmuxNextDesignTokens

/// A one-line chrome label whose clipped end fades out (no ellipsis) and
/// whose hover marquee reveals the rest (`TitleFade`). Passive: it takes no
/// clicks and is not an accessibility element (its row names itself).
///
/// The view's frame is the text rect at rest. The leading fade uses
/// `leadingPadding` points left of it, which the owner keeps free (its
/// padding), so the view draws outside its bounds there.
public final class MarqueeLabel: NSView {
    private let text = ChromeTextLayer()
    private let gate: MotionGate
    private lazy var fade = TitleFade(textLayer: text, gate: gate)

    public var stringValue: String {
        get { text.string }
        set {
            guard newValue != text.string else { return }
            text.string = newValue
            needsLayout = true
        }
    }

    public var font: NSFont {
        get { text.font }
        set {
            guard newValue != text.font else { return }
            text.font = newValue
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }

    /// Set inside the owner's `performWithTheme`, so it resolves against
    /// the owner's theme scope.
    public var textColor: NSColor = .labelColor {
        didSet { text.foregroundColor = textColor.cgColor }
    }

    public var leadingPadding: CGFloat = 0 { didSet { if oldValue != leadingPadding { needsLayout = true } } }
    public var fadeWidth: CGFloat = Metrics.space6 { didSet { if oldValue != fadeWidth { needsLayout = true } } }
    /// Leading points that an overlay control draws over (a workspace row's left hover pin): the title stays in
    /// place and fades out behind it, mirroring `trailingOcclusion`.
    public var leadingOcclusion: CGFloat = 0 { didSet { if oldValue != leadingOcclusion { needsLayout = true } } }
    /// Trailing points that something draws over (a sidebar row's hover
    /// actions, cx-qno.22): the title stays where it is, fades out before
    /// them, and its marquee ends there. The frame never changes.
    public var trailingOcclusion: CGFloat = 0 { didSet { if oldValue != trailingOcclusion { needsLayout = true } } }
    /// The next layout fades the title's mask to a new occlusion as the actions over it fade in or out.
    private var fadesOcclusion = false
    private var occlusionFadeToken: MotionFade = .hover

    /// Sets `leadingOcclusion`, fading the title's start behind the overlay when `animated`.
    public func setLeadingOcclusion(_ occlusion: CGFloat, animated: Bool, token: MotionFade = .hoverReveal) {
        guard occlusion != leadingOcclusion else { return }
        if animated {
            fadesOcclusion = true
            occlusionFadeToken = token
        }
        leadingOcclusion = occlusion
    }

    /// Sets `trailingOcclusion`, fading the title's end to it when `animated`.
    public func setTrailingOcclusion(_ occlusion: CGFloat, animated: Bool) {
        guard occlusion != trailingOcclusion else { return }
        if animated { fadesOcclusion = true }
        trailingOcclusion = occlusion
    }

    /// - Parameters:
    ///   - gate: The owner's motion category (`Motion.sidebar`): the
    ///     marquee and fades obey its switch.
    ///   - frame: The text rect at rest.
    public init(gate: MotionGate, frame: NSRect = .zero) {
        self.gate = gate
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        // A rename's roll blurs the words in and out (`rollText(from:)`).
        layerUsesCoreImageFilters = true
        text.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull(), "mask": NSNull()]
        text.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        layer?.addSublayer(text)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    nonisolated public override var isFlipped: Bool { true }
    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: ceil(text.textWidth), height: ceil(font.ascender - font.descender + font.leading))
    }

    /// The whole title does not fit.
    public var isTruncated: Bool { fade.geometry?.isTruncated ?? false }
    public var isMarqueeActive: Bool { fade.isMarqueeActive }

    /// Starts the hover marquee (after its delay). False when the title
    /// fits or motion is reduced or off.
    @discardableResult
    public func startMarquee() -> Bool {
        layoutSubtreeIfNeeded()
        return fade.startMarquee()
    }

    public func stopMarquee() { fade.stopMarquee() }

    /// Rolls from `old` to the string just set, as the agent chat's live line rolls a new tool
    /// call (`MotionGate.rollTitle`). Call before the next layout. False when it does not animate.
    @discardableResult
    public func rollText(from old: String) -> Bool { gate.rollTitle(text, from: old, flipped: isFlipped, in: self) }

    /// Ends a running roll at once (`MotionGate.cancelTitleRoll`).
    public func cancelRoll() { gate.cancelTitleRoll(text) }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        text.contentsScale = window?.backingScaleFactor ?? 2
    }

    public override func layout() {
        super.layout()
        let geometry = TitleFadeGeometry(
            textWidth: text.textWidth, span: bounds.width, visibleWidth: max(0, bounds.width - trailingOcclusion),
            leadingPadding: leadingPadding, trailingPadding: 0, fadeWidth: fadeWidth,
            wordStarts: text.wordStarts, leadingOcclusion: leadingOcclusion
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.apply(geometry, frame: bounds, animated: fadesOcclusion, fadeToken: occlusionFadeToken)
        CATransaction.commit()
        fadesOcclusion = false
        occlusionFadeToken = .hover
    }
}
