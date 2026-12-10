import AppKit
import CmuxNextDesign
import CmuxNextIcons
import QuartzCore

/// Native AppKit content view for the sidebar's workspace group editor: rounded inset name field,
/// palette color dots (No color + palette + custom eyedropper) + emoji/icon button, and hairline-
/// separated action sections with icons and optional trailing shortcuts.
@MainActor
final class SidebarGroupEditorContentView: NSView, NSTextFieldDelegate {
    var onDraft: ((String) -> Void)?
    var onColor: ((GroupColor) -> Void)?
    var onCustomColor: (() -> Void)?
    var onItem: ((String) -> Void)?
    var onClose: (() -> Void)?

    let nameField = NSTextField()
    private let fieldBox = NSView()
    private var swatches: [SidebarGroupSwatchView] = []
    let customSwatch = GroupCustomSwatchView(label: GroupEditorStrings.customColor)
    let iconButton = SidebarGroupIconButton(label: GroupEditorStrings.emoji)
    private let swatchStack = NSStackView()
    private let sectionsStack = NSStackView()
    private var actionRows: [SidebarGroupEditorRowView] = []
    private let rootStack = NSStackView()
    private var palette: GroupPalette = .glass

    static let setIconItemID = "workspaceGroup.setIcon"

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        nameField.placeholderString = GroupEditorStrings.namePlaceholder
        nameField.font = Typography.body
        nameField.isBezeled = false
        nameField.drawsBackground = false
        nameField.focusRingType = .none
        nameField.delegate = self
        nameField.lineBreakMode = .byTruncatingTail
        nameField.setAccessibilityLabel(GroupEditorStrings.nameLabel)
        nameField.setAccessibilityIdentifier("cmux.sidebar.groupEditor.name")
        nameField.translatesAutoresizingMaskIntoConstraints = false

        fieldBox.wantsLayer = true
        fieldBox.layer?.cornerRadius = Metrics.buttonCornerRadius
        fieldBox.layer?.cornerCurve = .continuous
        fieldBox.layer?.borderWidth = Metrics.dividerThickness
        fieldBox.translatesAutoresizingMaskIntoConstraints = false
        fieldBox.addSubview(nameField)

        swatches = GroupColor.editorOrder.map { color in
            let swatch = SidebarGroupSwatchView(color: color)
            swatch.setAccessibilityIdentifier("cmux.sidebar.groupEditor.color.\(color.rawValue)")
            swatch.onPick = { [weak self] picked in
                self?.selectColor(picked)
                self?.onColor?(picked)
            }
            return swatch
        }
        customSwatch.setAccessibilityIdentifier("cmux.sidebar.groupEditor.customColor")
        customSwatch.onPress = { [weak self] in self?.onCustomColor?() }

        iconButton.setAccessibilityIdentifier("cmux.sidebar.groupEditor.icon")
        iconButton.onPress = { [weak self] in self?.onItem?(Self.setIconItemID) }

        swatchStack.orientation = .horizontal
        swatchStack.alignment = .centerY
        swatchStack.distribution = .equalSpacing
        swatchStack.spacing = Metrics.space1
        for view in swatches + [customSwatch, iconButton] {
            swatchStack.addArrangedSubview(view)
        }
        swatchStack.translatesAutoresizingMaskIntoConstraints = false

        sectionsStack.orientation = .vertical
        sectionsStack.alignment = .leading
        sectionsStack.spacing = Metrics.space1
        sectionsStack.translatesAutoresizingMaskIntoConstraints = false

        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = Metrics.space1
        rootStack.addArrangedSubview(fieldBox)
        rootStack.addArrangedSubview(swatchStack)
        rootStack.addArrangedSubview(sectionsStack)
        rootStack.setCustomSpacing(Metrics.space3, after: fieldBox)
        rootStack.setCustomSpacing(Metrics.space2, after: swatchStack)
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rootStack)

        let inset = Metrics.space4
        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: topAnchor, constant: inset),
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            rootStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -inset),
            fieldBox.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            fieldBox.heightAnchor.constraint(equalToConstant: Metrics.controlHeight),
            nameField.leadingAnchor.constraint(equalTo: fieldBox.leadingAnchor, constant: Metrics.space3),
            nameField.trailingAnchor.constraint(equalTo: fieldBox.trailingAnchor, constant: -Metrics.space3),
            nameField.centerYAnchor.constraint(equalTo: fieldBox.centerYAnchor),
            swatchStack.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            sectionsStack.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
        ])
    }

    func configure(group: SidebarGroup, items: [[SidebarGroupEditorItem]], draft: String?, palette: GroupPalette) {
        self.palette = palette
        for swatch in swatches { swatch.resetHover() }
        if let draft {
            nameField.stringValue = draft
        } else {
            nameField.stringValue = group.name
        }
        updateSwatches(for: group.tint)
        rebuildSections(items)
        applyColors()
    }

    func refresh(group: SidebarGroup, hasDraft: Bool, palette: GroupPalette) {
        self.palette = palette
        if !hasDraft {
            nameField.stringValue = group.name
        }
        updateSwatches(for: group.tint)
        applyColors()
    }

    private func selectColor(_ color: GroupColor) {
        let tint: GroupTint = color == .grey ? .none : .palette(color)
        updateSwatches(for: tint)
    }

    private func updateSwatches(for tint: GroupTint) {
        for swatch in swatches {
            swatch.palette = palette
            swatch.isChosen = tint == .palette(swatch.color) || (tint.isNone && swatch.color == .grey)
        }
        if case .custom = tint {
            customSwatch.custom = tint
            customSwatch.isChosen = true
        } else {
            customSwatch.custom = nil
            customSwatch.isChosen = false
        }
    }

    private func rebuildSections(_ sections: [[SidebarGroupEditorItem]]) {
        for view in sectionsStack.arrangedSubviews {
            sectionsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        actionRows.removeAll()
        let nonEmpty = sections.filter { !$0.isEmpty }
        sectionsStack.isHidden = nonEmpty.isEmpty
        for section in nonEmpty {
            let hairline = HairlineView()
            hairline.translatesAutoresizingMaskIntoConstraints = false
            sectionsStack.addArrangedSubview(hairline)
            sectionsStack.setCustomSpacing(Metrics.space2, after: hairline)
            NSLayoutConstraint.activate([
                hairline.widthAnchor.constraint(equalTo: sectionsStack.widthAnchor),
                hairline.heightAnchor.constraint(equalToConstant: Metrics.dividerThickness),
            ])
            for (index, item) in section.enumerated() {
                let row = SidebarGroupEditorRowView(item: item)
                row.onPress = { [weak self] in self?.onItem?(item.id) }
                row.translatesAutoresizingMaskIntoConstraints = false
                sectionsStack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: sectionsStack.widthAnchor).isActive = true
                if index == section.count - 1 {
                    sectionsStack.setCustomSpacing(Metrics.space3, after: row)
                }
                actionRows.append(row)
            }
        }
    }

    func fittingHeight(forWidth width: CGFloat) -> CGFloat {
        frame.size.width = width
        layoutSubtreeIfNeeded()
        let size = rootStack.fittingSize
        return ceil(size.height + 2 * Metrics.space4)
    }

    func focusNameField() {
        window?.makeFirstResponder(nameField)
        nameField.selectText(nil)
        styleFieldEditor()
    }

    func applyColors() {
        performWithTheme {
            nameField.font = Typography.body
            nameField.textColor = Palette.textPrimary
            nameField.applyThemedPlaceholder(GroupEditorStrings.namePlaceholder)
            fieldBox.layer?.backgroundColor = Palette.hoverFill.cgColor
            fieldBox.layer?.borderColor = Palette.focusRing.cgColor
        }
        for swatch in swatches { swatch.applyColors() }
        customSwatch.viewDidChangeEffectiveAppearance()
        iconButton.applyColors()
        for row in actionRows { row.applyColors() }
        styleFieldEditor()
    }

    private func styleFieldEditor() {
        guard let editor = nameField.currentEditor() as? NSTextView else { return }
        nameField.performWithTheme {
            editor.selectedTextAttributes = [
                .backgroundColor: Palette.selectionFill.blended(withFraction: 0.5, of: Palette.textSecondary) ?? Palette.selectionFill
            ]
            editor.insertionPointColor = Palette.caret
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    // MARK: NSTextFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        onDraft?(nameField.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) || selector == #selector(NSResponder.cancelOperation(_:)) {
            onClose?()
            return true
        }
        return false
    }
}
