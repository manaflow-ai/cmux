public import AppKit

/// What a pane shows for a tab whose one view another window shows (two windows on one space,
/// plans/cmux-next/spaces-overhaul-DESIGN.md rule 6): a page, a chat or a browser draws in one
/// place, so this window says where it is and offers to take it.
public final class TabShownElsewhereView: NSView, PaneCommitMotionPicture {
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
        let secondary: ColorKey
        let scale: CGFloat
    }

    private let label: ChromeLabel
    private let button: NSButton
    private let onShowHere: @MainActor () -> Void
    private var appliedColorKey: AppliedColorKey?
    var onApplyColors: (@MainActor () -> Void)?

    /// `message` says where the tab is; `action` names the button that takes it (the app's strings).
    public init(message: String, action: String, onShowHere: @escaping @MainActor () -> Void) {
        label = ChromeLabel(labelWithString: message)
        button = NSButton(title: action, target: nil, action: nil)
        self.onShowHere = onShowHere
        super.init(frame: .zero)
        wantsLayer = true
        label.font = Typography.system(.default, size: TypeScale.body, weight: TypeScale.emphasis)
        label.lineBreakMode = .byTruncatingTail
        button.bezelStyle = .rounded
        (button.target, button.action) = (self, #selector(showHere))
        let stack = NSStackView(views: [label, button])
        stack.orientation = .vertical
        stack.spacing = 10
        stack.alignment = .centerX
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(label.stringValue)
        applyColors()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { nil }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    /// Takes the tab's view into this window (the button; tests).
    @objc public func showHere() { onShowHere() }

    func applyColors() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let secondary = Palette.textSecondary
            let key = ColorKey(secondary).map { AppliedColorKey(secondary: $0, scale: scale) }
            if let key, appliedColorKey == key { return }
            label.textColor = secondary
            appliedColorKey = key
            onApplyColors?()
        }
    }
}
