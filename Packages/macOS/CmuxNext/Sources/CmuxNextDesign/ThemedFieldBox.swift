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
/// With `search` it is the themed search field (NSSearchField drew the system's bezel): a magnifier
/// at the leading edge, a clear button while the field has text, and ``clearsOnEscape(_:)`` for
/// Escape, as NSSearchField did.
public final class ThemedFieldBox: NSView {
    public let field: NSTextField
    /// The field fill and hairline; false leaves them to the caller's container.
    public let drawsChrome: Bool
    /// Called with true when the field takes the keyboard and false when its edit ends.
    public var onEditingChange: ((Bool) -> Void)?
    private var editing = false
    /// Increase Contrast changes the focus border's width; the setting is not observable otherwise.
    private var contrastObserver: (any NSObjectProtocol)?
    private var heightConstraint: NSLayoutConstraint?
    /// The search magnifier at the leading edge (`search`), else nil.
    private let glyph: NSImageView?
    /// The clear button at the trailing edge, shown while the field has text (`search`), else nil.
    private let clearButton: ClickableButton?

    /// The box's height; a change (a live density change) resizes it.
    public var height: CGFloat {
        get { heightConstraint?.constant ?? 0 }
        set { if heightConstraint?.constant != newValue { heightConstraint?.constant = newValue } }
    }

    public init(field: NSTextField, height: CGFloat, drawsChrome: Bool = true, search: Bool = false) {
        self.field = field
        self.drawsChrome = drawsChrome
        glyph = search ? NSImageView() : nil
        clearButton = search ? ClickableButton() : nil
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
            applyTheme()
            onEditingChange?(editing)
        }
        let heightConstraint = heightAnchor.constraint(equalToConstant: height)
        self.heightConstraint = heightConstraint
        let inset = drawsChrome ? Metrics.space2 : 0
        NSLayoutConstraint.activate([heightConstraint, field.centerYAnchor.constraint(equalTo: centerYAnchor)]
            + searchConstraints(inset: inset))
        refreshClearButton()
        applyTheme()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") } // crash-allow: never decoded from a nib

    /// The field's edges: between the magnifier and the clear button for a search box, else the
    /// box's padding.
    private func searchConstraints(inset: CGFloat) -> [NSLayoutConstraint] {
        guard let glyph, let clearButton else {
            return [field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
                    field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset)]
        }
        field.setAccessibilitySubrole(.searchField)
        glyph.image = NSImage.systemSymbol("magnifyingglass", fallback: nil)
        glyph.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: TypeScale.caption, weight: .regular)
        glyph.setAccessibilityElement(false)
        clearButton.image = NSImage.systemSymbol("xmark.circle.fill", fallback: nil, accessibilityDescription: ThemedFieldBoxStrings.clear)
        clearButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: TypeScale.caption, weight: .regular)
        clearButton.isBordered = false
        clearButton.imagePosition = .imageOnly
        clearButton.refusesFirstResponder = true
        clearButton.target = self
        clearButton.action = #selector(clearClicked)
        clearButton.setAccessibilityLabel(ThemedFieldBoxStrings.clear)
        for view in [glyph, clearButton] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.setContentHuggingPriority(.required, for: .horizontal)
            view.setContentCompressionResistancePriority(.required, for: .horizontal)
            addSubview(view)
        }
        (field as? ThemedTextField)?.onTextChange = { [weak self] in self?.refreshClearButton() }
        return [
            glyph.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            glyph.centerYAnchor.constraint(equalTo: centerYAnchor),
            field.leadingAnchor.constraint(equalTo: glyph.trailingAnchor, constant: Metrics.space1),
            clearButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            clearButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            field.trailingAnchor.constraint(equalTo: clearButton.leadingAnchor, constant: -Metrics.space1),
        ]
    }

    /// Shows the clear button while the field has text. Call it after setting the field's text in
    /// code (typing in a `ThemedTextField` calls it itself).
    public func refreshClearButton() {
        clearButton?.isHidden = field.stringValue.isEmpty
    }

    @objc private func clearClicked() { clearSearch() }

    /// Empties a search box as NSSearchField's clear button and Escape did: the field keeps the
    /// keyboard and its delegate hears the change (`controlTextDidChange`).
    public func clearSearch() {
        guard !field.stringValue.isEmpty else { return }
        (field.currentEditor() as? NSTextView)?.string = ""
        field.stringValue = ""
        refreshClearButton()
        if field.currentEditor() == nil { window?.makeFirstResponder(field) }
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
    }

    /// For the field delegate's `control(_:textView:doCommandBy:)`: Escape in a search box with
    /// text clears it (NSSearchField's behavior) and answers true; anything else answers false.
    public func clearsOnEscape(_ command: Selector) -> Bool {
        guard clearButton != nil, command == #selector(NSResponder.cancelOperation(_:)), !field.stringValue.isEmpty else { return false }
        clearSearch()
        return true
    }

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

    private func applyTheme() {
        performWithTheme {
            glyph?.contentTintColor = Palette.textSecondary
            clearButton?.contentTintColor = Palette.textSecondary
        }
        guard drawsChrome else { return }
        performWithTheme {
            layer?.backgroundColor = Palette.chromeBackground.cgColor
            layer?.borderColor = (editing ? Palette.focusRing : Palette.separator).cgColor
            layer?.borderWidth = editing ? focusBorderWidth : Metrics.dividerThickness
        }
    }
}

/// The search box's strings.
enum ThemedFieldBoxStrings {
    /// The clear button's VoiceOver label.
    static var clear: String { String(localized: "field.search.clear", defaultValue: "Clear", bundle: .localizedModule) }
}
