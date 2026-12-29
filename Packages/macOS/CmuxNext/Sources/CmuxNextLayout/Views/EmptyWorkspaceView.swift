public import AppKit
public import CmuxNextDesign

/// The empty state of a workspace with no pane: a blank page, no wordmark or title. On this Mac a new
/// one opens its composer instead (`EmptyWorkspaceRepair.check`, `opensFirstTab`). A failed first
/// tab says why and that Return tries again (cx-tzlqb).
/// With no pane there is no tab strip, so its top row is titlebar space: a
/// press there moves the window (Leo, 2026-11-03: "i also can't drag from
/// this top area at all").
public final class EmptyWorkspaceView: NSView, TitlebarPressDeciding {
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
        let secondary: ColorKey
        let scale: CGFloat
    }

    public var onNew: (() -> Void)?
    /// Why the workspace's first terminal did not start; nil hides the line.
    public var failure: String? {
        didSet {
            guard failure != oldValue else { return }
            detailLabel.stringValue = failure.map(LayoutStrings.emptyWorkspaceFailed) ?? ""
            detailLabel.isHidden = failure == nil
        }
    }

    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private var appliedThemeKey: ThemeKey?
    var onApplyColors: (@MainActor () -> Void)?

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        build()
    }

    public convenience init(onNew: (() -> Void)? = nil) {
        self.init(frame: .zero)
        self.onNew = onNew
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override public var acceptsFirstResponder: Bool { true }

    private func build() {
        let detail = detailLabel
        detail.font = Typography.body
        detail.alignment = .center
        detail.isSelectable = true
        detail.focusRingType = .none
        detail.isHidden = true
        detail.preferredMaxLayoutWidth = 520

        let stack = NSStackView(views: [detail])
        stack.orientation = .vertical
        stack.spacing = Metrics.space3
        stack.alignment = .centerX
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: Metrics.space6),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Metrics.space6),
        ])
        applyColors()
    }

    /// The failure line wraps to the view's width (at most 520 pt), so its
    /// height fits a narrow pane.
    override public func layout() {
        let width = min(520, max(0, bounds.width - 2 * Metrics.space6))
        if detailLabel.preferredMaxLayoutWidth != width { detailLabel.preferredMaxLayoutWidth = width }
        super.layout()
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    override public func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyColors()
    }

    /// Colors resolve in this view's theme scope (its workspace's theme), and
    /// again when the theme or the window changes.
    private func applyColors() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let secondary = Palette.textSecondary
            let key = ColorKey(secondary).map { ThemeKey(secondary: $0, scale: scale) }
            if let key, appliedThemeKey == key { return }
            detailLabel.textColor = secondary
            appliedThemeKey = key
            onApplyColors?()
        }
    }

    override public func keyDown(with event: NSEvent) {
        if Self.isPlainReturn(event) {
            onNew?()
            return
        }
        super.keyDown(with: event)
    }

    override public func performKeyEquivalent(with event: NSEvent) -> Bool {
        if Self.isPlainReturn(event) {
            onNew?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// `TitlebarDragPolicy` asks only for points in the top row.
    public func titlebarPress(atWindowPoint windowPoint: CGPoint) -> TitlebarPress { .movesWindow }

    private static func isPlainReturn(_ event: NSEvent) -> Bool {
        (event.keyCode == 36 || event.keyCode == 76)
            && event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
    }
}
