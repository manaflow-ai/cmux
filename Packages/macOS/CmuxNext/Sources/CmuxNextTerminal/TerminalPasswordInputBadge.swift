public import AppKit
import CmuxNextDesign

/// The lock badge in the terminal's bottom-trailing corner while its program reads a password
/// (sudo, ssh: the PTY's echo is off), as classic cmux showed it: a lock and "Password input",
/// 20 pt from the trailing edge and 8 pt above the bottom, on glass with a 6 pt corner (classic's
/// HUD material; here the shared chip glass, like the "Sized for" chip). Nothing typed reaches it.
/// Clicks go to the terminal below. `macos-secure-input-indication = false` hides it.
final class TerminalPasswordInputBadge: NSView {
    static var text: String {
        String(localized: "terminal.passwordInput.indicator", defaultValue: "Password input", bundle: .localizedModule)
    }

    /// Classic's insets from the terminal's trailing and bottom edges.
    static let trailingInset: CGFloat = 20
    static let bottomInset: CGFloat = 8
    /// Classic's corner, padding and spacing.
    static let cornerRadius: CGFloat = 6
    private static let horizontalPadding: CGFloat = 8, verticalPadding: CGFloat = 4, spacing: CGFloat = 5

    private let glass = Glass.makeOverlayPanel(cornerRadius: TerminalPasswordInputBadge.cornerRadius, interactive: false)

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = true // framed by the host's layout
        wantsLayer = true
        glass.tintLevel = .chip
        glass.translatesAutoresizingMaskIntoConstraints = true
        addSubview(glass)

        // Classic: a 10 pt semibold lock and an 11 pt label, one step apart on the type scale.
        let icon = ThemedImageView(image: NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)
            ?? NSImage())
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: TypeScale.caption * 10 / 11,
                                                               weight: TypeScale.emphasis)
        icon.ink = .secondary
        let label = ThemedLabel(labelWithString: Self.text)
        label.font = Typography.system(size: TypeScale.caption, weight: TypeScale.emphasis)
        label.ink = .primary
        let stack = NSStackView(views: [icon, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = Self.spacing
        stack.edgeInsets = NSEdgeInsets(top: Self.verticalPadding, left: Self.horizontalPadding,
                                        bottom: Self.verticalPadding, right: Self.horizontalPadding)
        stack.translatesAutoresizingMaskIntoConstraints = false
        for view in [icon, label] as [NSView] { view.setAccessibilityElement(false) }
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(Self.text)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layout() {
        super.layout()
        if glass.frame != bounds { glass.frame = bounds }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

extension TerminalHostView {
    /// Shows the badge while the current terminal is at a password prompt and the config asks for
    /// it (`macos-secure-input-indication`), framed bottom-trailing over the terminal; built the
    /// first time it shows. Runs in ``layout()``, which a config change also asks for, so a
    /// reloaded config applies at once.
    func layoutPasswordInputBadge() {
        let prompt = current?.session?.model.isPasswordInput ?? false
        let shows = prompt && GhosttyRuntime.shared.passwordInputPolicy.showsBadge(passwordPrompt: true)
        if shows, passwordInputBadge == nil {
            let badge = TerminalPasswordInputBadge()
            passwordInputBadge = badge
            addChrome(badge, .overlay)
        }
        guard let badge = passwordInputBadge else { return }
        if badge.isHidden == shows { badge.isHidden = !shows }
        guard shows else { return }
        let fitting = badge.fittingSize
        let trailing = bounds.width - scrollerWidth - TerminalPasswordInputBadge.trailingInset
        let frame = CGRect(x: max(TerminalPasswordInputBadge.bottomInset, trailing - fitting.width),
                           y: terminalBounds.minY + TerminalPasswordInputBadge.bottomInset,
                           width: min(fitting.width, max(0, bounds.width - 16)), height: fitting.height).integral
        if badge.frame != frame { badge.frame = frame }
    }

    /// The badge's text while it shows (tests).
    var passwordInputBadgeText: String? {
        guard let passwordInputBadge, !passwordInputBadge.isHidden else { return nil }
        return TerminalPasswordInputBadge.text
    }
}
