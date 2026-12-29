import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// One extension action: Chromium's icon, which already carries the badge
/// and the disabled look laid out on the whole button, with gray hover
/// and press fills.
final class ExtensionActionButton: ClickableButton, PointerHoverReporting {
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

    private struct AppliedFillKey: Equatable {
        let color: ColorKey
        let pressed: Bool
    }

    let actionID: String
    var onRun: (() -> Void)?
    var onMenu: ((CGPoint) -> Void)?
    /// Drag to reorder (pinned order): whether a drag may start, then the
    /// horizontal offset while dragging and when released.
    var canDrag: (() -> Bool)?
    var onDragMoved: ((CGFloat) -> Void)?
    var onDragEnded: ((CGFloat) -> Void)?

    private let density = DensityBinding()
    /// The action last shown (`update`).
    private var shown: CEFExtensionAction?
    /// Where the pointer is now (`OmnibarPointer`).
    private var hover: PointerHover?
    private var isHovering: Bool { hover?.isHovering ?? false }
    var isPointerHovering: Bool { isHovering }
    private var appliedFillKey: AppliedFillKey?
    var onUpdateFill: (@MainActor () -> Void)?

    init(actionID: String) {
        self.actionID = actionID
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyUpOrDown
        wantsLayer = true
        target = self
        action = #selector(run)
        setAccessibilityIdentifier(ExtensionActionToolbar.Identifier.action(actionID))
        // The toolbar's button size (BrowserToolbarLayout counts on it).
        NSLayoutConstraint.activate([
            density.bind(widthAnchor.constraint(equalToConstant: 0)) { [weak self] in OmnibarStyle.buttonSize(scale: OmnibarStyle.scale(of: self)) },
            density.bind(heightAnchor.constraint(equalToConstant: 0)) { [weak self] in OmnibarStyle.buttonSize(scale: OmnibarStyle.scale(of: self)) },
        ])
        density.update { [weak self] in
            guard let self else { return }
            layer?.cornerRadius = OmnibarStyle.toolbarButtonCornerRadius(for: self, isToolbar: true, side: OmnibarStyle.buttonSize(scale: OmnibarStyle.scale(of: self)))
            // The icon is sized for the density.
            if let shown { applyIcon(shown) }
            needsLayout = true
        }
        density.start()
        hover = PointerHover(self) { [weak self] _ in self?.updateFill(animated: true) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func update(_ action: CEFExtensionAction) {
        // Every store change renders every button: decode only an icon that changed.
        guard action != shown else { return }
        let iconChanged = action.iconPNG != shown?.iconPNG || image == nil
        shown = action
        if iconChanged { applyIcon(action) }
        themedToolTip = action.title.isEmpty ? action.name : action.title
        setAccessibilityLabel(action.name)
        // The badge is in the icon; VoiceOver reads it as the value.
        setAccessibilityValue(action.badge.isEmpty ? nil : action.badge)
        isEnabled = action.isEnabled
    }

    private func applyIcon(_ action: CEFExtensionAction) {
        // The extension's own image fills the button (28 pt at Standard).
        let size = OmnibarStyle.buttonSize
        if let data = action.iconPNG, let icon = NSImage(data: data) {
            icon.size = NSSize(width: size, height: size)
            imageScaling = .scaleProportionallyUpOrDown
            image = icon
        } else {
            // The toolbar glyph side, as the Extensions button draws it (one ink box with the arrows);
            // the button centers it, and it is drawn at this side, so nothing stretches it (REOPEN-F7).
            let icon = NSImage.icon(.browserToolbarExtensions, size: OmnibarStyle.toolbarIconSize)
            icon.accessibilityDescription = action.name
            imageScaling = .scaleNone
            image = icon
        }
    }

    @objc private func run() { onRun?() }

    /// A click runs the action; a horizontal drag past 3 pt reorders the
    /// pinned buttons.
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            rightMouseDown(with: event)
            return
        }
        guard isEnabled, let window else { return super.mouseDown(with: event) }
        let start = event.locationInWindow
        var dragging = false
        isHighlighted = true
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let dx = next.locationInWindow.x - start.x
            if next.type == .leftMouseUp {
                isHighlighted = false
                if dragging {
                    onDragEnded?(dx)
                } else if bounds.contains(convert(next.locationInWindow, from: nil)) {
                    onRun?()
                }
                return
            }
            if !dragging, abs(dx) > 3, canDrag?() == true {
                dragging = true
                isHighlighted = false
            }
            if dragging { onDragMoved?(dx) }
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let window else { return }
        let point = window.convertPoint(toScreen: event.locationInWindow)
        onMenu?(point)
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            updateFill()
        }
    }

    /// Pressed while this action's context menu is open; when it closes the hover is read again
    /// (the menu tracked the mouse, so no exit event arrived).
    var isMenuOpen = false {
        didSet {
            guard isMenuOpen != oldValue else { return }
            if !isMenuOpen { hover?.refresh() }
            updateFill()
        }
    }

    override func viewDidHide() {
        super.viewDidHide()
        hover?.refresh()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        hover?.refresh()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hover?.refresh()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateFill()
    }

    private func updateFill(animated: Bool = false) {
        performWithTheme {
            let color: NSColor = isHighlighted || isMenuOpen ? Palette.selectionFill : (isHovering && DesignSettings.shared.showsHoverFills ? Palette.hoverFill : .clear)
            let key = AppliedFillKey(color: ColorKey(color), pressed: isHighlighted)
            guard appliedFillKey != key else { return }
            appliedFillKey = key
            if let layer { ChromeHover.paint(layer, color, animated: animated && window != nil, pressed: isHighlighted) }
            onUpdateFill?()
        }
    }
}
