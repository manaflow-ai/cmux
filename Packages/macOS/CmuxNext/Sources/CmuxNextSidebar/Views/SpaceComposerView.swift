public import AppKit
public import CmuxNextDesign

/// The Create a Space page (Lucas 2026-12-07, after Arc's): shown in the sidebar over a space that was just made,
/// it names the space and picks its icon, browser profile, theme, background and color. Create Space keeps the space with
/// those choices; Cancel (or Escape) removes it. The App owns the space and runs every choice
/// (`SidebarView.spaceComposer`); this view draws the page and reports the person's input.
public final class SpaceComposerView: NSView, NSTextFieldDelegate {
    /// Create Space: the typed name and the picked color.
    public var onCreate: ((_ name: String, _ color: GroupColor?) -> Void)?
    public var onCancel: (() -> Void)?
    /// A sideways swipe toward the space before (fingers to the right): the page leaves as Cancel does.
    public var onSwipeBack: (() -> Void)?
    /// The icon slot was pressed: the App opens the icon picker at it.
    public var onPickIcon: ((NSView) -> Void)?
    /// The Theme row was pressed: the App opens the theme picker.
    public var onPickTheme: ((NSView) -> Void)?
    /// The browser profiles the Browser Profile row offers (the App builds it from its profiles).
    public var browserProfileMenu: (() -> NSMenu?)?
    /// The computers the Computer row offers (This Mac, discovered hosts, Add Remote Host…).
    public var computerMenu: (() -> NSMenu?)?
    /// The Background row was pressed: the App opens the Set Space Background step (``SpaceComposerBackgroundStep``).
    public var onPickBackground: ((NSView) -> Void)?

    /// The space's icon; nil shows the dashed "+".
    public var icon: NSImage? { didSet { applyIcon() } }
    /// The space's target computer; nil shows "This Mac".
    public var computerTitle: String? {
        didSet { computerValue.stringValue = computerTitle ?? Strings.spaceComposerThisMac; needsLayout = true }
    }
    /// True while typing a custom SSH destination (`Add Remote Host…`).
    public var showsRemoteHostField = false {
        didSet {
            remoteHostRow.isHidden = !showsRemoteHostField
            updateCreateEnabled()
            needsLayout = true
        }
    }
    public var browserProfileTitle = "" { didSet { profileValue.stringValue = browserProfileTitle; needsLayout = true } }
    /// The space's theme by name; nil is the app's own ("Same as App").
    public var themeTitle: String? {
        didSet { themeValue.stringValue = themeTitle ?? Strings.spaceComposerSameAsApp; needsLayout = true }
    }
    /// The space's own background by name; nil follows the app's ("Same as App").
    public var backgroundTitle: String? {
        didSet { backgroundValue.stringValue = backgroundTitle ?? Strings.spaceComposerSameAsApp; needsLayout = true }
    }
    public var color: GroupColor? {
        didSet { art.color = color }
    }

    private let art = SpaceComposerArt()
    private let titleLabel = ChromeLabel(labelWithString: Strings.spaceComposerTitle)
    private let subtitleLabel = ChromeLabel(wrappingLabelWithString: Strings.spaceComposerSubtitle)
    private let nameRow = SpaceComposerRow()
    private let iconSlot = SpaceComposerRow()
    private let iconImage = NSImageView()
    private let iconDash = CAShapeLayer()
    private let nameField = NSTextField()
    private let computerRow = SpaceComposerRow()
    private let computerGlyph = NSImageView()
    private let computerLabel = ChromeLabel(labelWithString: Strings.spaceComposerComputer)
    private let computerValue = ChromeLabel(labelWithString: Strings.spaceComposerThisMac)
    private let computerChevron = NSImageView()
    private let remoteHostRow = SpaceComposerRow()
    private let remoteHostGlyph = NSImageView()
    private let remoteHostField = NSTextField()
    private let profileRow = SpaceComposerRow()
    private let profileGlyph = NSImageView()
    private let profileLabel = ChromeLabel(labelWithString: Strings.spaceComposerBrowserProfile)
    private let profileValue = ChromeLabel(labelWithString: "")
    private let profileChevron = NSImageView()
    private let themeRow = SpaceComposerRow()
    private let themeGlyph = NSImageView()
    private let themeLabel = ChromeLabel(labelWithString: Strings.spaceComposerTheme)
    private let themeValue = ChromeLabel(labelWithString: "")
    private let themeChevron = NSImageView()
    private let backgroundRow = SpaceComposerRow()
    private let backgroundGlyph = NSImageView()
    private let backgroundLabel = ChromeLabel(labelWithString: Strings.spaceComposerBackground)
    private let backgroundValue = ChromeLabel(labelWithString: Strings.spaceComposerSameAsApp)
    private let backgroundChevron = NSImageView()
    private let createButton = SpaceComposerButton(style: .primary, title: Strings.spaceComposerCreate)
    private let cancelButton = SpaceComposerButton(style: .quiet, title: Strings.spaceComposerCancel)

    static let rowHeight: CGFloat = 34
    static let buttonHeight: CGFloat = 32

    override public init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(Strings.spaceComposerTitle)
        titleLabel.alignment = .center
        subtitleLabel.alignment = .center
        subtitleLabel.maximumNumberOfLines = 3
        for view in [art, titleLabel, subtitleLabel, nameRow, computerRow, remoteHostRow, profileRow, themeRow, backgroundRow, createButton, cancelButton] as [NSView] {
            addSubview(view)
        }

        iconSlot.restsClear = true
        iconSlot.onPress = { [weak self] slot in self?.onPickIcon?(slot) }
        iconSlot.setAccessibilityRole(.button)
        iconSlot.setAccessibilityLabel(Strings.spaceComposerIcon)
        iconSlot.layer?.addSublayer(iconDash)
        iconDash.fillColor = nil
        iconDash.lineWidth = 1
        iconDash.lineDashPattern = [2, 2]
        iconImage.imageScaling = .scaleProportionallyDown
        iconSlot.addSubview(iconImage)
        nameRow.addSubview(iconSlot)
        nameField.isBordered = false
        nameField.isBezeled = false
        nameField.drawsBackground = false
        nameField.focusRingType = .none
        nameField.lineBreakMode = .byTruncatingTail
        nameField.usesSingleLineMode = true
        nameField.cell?.isScrollable = true
        nameField.delegate = self
        nameField.setAccessibilityLabel(Strings.spaceComposerNamePlaceholder)
        nameRow.addSubview(nameField)

        computerRow.onPress = { [weak self] row in self?.openComputerMenu(from: row) }
        computerRow.setAccessibilityElement(true)
        computerRow.setAccessibilityRole(.popUpButton)
        computerRow.setAccessibilityLabel(Strings.spaceComposerComputer)
        for view in [computerGlyph, computerLabel, computerValue, computerChevron] as [NSView] { computerRow.addSubview(view) }
        remoteHostRow.isHidden = true
        remoteHostField.isBordered = false
        remoteHostField.isBezeled = false
        remoteHostField.drawsBackground = false
        remoteHostField.focusRingType = .none
        remoteHostField.lineBreakMode = .byTruncatingTail
        remoteHostField.usesSingleLineMode = true
        remoteHostField.cell?.isScrollable = true
        remoteHostField.delegate = self
        remoteHostField.setAccessibilityLabel(Strings.spaceComposerRemoteHostPlaceholder)
        remoteHostRow.addSubview(remoteHostGlyph)
        remoteHostRow.addSubview(remoteHostField)

        profileRow.onPress = { [weak self] row in self?.openProfileMenu(from: row) }
        profileRow.setAccessibilityElement(true)
        profileRow.setAccessibilityRole(.popUpButton)
        profileRow.setAccessibilityLabel(Strings.spaceComposerBrowserProfile)
        for view in [profileGlyph, profileLabel, profileValue, profileChevron] as [NSView] { profileRow.addSubview(view) }
        themeRow.onPress = { [weak self] row in self?.onPickTheme?(row) }
        themeRow.setAccessibilityElement(true)
        themeRow.setAccessibilityRole(.button)
        themeRow.setAccessibilityLabel(Strings.spaceComposerTheme)
        for view in [themeGlyph, themeLabel, themeValue, themeChevron] as [NSView] { themeRow.addSubview(view) }
        backgroundRow.onPress = { [weak self] row in self?.onPickBackground?(row) }
        backgroundRow.setAccessibilityElement(true)
        backgroundRow.setAccessibilityRole(.button)
        backgroundRow.setAccessibilityLabel(Strings.spaceComposerBackground)
        for view in [backgroundGlyph, backgroundLabel, backgroundValue, backgroundChevron] as [NSView] { backgroundRow.addSubview(view) }
        computerGlyph.image = Self.symbol("desktopcomputer")
        computerChevron.image = Self.symbol("chevron.up.chevron.down", size: 10)
        remoteHostGlyph.image = Self.symbol("terminal")
        profileGlyph.image = Self.symbol("globe")
        themeGlyph.image = Self.symbol("paintbrush.pointed")
        backgroundGlyph.image = Self.symbol("photo")
        backgroundChevron.image = Self.symbol("chevron.right", size: 10)
        profileChevron.image = Self.symbol("chevron.up.chevron.down", size: 10)
        themeChevron.image = Self.symbol("chevron.right", size: 10)

        createButton.onPress = { [weak self] in self?.create() }
        cancelButton.onPress = { [weak self] in self?.onCancel?() }
        updateCreateEnabled()
        applyIcon()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override public var isFlipped: Bool { true }
    nonisolated override public var wantsUpdateLayer: Bool { true }
    override public var mouseDownCanMoveWindow: Bool { false }

    /// Puts the caret in the name field (the page opens ready to type, as Arc's does).
    public func focusName() {
        FocusRoute(.person, "the person opened the Create a Space page").moveKeyboard(in: window, to: nameField)
    }

    /// Puts the caret in the inline SSH host field (`Add Remote Host…`).
    public func focusRemoteHost() {
        FocusRoute(.person, "the person chose Add Remote Host on the Create a Space page").moveKeyboard(in: window, to: remoteHostField)
    }

    /// Sets the space name field when the person has not typed one yet.
    public func setNameIfEmpty(_ value: String) {
        guard name.isEmpty else { return }
        nameField.stringValue = value
        updateCreateEnabled()
    }

    /// The name typed so far, trimmed.
    public var name: String { nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The custom remote host destination typed so far, trimmed.
    public var remoteHostText: String { remoteHostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }

    // MARK: Layout

    override public func layout() {
        super.layout()
        let inset = Metrics.space3, width = bounds.width - 2 * inset
        var y: CGFloat = 28
        art.frame = NSRect(x: ((bounds.width - SpaceComposerArt.size.width) / 2).rounded(), y: y,
                           width: SpaceComposerArt.size.width, height: SpaceComposerArt.size.height)
        y = art.frame.maxY + 14
        titleLabel.font = .systemFont(ofSize: TypeScale.title, weight: TypeScale.emphasis)
        let titleHeight = ceil(titleLabel.size(forWidth: width).height)
        titleLabel.frame = NSRect(x: inset, y: y, width: width, height: titleHeight)
        y = titleLabel.frame.maxY + 4
        subtitleLabel.font = .systemFont(ofSize: TypeScale.detail)
        let subtitleHeight = ceil(subtitleLabel.size(forWidth: width - 2 * Metrics.space2).height)
        subtitleLabel.frame = NSRect(x: inset + Metrics.space2, y: y, width: width - 2 * Metrics.space2, height: subtitleHeight)
        y = subtitleLabel.frame.maxY + 20

        let rowGap: CGFloat = 6
        var rows: [SpaceComposerRow] = [nameRow, computerRow]
        if showsRemoteHostField { rows.append(remoteHostRow) }
        rows.append(contentsOf: [profileRow, themeRow, backgroundRow])
        for row in rows {
            row.frame = NSRect(x: inset, y: y, width: width, height: Self.rowHeight)
            y = row.frame.maxY + rowGap
        }
        layoutNameRow()
        layoutValueRow(computerRow, glyph: computerGlyph, label: computerLabel, value: computerValue, chevron: computerChevron)
        if showsRemoteHostField { layoutRemoteHostRow() }
        layoutValueRow(profileRow, glyph: profileGlyph, label: profileLabel, value: profileValue, chevron: profileChevron)
        layoutValueRow(themeRow, glyph: themeGlyph, label: themeLabel, value: themeValue, chevron: themeChevron)
        layoutValueRow(backgroundRow, glyph: backgroundGlyph, label: backgroundLabel, value: backgroundValue, chevron: backgroundChevron)

        let bottomInset: CGFloat = 12
        cancelButton.frame = NSRect(x: inset, y: bounds.height - bottomInset - 28, width: width, height: 28)
        createButton.frame = NSRect(x: inset, y: cancelButton.frame.minY - 2 - Self.buttonHeight, width: width, height: Self.buttonHeight)
    }

    private var leading: CGFloat { 10 }

    private func layoutNameRow() {
        let slot: CGFloat = 20, h = nameRow.bounds.height
        iconSlot.frame = NSRect(x: leading - 2, y: ((h - slot) / 2).rounded(), width: slot, height: slot)
        iconImage.frame = iconSlot.bounds.insetBy(dx: 2, dy: 2)
        iconDash.frame = iconSlot.bounds
        iconDash.path = CGPath(roundedRect: iconSlot.bounds.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 5, cornerHeight: 5, transform: nil)
        nameField.font = .systemFont(ofSize: TypeScale.body, weight: .medium)
        let fieldHeight = ceil(nameField.intrinsicContentSize.height)
        let x = iconSlot.frame.maxX + 8
        nameField.frame = NSRect(x: x, y: ((h - fieldHeight) / 2).rounded(), width: max(0, nameRow.bounds.width - x - leading), height: fieldHeight)
    }

    private func layoutRemoteHostRow() {
        let h = remoteHostRow.bounds.height, glyphSide: CGFloat = 16
        remoteHostGlyph.frame = NSRect(x: leading, y: ((h - glyphSide) / 2).rounded(), width: glyphSide, height: glyphSide)
        // The name field's font (layoutNameRow runs first) and the colors here, not in updateLayer: a display hook
        // writes layers only, and this row shows and hides with a layout pass.
        remoteHostField.font = nameField.font
        performWithTheme {
            remoteHostField.textColor = Palette.textPrimary
            remoteHostField.placeholderAttributedString = NSAttributedString(string: Strings.spaceComposerRemoteHostPlaceholder, attributes: [
                .foregroundColor: Palette.textTertiary, .font: remoteHostField.font ?? .systemFont(ofSize: TypeScale.body),
            ])
        }
        let fieldHeight = ceil(remoteHostField.intrinsicContentSize.height)
        let x = remoteHostGlyph.frame.maxX + 8
        remoteHostField.frame = NSRect(x: x, y: ((h - fieldHeight) / 2).rounded(), width: max(0, remoteHostRow.bounds.width - x - leading), height: fieldHeight)
    }

    private func layoutValueRow(_ row: SpaceComposerRow, glyph: NSImageView, label: ChromeLabel, value: ChromeLabel, chevron: NSImageView) {
        let h = row.bounds.height, glyphSide: CGFloat = 16
        glyph.frame = NSRect(x: leading, y: ((h - glyphSide) / 2).rounded(), width: glyphSide, height: glyphSide)
        label.font = .systemFont(ofSize: TypeScale.body, weight: .medium)
        value.font = .systemFont(ofSize: TypeScale.body)
        value.lineBreakMode = .byTruncatingTail
        let labelSize = label.naturalSize, chevronSide: CGFloat = 12
        let labelX = glyph.frame.maxX + 8
        label.frame = NSRect(x: labelX, y: ((h - labelSize.height) / 2).rounded(), width: ceil(labelSize.width), height: ceil(labelSize.height))
        chevron.frame = NSRect(x: row.bounds.width - leading - chevronSide, y: ((h - chevronSide) / 2).rounded(), width: chevronSide, height: chevronSide)
        let valueSize = value.naturalSize
        let valueMaxX = chevron.frame.minX - 6, valueMinX = label.frame.maxX + 8
        let valueWidth = min(ceil(valueSize.width), max(0, valueMaxX - valueMinX))
        value.frame = NSRect(x: valueMaxX - valueWidth, y: ((h - valueSize.height) / 2).rounded(), width: valueWidth, height: ceil(valueSize.height))
    }

    // MARK: Paint

    override public func updateLayer() {
        performWithTheme {
            titleLabel.textColor = Palette.textPrimary
            subtitleLabel.textColor = Palette.textSecondary
            nameField.textColor = Palette.textPrimary
            nameField.placeholderAttributedString = NSAttributedString(string: Strings.spaceComposerNamePlaceholder, attributes: [
                .foregroundColor: Palette.textTertiary, .font: NSFont.systemFont(ofSize: TypeScale.body, weight: .medium),
            ])
            iconDash.strokeColor = (icon == nil ? Palette.textTertiary : .clear).cgColor
            for label in [computerLabel, profileLabel, themeLabel, backgroundLabel] { label.textColor = Palette.textPrimary }
            for value in [computerValue, profileValue, themeValue, backgroundValue] { value.textColor = Palette.textSecondary }
            for glyph in [computerGlyph, computerChevron, remoteHostGlyph, profileGlyph, themeGlyph, backgroundGlyph, profileChevron, themeChevron, backgroundChevron, iconImage] {
                glyph.contentTintColor = Palette.textSecondary
            }
        }
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        if showsRemoteHostField { needsLayout = true } // the remote host field's colors (layoutRemoteHostRow)
    }

    private func applyIcon() {
        iconImage.image = icon ?? Self.symbol("plus", size: 10)
        needsDisplay = true
    }

    private static func symbol(_ name: String, size: CGFloat = 13) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: .medium))
    }

    // MARK: Input

    private func openComputerMenu(from row: NSView) {
        guard let menu = computerMenu?() else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: computerValue.frame.minX - 8, y: row.bounds.maxY + 4), in: row)
    }

    private func openProfileMenu(from row: NSView) {
        guard let menu = browserProfileMenu?() else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: profileValue.frame.minX - 8, y: row.bounds.maxY + 4), in: row)
    }

    private func create() {
        let effectiveName = resolvedName
        guard !effectiveName.isEmpty, !showsRemoteHostField || !remoteHostText.isEmpty else { return }
        onCreate?(effectiveName, color)
    }

    /// The typed name, or a short label derived from the typed remote host when the name field is blank.
    private var resolvedName: String {
        if !name.isEmpty { return name }
        guard showsRemoteHostField, !remoteHostText.isEmpty else { return "" }
        return Self.shortHostName(remoteHostText)
    }

    private static func shortHostName(_ destination: String) -> String {
        var host = destination
        if host.lowercased().hasPrefix("ssh://") { host = String(host.dropFirst(6)) }
        if let slash = host.firstIndex(of: "/") { host = String(host[..<slash]) }
        if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
        if let colon = host.lastIndex(of: ":"), !host.hasPrefix("[") { host = String(host[..<colon]) }
        return host.split(separator: ".").first.map(String.init) ?? host
    }

    private func updateCreateEnabled() {
        createButton.isEnabled = !resolvedName.isEmpty && (!showsRemoteHostField || !remoteHostText.isEmpty)
    }

    public func controlTextDidChange(_ obj: Notification) { updateCreateEnabled() }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)): create(); return true
        case #selector(NSResponder.cancelOperation(_:)): onCancel?(); return true
        default: return false
        }
    }

    override public func cancelOperation(_ sender: Any?) { onCancel?() }

    /// The sideways travel of the trackpad gesture under way; nil once it has gone back (one per gesture).
    private var swipeTravel: CGSize? = .zero

    /// The list's swipe is hidden under the page, so the page reads the trackpad itself: a swipe to the right
    /// (toward the space before) of 24 pt, more sideways than up or down, leaves the page.
    override public func scrollWheel(with event: NSEvent) {
        guard event.hasPreciseScrollingDeltas else { return super.scrollWheel(with: event) }
        if event.phase.contains(.began) { swipeTravel = .zero }
        guard event.momentumPhase.isEmpty, var travel = swipeTravel else { return }
        travel.width += event.scrollingDeltaX
        travel.height += event.scrollingDeltaY
        swipeTravel = travel
        if travel.width > 24, travel.width > 2 * abs(travel.height) {
            swipeTravel = nil
            onSwipeBack?()
        }
    }
}
