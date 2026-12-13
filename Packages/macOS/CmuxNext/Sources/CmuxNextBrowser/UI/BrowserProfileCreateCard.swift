public import AppKit
public import CmuxNextDesign
import CmuxNextIcons

/// Centered native dialog for creating a browser profile: live avatar preview, name field,
/// color swatch row, curated icon grid, and a "More…" button to open the full icon picker.
@MainActor
public final class BrowserProfileCreateCard: NSView, NSTextFieldDelegate {
    public static let width: CGFloat = 416

    /// Curated SF Symbols shown inline in the creation grid (tile 0 is the name's initial).
    public static let curatedSymbols: [String] = [
        "person.fill", "briefcase.fill", "house.fill", "globe", "star.fill",
        "bolt.fill", "terminal.fill", "hammer.fill", "paintbrush.fill", "graduationcap.fill",
        "cart.fill", "creditcard.fill", "lock.fill", "flask.fill", "gamecontroller.fill",
    ]

    public struct Result: Sendable, Equatable {
        public let name: String
        public let color: String?
        public let icon: String?
    }

    public var onCreate: ((Result) -> Void)?
    public var onCancel: (() -> Void)?
    public var onPickMoreIcons: ((NSView, String?) -> Void)?
    public var assetImage: ((String, CGFloat) -> NSImage?)?

    private let defaultName: String
    private var selectedColor: GroupColor?
    private var selectedIcon: String?
    private let avatarButton = ProfilePreviewButton()
    private let nameField = ThemedTextField(string: "")
    private let createButton: CmuxDialogButtonView
    private let cancelButton: CmuxDialogButtonView
    private var colorButtons: [ProfileColorSwatchButton] = []
    private var iconTiles: [ProfileIconTileButton] = []
    private let moreIconsButton = ProfileLinkButton()
    private var closeButton: NSButton?
    private var assetObservation: ObservationLoop?

    public init(defaultName: String, initialColor: GroupColor?, closeImage: NSImage) {
        self.defaultName = defaultName
        self.selectedColor = initialColor
        createButton = CmuxDialogButtonView(
            standalone: CmuxDialogButton(id: "create", title: BrowserProfileStrings.createDialogConfirm, role: .default),
            target: nil,
            action: #selector(createPressed)
        )
        cancelButton = CmuxDialogButtonView(
            standalone: .cancel(),
            target: nil,
            action: #selector(cancelPressed)
        )
        super.init(frame: .zero)
        createButton.target = self
        cancelButton.target = self
        createButton.identifier = NSUserInterfaceItemIdentifier("cmux.browserProfile.create.confirm")
        cancelButton.identifier = NSUserInterfaceItemIdentifier("cmux.browserProfile.create.cancel")

        let content = build(closeImage: closeImage)
        let surface = CmuxDialogCardSurface(
            content: NSView(),
            activeLook: nil,
            cornerRadius: Metrics.buttonContainer(padding: Metrics.space5).outerRadius
        )
        surface.translatesAutoresizingMaskIntoConstraints = false
        addSubview(surface)
        addSubview(content)
        NSLayoutConstraint.activate([
            surface.leadingAnchor.constraint(equalTo: leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: trailingAnchor),
            surface.topAnchor.constraint(equalTo: topAnchor),
            surface.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(equalToConstant: Self.width),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilitySubrole(.dialog)
        setAccessibilityLabel(BrowserProfileStrings.createDialogTitle)
        setAccessibilityModal(true)
        identifier = NSUserInterfaceItemIdentifier("cmux.browserProfile.create")

        refreshPreview()
        refreshSelectionState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public func focusField() {
        if InTreePages.shared.isActive { (superview ?? self).layoutSubtreeIfNeeded() }
        window?.makeFirstResponder(nameField)
        nameField.currentEditor()?.selectAll(nil)
    }

    public func applyPickedIcon(_ icon: String?) {
        selectedIcon = icon
        refreshPreview()
        refreshSelectionState()
        syncAssetObservation()
    }

    public override func cancelOperation(_ sender: Any?) {
        cancelPressed()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncAssetObservation()
    }

    /// Re-renders the live avatar once an uploaded image/SVG icon finishes async decoding in ``IconAssetImages``.
    private func syncAssetObservation() {
        assetObservation?.cancel()
        assetObservation = nil
        guard window != nil, let selectedIcon else { return }
        switch IconValue(wire: selectedIcon) {
        case .image?, .svg?: break
        default: return
        }
        assetObservation = ObservationLoop { [weak self] in
            self?.refreshPreview()
        }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshPreview()
        performWithTheme { closeButton?.contentTintColor = Palette.sheetText(.secondary) }
        colorButtons.forEach { $0.refreshAppearance() }
        iconTiles.forEach { $0.refreshAppearance() }
    }

    // MARK: - Actions

    @objc private func createPressed() {
        let trimmed = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64 else { return }
        onCreate?(Result(name: trimmed, color: selectedColor?.rawValue, icon: selectedIcon))
    }

    @objc private func cancelPressed() {
        onCancel?()
    }

    @objc private func moreIconsPressed(_ sender: NSView) {
        onPickMoreIcons?(sender, selectedIcon)
    }

    public func controlTextDidChange(_ notification: Notification) {
        let trimmed = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        createButton.isEnabled = !trimmed.isEmpty && trimmed.count <= 64
        refreshPreview()
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            createPressed()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            cancelPressed()
            return true
        default:
            return false
        }
    }

    // MARK: - Preview & State

    private var currentDisplayName: String {
        let trimmed = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? defaultName : trimmed
    }

    private var currentInitial: String {
        currentDisplayName.first.map { String($0).uppercased() } ?? "P"
    }

    private func refreshPreview() {
        let side: CGFloat = 48
        if let selectedIcon, let asset = assetImage?(selectedIcon, side) {
            avatarButton.setPreviewImage(asset)
        } else {
            let monogram = selectedIcon ?? currentInitial
            let badge = BrowserProfileBadge(monogram: monogram, color: selectedColor, name: currentDisplayName)
            avatarButton.setPreviewImage(badge.avatarImage(side: side, scope: themeScope))
        }
        iconTiles.first?.setInitialLabel(currentInitial)
    }

    private func refreshSelectionState() {
        for button in colorButtons { button.isSelectedSwatch = button.color == selectedColor }
        for tile in iconTiles { tile.isSelectedTile = tile.symbolName == selectedIcon }
    }

    // MARK: - Layout

    private func build(closeImage: NSImage) -> NSStackView {
        let padding = Metrics.space5
        let inner = Self.width - padding * 2
        let stack = makeStack(
            [
                buildHeader(inner: inner, closeImage: closeImage),
                buildIdentityRow(inner: inner),
                buildColorSection(inner: inner),
                buildIconSection(inner: inner),
                buildFooter(inner: inner),
            ],
            vertical: true,
            spacing: Metrics.space4,
            width: Self.width
        )
        stack.edgeInsets = NSEdgeInsets(top: padding, left: padding, bottom: padding, right: padding)
        return stack
    }

    private func makeSectionLabel(_ text: String) -> ThemedLabel {
        let label = ThemedLabel(labelWithString: text)
        label.font = Typography.caption
        label.themeColor = { Palette.sheetText(.secondary) }
        label.isSelectable = false
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    private func makeStack(_ views: [NSView], vertical: Bool, spacing: CGFloat = 0, width: CGFloat? = nil) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = vertical ? .vertical : .horizontal
        stack.alignment = vertical ? .leading : .centerY
        stack.spacing = spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        for view in views { stack.addArrangedSubview(view) }
        if let width { stack.widthAnchor.constraint(equalToConstant: width).isActive = true }
        return stack
    }

    private func makeBar(leading: NSView, trailing: NSView, width: CGFloat, height: CGFloat) -> NSView {
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(leading)
        bar.addSubview(trailing)
        NSLayoutConstraint.activate([
            bar.widthAnchor.constraint(equalToConstant: width),
            bar.heightAnchor.constraint(equalToConstant: height),
            leading.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            leading.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            trailing.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            trailing.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            leading.trailingAnchor.constraint(lessThanOrEqualTo: trailing.leadingAnchor, constant: -Metrics.space2),
        ])
        return bar
    }

    private func buildHeader(inner: CGFloat, closeImage: NSImage) -> NSView {
        let title = ThemedLabel(labelWithString: BrowserProfileStrings.createDialogTitle)
        title.font = Typography.dialogTitle
        title.themeColor = { Palette.sheetText(.primary) }
        title.isSelectable = false
        title.translatesAutoresizingMaskIntoConstraints = false

        let close = NSButton(image: closeImage, target: self, action: #selector(cancelPressed))
        close.isBordered = false
        close.bezelStyle = .regularSquare
        close.imagePosition = .imageOnly
        close.focusRingType = .none
        close.setAccessibilityLabel(CmuxDialogStrings.cancel)
        close.identifier = NSUserInterfaceItemIdentifier("cmux.browserProfile.create.close")
        close.translatesAutoresizingMaskIntoConstraints = false
        performWithTheme { close.contentTintColor = Palette.sheetText(.secondary) }
        closeButton = close
        NSLayoutConstraint.activate([close.widthAnchor.constraint(equalToConstant: 20), close.heightAnchor.constraint(equalToConstant: 20)])
        return makeBar(leading: title, trailing: close, width: inner, height: 22)
    }

    private func buildIdentityRow(inner: CGFloat) -> NSView {
        avatarButton.target = self
        avatarButton.action = #selector(moreIconsPressed(_:))
        avatarButton.toolTip = BrowserProfileStrings.createDialogMoreIcons
        avatarButton.setAccessibilityLabel(BrowserProfileStrings.createDialogMoreIcons)
        avatarButton.identifier = NSUserInterfaceItemIdentifier("cmux.browserProfile.create.avatar")

        nameField.font = Typography.body
        nameField.stringValue = defaultName
        nameField.placeholderString = defaultName
        nameField.delegate = self
        nameField.identifier = NSUserInterfaceItemIdentifier("cmux.browserProfile.create.name")
        nameField.setAccessibilityLabel(BrowserProfileStrings.createDialogNameLabel)

        let fieldWidth = inner - 48 - Metrics.space3
        let box = ThemedFieldBox(field: nameField, height: 28 * Typography.userScale)
        box.widthAnchor.constraint(equalToConstant: fieldWidth).isActive = true

        let fieldCol = makeStack([makeSectionLabel(BrowserProfileStrings.createDialogNameLabel), box], vertical: true, spacing: Metrics.space1, width: fieldWidth)
        return makeStack([avatarButton, fieldCol], vertical: false, spacing: Metrics.space3, width: inner)
    }

    private func buildColorSection(inner: CGFloat) -> NSView {
        let onPick: (GroupColor?) -> Void = { [weak self] picked in
            self?.selectedColor = picked
            self?.refreshPreview()
            self?.refreshSelectionState()
        }
        let swatches = GroupColor.allCases.map { ProfileColorSwatchButton(color: $0, onSelect: onPick) }
            + [ProfileColorSwatchButton(color: nil, onSelect: onPick)]
        colorButtons = swatches
        let row = makeStack(swatches, vertical: false, spacing: 12)
        return makeStack([makeSectionLabel(BrowserProfileStrings.createDialogColorLabel), row], vertical: true, spacing: Metrics.space2, width: inner)
    }

    private func buildIconSection(inner: CGFloat) -> NSView {
        moreIconsButton.configure(title: BrowserProfileStrings.createDialogMoreIcons)
        moreIconsButton.target = self
        moreIconsButton.action = #selector(moreIconsPressed(_:))
        moreIconsButton.identifier = NSUserInterfaceItemIdentifier("cmux.browserProfile.create.moreIcons")
        let headerRow = makeBar(leading: makeSectionLabel(BrowserProfileStrings.createDialogIconLabel), trailing: moreIconsButton, width: inner, height: 18)

        let onPick: (String?) -> Void = { [weak self] picked in
            self?.selectedIcon = picked
            self?.refreshPreview()
            self?.refreshSelectionState()
            self?.syncAssetObservation()
        }
        let tiles = [ProfileIconTileButton(symbolName: nil, initialLabel: currentInitial, onSelect: onPick)]
            + Self.curatedSymbols.map { ProfileIconTileButton(symbolName: $0, initialLabel: nil, onSelect: onPick) }
        iconTiles = tiles

        let perRow = 8
        let gap: CGFloat = 6
        let tileWidth = floor((inner - gap * CGFloat(perRow - 1)) / CGFloat(perRow))
        let rows: [NSStackView] = stride(from: 0, to: tiles.count, by: perRow).map { start in
            let slice = Array(tiles[start..<min(start + perRow, tiles.count)])
            for tile in slice {
                tile.widthAnchor.constraint(equalToConstant: tileWidth).isActive = true
                tile.heightAnchor.constraint(equalToConstant: 34).isActive = true
            }
            return makeStack(slice, vertical: false, spacing: gap)
        }
        let grid = makeStack(rows, vertical: true, spacing: gap)
        return makeStack([headerRow, grid], vertical: true, spacing: Metrics.space2, width: inner)
    }

    private func buildFooter(inner: CGFloat) -> NSView {
        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false
        cancelButton.translatesAutoresizingMaskIntoConstraints = false
        createButton.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(cancelButton)
        footer.addSubview(createButton)
        let rowHeight = ceil(max(cancelButton.intrinsicContentSize.height, createButton.intrinsicContentSize.height))
        NSLayoutConstraint.activate([
            footer.widthAnchor.constraint(equalToConstant: inner),
            footer.heightAnchor.constraint(equalToConstant: max(rowHeight, 26 * Typography.userScale)),
            createButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            createButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            cancelButton.trailingAnchor.constraint(equalTo: createButton.leadingAnchor, constant: -Metrics.space2),
            cancelButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
        ])
        return footer
    }
}
