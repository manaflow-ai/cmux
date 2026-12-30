public import AppKit

/// A separator line for AppKit chrome (use instead of `NSBox.separator`,
/// whose system color ignores the theme scope and `appearance.borders`):
/// it fills with `Palette.separator` in its theme scope, which is clear
/// under borders none, and keeps its size either way.
public final class HairlineView: NSView {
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

    private var appliedSeparatorKey: ColorKey?
    var onApplyLayer: (@MainActor () -> Void)?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    nonisolated public override var wantsUpdateLayer: Bool { true }

    public override func updateLayer() {
        performWithTheme {
            let separator = Palette.separator
            let key = ColorKey(separator)
            if let key, appliedSeparatorKey == key, layer?.backgroundColor != nil { return }
            layer?.backgroundColor = separator.cgColor
            appliedSeparatorKey = key
            onApplyLayer?()
        }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { needsDisplay = true }
    }
}
