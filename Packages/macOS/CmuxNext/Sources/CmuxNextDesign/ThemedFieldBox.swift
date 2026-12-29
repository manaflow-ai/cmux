public import AppKit

/// A text field on the theme's field fill (`Palette.chromeBackground`, a `Palette.separator`
/// hairline) instead of AppKit's bezel, which draws the system's colors whatever the room's
/// theme: dialog fields and Home's sheet and settings fields. While its field edits, the border is
/// the theme's focus ring (`Palette.focusRing`) at 1.5 pt (2 pt under Increase Contrast), on the
/// box's rounded corners: the Tab cue of a form with several fields, never AppKit's square blue
/// ring (cx-ncc.88). It shows under `appearance.borders` none too. A click anywhere in the box,
/// padding included, gives the field the keyboard. Callers set its width; it sets its own height.
/// Without chrome (`drawsChrome` false) it is the bare themed field, for a caller that draws its
/// own container (a row, a capsule search, a filled reply box).
public final class ThemedFieldBox: NSView {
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
        let editing: Bool
        let background: ColorKey
        let border: ColorKey
        let borderWidth: CGFloat
        let scale: CGFloat
    }

    public let field: NSTextField
    /// The field fill and hairline; false leaves them to the caller's container.
    public let drawsChrome: Bool
    /// Called with true when the field takes the keyboard and false when its edit ends.
    public var onEditingChange: ((Bool) -> Void)?
    var editing = false {
        didSet {
            guard editing != oldValue else { return }
            applyTheme()
        }
    }
    /// Increase Contrast changes the focus border's width; the setting is not observable otherwise.
    private var contrastObserver: (any NSObjectProtocol)?
    private var heightConstraint: NSLayoutConstraint?
    private var appliedThemeKey: AppliedThemeKey?
    var onApplyTheme: (@MainActor () -> Void)?

    /// The box's height; a change (a live density change) resizes it.
    public var height: CGFloat {
        get { heightConstraint?.constant ?? 0 }
        set { if heightConstraint?.constant != newValue { heightConstraint?.constant = newValue } }
    }

    public init(field: NSTextField, height: CGFloat, drawsChrome: Bool = true) {
        self.field = field
        self.drawsChrome = drawsChrome
        super.init(frame: .zero)
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = Metrics.itemCornerRadius
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        (field as? any ThemedTextInput)?.onEditingChange = { [weak self] editing in
            guard let self else { return }
            self.editing = editing
            onEditingChange?(editing)
        }
        let heightConstraint = heightAnchor.constraint(equalToConstant: height)
        self.heightConstraint = heightConstraint
        NSLayoutConstraint.activate([
            heightConstraint,
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: drawsChrome ? Metrics.space2 : 0),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: drawsChrome ? -Metrics.space2 : 0),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        applyTheme()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") } // crash-allow: never decoded from a nib

    /// A click in the padding focuses the field, as a click on a bezeled field's edge does. While
    /// the field is already editing it keeps its edit (no restart, no select-all).
    public override func mouseDown(with event: NSEvent) {
        guard field.isEditable, field.isEnabled, let window else { return super.mouseDown(with: event) }
        guard field.currentEditor() == nil else { return }
        window.makeFirstResponder(field)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let contrastObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(contrastObserver)
            self.contrastObserver = nil
        }
        if window != nil {
            contrastObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.applyTheme() }
            }
        }
        applyTheme()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    /// The focus border's width: wider under Increase Contrast. Not `Metrics.lineWidth`: the focus
    /// cue stays when `appearance.borders` hides decorative lines.
    private var focusBorderWidth: CGFloat {
        NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 2 : 1.5
    }

    func applyTheme() {
        guard drawsChrome else { return }
        let isEditing = editing
        let borderWidth = isEditing ? focusBorderWidth : Metrics.dividerThickness
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let background = Palette.chromeBackground
            let border: NSColor
            if isEditing {
                border = Palette.focusRing
            } else {
                border = Palette.separator
            }
            let key: AppliedThemeKey?
            if let backgroundKey = ColorKey(background), let borderKey = ColorKey(border) {
                key = AppliedThemeKey(
                    editing: isEditing,
                    background: backgroundKey,
                    border: borderKey,
                    borderWidth: borderWidth,
                    scale: scale
                )
            } else {
                key = nil
            }
            if let key, appliedThemeKey == key { return }
            layer?.backgroundColor = background.cgColor
            layer?.borderColor = border.cgColor
            layer?.borderWidth = borderWidth
            appliedThemeKey = key
            onApplyTheme?()
        }
    }
}
