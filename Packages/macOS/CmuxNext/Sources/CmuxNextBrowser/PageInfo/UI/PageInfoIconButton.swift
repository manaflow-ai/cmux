import AppKit
import CmuxNextDesign

/// Small square icon button (close, back) with gray hover.
final class PageInfoIconButton: NSButton {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init(_ color: NSColor) {
            let resolved = color.usingColorSpace(.sRGB) ?? color
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct AppliedColorKey: Equatable {
        let isHovering: Bool
        let cornerRadius: CGFloat
        let fill: ColorKey
        let tint: ColorKey
    }

    private let handler: () -> Void
    private var tracking: NSTrackingArea?
    private var appliedColorKey: AppliedColorKey?
    var onApplyColors: (@MainActor () -> Void)?

    init(symbol: String, label: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        focusRingType = .none
        image = PageInfoStyle.symbol(symbol, size: PageInfoStyle.iconSize - 2)
        setAccessibilityLabel(label)
        wantsLayer = true
        layer?.cornerRadius = PageInfoStyle.buttonCornerRadius
        layer?.cornerCurve = .continuous
        target = self
        action = #selector(press)
        let side = PageInfoStyle.iconButtonSide
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: side), heightAnchor.constraint(equalToConstant: side)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func press() { handler() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeAlways])
    }

    var isHovering = false {
        didSet {
            guard isHovering != oldValue else { return }
            applyColors()
        }
    }

    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    func applyColors() {
        let cornerRadius = PageInfoStyle.buttonCornerRadius
        performWithTheme {
            let fill: NSColor = isHovering ? PageInfoStyle.hover : .clear
            let tint = PageInfoStyle.secondaryText
            let key = AppliedColorKey(
                isHovering: isHovering,
                cornerRadius: cornerRadius,
                fill: ColorKey(fill),
                tint: ColorKey(tint)
            )
            guard appliedColorKey != key else { return }
            appliedColorKey = key
            layer?.cornerRadius = cornerRadius
            layer?.backgroundColor = fill.cgColor
            contentTintColor = tint
            onApplyColors?()
        }
    }
}
