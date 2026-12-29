import AppKit
import CmuxNextDesign

/// "Restart Shell Here" above the status banner while the terminal's shell
/// has ended, and "Recover" while cmux lost its link to a shell that may
/// still run (both `tab.restart`: the daemon rehosts a failed link's shell
/// in place). Shown only when the App gave an action (a daemon with
/// `tab-restart-v1`). The theme's secondary text on its selection fill, no
/// accent, like the banner.
final class TerminalRestartButton: ClickableButton {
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

    private struct AppliedThemeKey: Equatable {
        let ink: ColorKey
        let bezel: ColorKey
        let scale: CGFloat
    }

    var onRestart: (@MainActor () -> Void)? {
        didSet { refresh() }
    }

    private var exited = false
    private var linkLost = false
    private var appliedThemeKey: AppliedThemeKey?
    var onApplyThemeTint: (@MainActor () -> Void)?
    var onApplyTitle: (@MainActor () -> Void)?

    init() {
        super.init(frame: .zero)
        image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        imagePosition = .imageLeading
        bezelStyle = .rounded
        font = .systemFont(ofSize: 12, weight: .medium)
        applyTitle()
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
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyThemeTint()
    }

    func applyThemeTint() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let ink = Palette.textSecondary
            let bezel = Palette.selectionFill
            let key: AppliedThemeKey?
            if let inkKey = ColorKey(ink), let bezelKey = ColorKey(bezel) {
                key = AppliedThemeKey(ink: inkKey, bezel: bezelKey, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedThemeKey == key { return }
            contentTintColor = ink
            bezelColor = bezel
            appliedThemeKey = key
            onApplyThemeTint?()
        }
    }

    /// Follows the link status: visible while the shell has ended, or while
    /// cmux lost its link to it (`stall` `.linkLost`).
    func show(_ status: TerminalConnectionStatus, stall: TerminalShellStall? = nil) {
        let nextExited = status == .exited
        let nextLinkLost = !nextExited && stall == .linkLost
        guard nextExited != exited || nextLinkLost != linkLost else { return }
        exited = nextExited
        linkLost = nextLinkLost
        applyTitle()
        refresh()
    }

    /// The button's title for what it does now.
    var shownTitle: String { title }

    private func applyTitle() {
        let strings = ModuleResourceBundle.terminal
        let text = linkLost
            ? strings.text("terminal.recover.button", defaultValue: "Recover")
            : strings.text("terminal.restart.button", defaultValue: "Restart Shell Here")
        guard title != text else { return }
        title = text
        setAccessibilityLabel(text)
        onApplyTitle?()
    }

    private func refresh() {
        let hidden = !(exited || linkLost) || onRestart == nil
        if isHidden != hidden { isHidden = hidden }
    }

    @objc private func clicked() { onRestart?() }
}
