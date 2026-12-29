import AppKit
import CmuxNextDesignTokens

/// A find pill's round button: borderless, ``FindPillMetrics/buttonSize`` square, with a
/// circular hover fill (and the accent tint while a toggle is on), the way Safari's find
/// buttons look on macOS 26.
final class FindPillButton: ClickableButton {
    private struct TitleRenderKey: Equatable {
        let title: String
        let font: NSFont
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(title: String, font: NSFont, ink: NSColor, appearance: NSAppearance) {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                resolved = ink.usingColorSpace(.extendedSRGB)
            }
            guard let resolved else { return nil }
            self.title = title
            self.font = font
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private var hovering = false {
        didSet { if hovering != oldValue { applyColors() } }
    }
    struct AppliedColorState: Equatable {
        let inkColor: CGColor
        let fillColor: CGColor
        let alpha: CGFloat
    }

    private struct IntrinsicSizeKey: Equatable {
        let title: String
        let attributedTitleLength: Int
        let font: NSFont?
    }

    private var tracking: NSTrackingArea?
    private var cachedIntrinsicKey: IntrinsicSizeKey?
    private(set) var appliedColorState: AppliedColorState?
    private(set) var cachedIntrinsicSize: NSSize?
    private(set) var cachedAttributedTitle: (title: String, font: NSFont, ink: NSColor, attributed: NSAttributedString)?
    private var renderedTitleKey: TitleRenderKey?
    var makeAttributedTitle: @MainActor (String, NSFont, NSColor) -> NSAttributedString = { text, font, ink in
        NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: ink])
    }

    init(image: NSImage?, title: String = "", toggle: Bool = false, target: AnyObject?, action: Selector) {
        super.init(frame: .zero)
        self.image = image
        self.title = title
        self.target = target
        self.action = action
        imagePosition = image == nil ? .noImage : .imageOnly
        if toggle { setButtonType(.pushOnPushOff) }
        isBordered = false
        wantsLayer = true
        // radius-allow: concentric with the capsule find pill (pill radius less the inset is half the button)
        layer?.cornerRadius = FindPillMetrics.buttonSize / 2 // radius-allow: concentric in the capsule pill
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: FindPillMetrics.buttonSize),
            widthAnchor.constraint(greaterThanOrEqualToConstant: FindPillMetrics.buttonSize),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var state: NSControl.StateValue {
        didSet { if state != oldValue { applyColors() } }
    }

    override var isEnabled: Bool {
        didSet { if isEnabled != oldValue { applyColors() } }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeInActiveApp])
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    /// Re-reads the theme's inks: secondary at rest, primary under the pointer, the lit glyph while on.
    func applyColors() {
        performWithTheme {
            let on = state == .on
            let ink = on ? Palette.litGlyph : (hovering && isEnabled ? Palette.textPrimary : Palette.textSecondary)
            let inkCG = ink.cgColor
            if !title.isEmpty {
                let font = Typography.system(.default, size: TypeScale.caption, weight: .semibold)
                let key = TitleRenderKey(title: title, font: font, ink: ink, appearance: effectiveAppearance)
                if key == nil || renderedTitleKey != key || attributedTitle.string != title {
                    let built = makeAttributedTitle(title, font, ink)
                    cachedIntrinsicKey = nil
                    cachedIntrinsicSize = nil
                    attributedTitle = built
                    cachedAttributedTitle = (title, font, ink, built)
                    renderedTitleKey = key
                }
            } else {
                cachedAttributedTitle = nil
                renderedTitleKey = nil
            }
            let fill: NSColor = on ? Palette.accent.withAlphaComponent(0.2) : (hovering && isEnabled && DesignSettings.shared.showsHoverFills ? Palette.hoverFill : .clear)
            let fillCG = fill.cgColor
            let nextAlpha: CGFloat = isEnabled ? 1 : 0.4
            let nextState = AppliedColorState(inkColor: inkCG, fillColor: fillCG, alpha: nextAlpha)
            if appliedColorState != nextState || layer?.backgroundColor != fillCG || alphaValue != nextAlpha {
                contentTintColor = ink
                if layer?.backgroundColor != fillCG { layer?.backgroundColor = fillCG }
                if alphaValue != nextAlpha { alphaValue = nextAlpha }
                appliedColorState = nextState
            }
        }
    }

    override var intrinsicContentSize: NSSize {
        if title.isEmpty {
            return NSSize(width: FindPillMetrics.buttonSize, height: FindPillMetrics.buttonSize)
        }
        let key = IntrinsicSizeKey(title: title, attributedTitleLength: attributedTitle.length, font: font)
        if cachedIntrinsicKey == key, let cachedIntrinsicSize { return cachedIntrinsicSize }
        let size = super.intrinsicContentSize
        let computed = NSSize(width: max(FindPillMetrics.buttonSize, size.width + 12), height: FindPillMetrics.buttonSize)
        cachedIntrinsicKey = key
        cachedIntrinsicSize = computed
        return computed
    }
}
