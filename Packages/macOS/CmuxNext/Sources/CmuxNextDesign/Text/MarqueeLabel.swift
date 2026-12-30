public import AppKit
import CmuxNextDesignTokens

/// A one-line chrome label whose clipped end fades out (no ellipsis) and
/// whose hover marquee reveals the rest (`TitleFade`). Passive: it takes no
/// clicks and is not an accessibility element (its row names itself).
///
/// The view's frame is the text rect at rest. The leading fade uses
/// `leadingPadding` points left of it, which the owner keeps free (its
/// padding), so the view draws outside its bounds there.
public final class MarqueeLabel: NSView {
    struct LayoutState: Equatable {
        let bounds: NSRect
        let geometry: TitleFadeGeometry
    }

    private let text = ChromeTextLayer()
    private let gate: MotionGate
    private lazy var fade = TitleFade(textLayer: text, gate: gate)
    private(set) var appliedLayoutState: LayoutState?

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
        didSet {
            let nextColor = textColor.cgColor
            if text.foregroundColor != nextColor { text.foregroundColor = nextColor }
        }
    }

    public var leadingPadding: CGFloat = 0 { didSet { if oldValue != leadingPadding { needsLayout = true } } }
    public var fadeWidth: CGFloat = Metrics.space6 { didSet { if oldValue != fadeWidth { needsLayout = true } } }
    /// Trailing points that something draws over (a sidebar row's hover
    /// actions, cx-qno.22): the title stays where it is, fades out before
    /// them, and its marquee ends there. The frame never changes.
    public var trailingOcclusion: CGFloat = 0 { didSet { if oldValue != trailingOcclusion { needsLayout = true } } }
    /// The next layout fades the title's end to a new `trailingOcclusion`
    /// (Motion `hover`), as the actions over it fade in or out.
    private var fadesOcclusion = false

    /// Sets `trailingOcclusion`, fading the title's end to it when `animated`.
    public func setTrailingOcclusion(_ occlusion: CGFloat, animated: Bool) {
        guard occlusion != trailingOcclusion else { return }
        fadesOcclusion = animated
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
        text.contentsScale = WindowlessScale.current ?? 2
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
        let scale = window?.backingScaleFactor ?? 2
        if text.contentsScale != scale { text.contentsScale = scale }
    }

    public override func layout() {
        super.layout()
        let textWidth = text.textWidth
        let visibleWidth = max(0, bounds.width - trailingOcclusion)
        let geometry = TitleFadeGeometry(
            textWidth: textWidth, span: bounds.width, visibleWidth: visibleWidth,
            leadingPadding: leadingPadding, trailingPadding: 0, fadeWidth: fadeWidth,
            wordStarts: textWidth > visibleWidth ? text.wordStarts : []
        )
        let nextState = LayoutState(bounds: bounds, geometry: geometry)
        let maskReady = geometry.isTruncated ? (text.mask != nil) : (text.mask == nil)
        if !fadesOcclusion,
           !isMarqueeActive,
           text.animation(forKey: TitleFade.keyPath) == nil,
           appliedLayoutState == nextState,
           fade.geometry == geometry,
           maskReady,
           text.frame.origin == bounds.origin,
           text.frame.height == bounds.height,
           text.frame.width == geometry.layerWidth(marquee: false) {
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.apply(geometry, frame: bounds, animated: fadesOcclusion)
        CATransaction.commit()
        fadesOcclusion = false
        appliedLayoutState = nextState
    }
}
