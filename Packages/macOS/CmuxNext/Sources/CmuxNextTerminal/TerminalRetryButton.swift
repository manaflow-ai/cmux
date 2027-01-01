import AppKit
import CmuxNextDesign

/// "Retry" above the status banner once a terminal view's attach kept failing
/// (cx-wwtam; it still retries by itself): a re-attach now. A click or a key in
/// the terminal does the same; the button says so where it can be seen.
/// Styled like ``TerminalRestartButton``.
final class TerminalRetryButton: ClickableButton {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        @MainActor
        init?(_ color: NSColor, in appearance: NSAppearance) {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                resolved = color.usingColorSpace(.extendedSRGB)
            }
            guard let resolved else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct TintKey: Equatable {
        let tint: ColorKey
        let bezel: ColorKey
        let scale: CGFloat
    }

    var onRetry: (@MainActor () -> Void)?
    private var appliedTintKey: TintKey?
    var onApplyThemeTint: (@MainActor () -> Void)?

    override var contentTintColor: NSColor? {
        didSet { appliedTintKey = nil }
    }

    override var bezelColor: NSColor? {
        didSet { appliedTintKey = nil }
    }

    init() {
        let title = ModuleResourceBundle.terminal.text("terminal.retry.button", defaultValue: "Retry")
        super.init(frame: .zero)
        self.title = title
        image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        imagePosition = .imageLeading
        bezelStyle = .rounded
        font = .systemFont(ofSize: 12, weight: .medium)
        setAccessibilityLabel(title)
        target = self
        action = #selector(clicked)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyThemeTint()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyThemeTint()
        needsDisplay = true
    }

    private func applyThemeTint() {
        performWithTheme {
            let tint = Palette.textSecondary
            let bezel = Palette.selectionFill
            let scale = window?.backingScaleFactor ?? 2
            let key: TintKey?
            if let tKey = ColorKey(tint, in: effectiveAppearance),
               let bKey = ColorKey(bezel, in: effectiveAppearance) {
                key = TintKey(tint: tKey, bezel: bKey, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedTintKey == key { return }
            contentTintColor = tint
            bezelColor = bezel
            appliedTintKey = key
            onApplyThemeTint?()
        }
    }

    /// Visible only while the view is disconnected and its attach kept failing
    /// (never for an administrator's block: it cannot reconnect), and not while the
    /// label under it still `waiting` out its reveal delay.
    func show(_ status: TerminalConnectionStatus, waiting: Bool = false) {
        let nextHidden = waiting || !Self.shows(status)
        if isHidden != nextHidden { isHidden = nextHidden }
    }

    /// Whether `status` shows the button (the host builds it the first time one does).
    static func shows(_ status: TerminalConnectionStatus) -> Bool {
        switch status {
        case .disconnected(.turnedOffByOrganization, _), .disconnected(.terminalClosed, _): false
        case .disconnected(_, reconnecting: false): true
        case .connected, .restoring, .starting, .disconnected, .exited: false
        }
    }

    @objc private func clicked() { onRetry?() }
}
