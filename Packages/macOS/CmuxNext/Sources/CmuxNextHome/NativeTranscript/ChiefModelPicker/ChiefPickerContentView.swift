import AppKit
import CmuxNextDesign
import CmuxNextHomeModel

/// What a model picker shows: Chief's engine (harnesses with their sign-ins, models, reasoning) and its permission
/// mode.
struct ChiefPickerSnapshot: Equatable {
    var engine: HomeChiefOnboardingEngine
    var mode: ChiefPermissionMode
    var canChooseMode: Bool
    var modeManaged: Bool
}

/// The inside of a model picker card, in one of the four designs (``ChiefPickerVariant``). Every design has the
/// same parts and the same keys, laid out differently (ChiefPickerContentView+Layout.swift):
///
/// - Type to filter the models; Up and Down move the highlight, Return picks it and closes, Escape closes.
/// - Left and Right (with an empty search) step through the harnesses; Tab steps the reasoning level and
///   Shift-Tab the permission mode.
///
/// It draws no glass of its own: it sits on the picker's one glass card (no glass on glass). Its inks follow the
/// card's appearance (``HomeChiefOnboardingInk``).
final class ChiefPickerContentView: NSView, NSTextFieldDelegate {
    let variant: ChiefPickerVariant
    var onAction: (HomeChiefOnboardingAction) -> Void = { _ in }
    var onClose: () -> Void = {}

    let searchIcon = NSImageView()
    let searchField = NSTextField()
    /// The search's recessed well (Control Center and Inspector); none on the lens and Spotlight, whose search is a
    /// header.
    let searchWell = NSView()
    let models = ChiefPickerList()
    let efforts = ChiefPickerList()
    let effortSegments = HomeChiefOnboardingSegments()
    /// Permissions: Bypass, Auto and Manual as checked rows, the picked one checked and bold (as Fable's picker).
    let modes = ChiefPickerList()
    let modeDetail = ChromeLabel(wrappingLabelWithString: "")
    let reasoningHeader = ChromeLabel(labelWithString: HomeChiefOnboardingStrings.reasoning)
    let permissionsHeader = ChromeLabel(labelWithString: HomeChiefOnboardingStrings.permissions)
    let harnessHeader = ChromeLabel(labelWithString: HomeChiefOnboardingStrings.harness)
    let accountHeader = ChromeLabel(labelWithString: HomeChiefOnboardingStrings.account)
    let noReasoning = ChromeLabel(labelWithString: HomeChiefOnboardingStrings.noReasoning)
    /// The segmented harness bar's track (Control Center).
    let harnessTrack = NSView()
    /// The picked harness's sign-in, as a well of three lines (Inspector) or one receipt line (the others).
    let accountWell = NSView()
    let accountText = ChromeLabel(wrappingLabelWithString: "")
    let footer = ChromeLabel(labelWithString: "")
    let keyHints = ChromeLabel(labelWithString: "")
    let signIn = HomeChiefOnboardingButton(style: .link, title: HomeChiefOnboardingStrings.signInShort)
    /// More Settings…: Settings > Chief, with every Chief setting (also Command-Comma while the picker shows).
    let moreSettings = HomeChiefOnboardingButton(style: .link, title: HomeChiefOnboardingStrings.moreSettings)
    let moreKey = ChromeLabel(labelWithString: "⌘,")
    let avatar = ChiefPickerAvatar()
    private(set) var harnessButtons: [ChiefPickerHarnessButton] = []
    /// The hairlines the layout asks for, one view each (``syncLines(_:)``).
    var lines: [NSView] = []
    private(set) var snapshot: ChiefPickerSnapshot?
    private(set) var ink = HomeChiefOnboardingInk.dark
    private var query = ""

    init(variant: ChiefPickerVariant) {
        self.variant = variant
        super.init(frame: CGRect(origin: .zero, size: variant.size))
        wantsLayer = true
        searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        searchIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: variant == .spotlight ? 15 : 12, weight: TypeScale.regular)
        searchField.isBordered = false
        searchField.isBezeled = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        // The search field is the picker's one keyboard hub (a combo box): a click on a segment or the sign-in link
        // leaves the keys in it, so arrows, Tab, Return and Escape keep working after any click.
        effortSegments.takesKeyFocus = false
        signIn.takesKeyFocus = false
        moreSettings.takesKeyFocus = false
        moreSettings.onClick = { [weak self] in
            guard let self else { return }
            onClose()
            onAction(.moreSettings)
        }
        moreKey.isSelectable = false
        moreKey.setAccessibilityElement(false)
        addSubview(moreSettings)
        addSubview(moreKey)
        searchField.usesSingleLineMode = true
        searchField.lineBreakMode = .byTruncatingTail
        searchField.cell?.isScrollable = true
        searchField.font = .systemFont(ofSize: variant == .spotlight ? TypeScale.Base.title + 2 : TypeScale.Base.body)
        searchField.delegate = self
        searchField.setAccessibilityLabel(HomeChiefOnboardingStrings.searchModels)
        for view in [searchWell, harnessTrack, accountWell] { view.wantsLayer = true }
        for label in [modeDetail, reasoningHeader, permissionsHeader, harnessHeader, accountHeader, noReasoning, accountText, footer, keyHints] {
            label.isSelectable = false
        }
        for header in [reasoningHeader, permissionsHeader, harnessHeader, accountHeader] {
            header.font = .systemFont(ofSize: TypeScale.Base.caption, weight: TypeScale.emphasis)
            header.setAccessibilityRole(.staticText)
        }
        for label in [modeDetail, noReasoning, footer, keyHints, moreKey] { label.font = .systemFont(ofSize: TypeScale.Base.caption) }
        accountText.font = .systemFont(ofSize: TypeScale.Base.caption)
        accountText.maximumNumberOfLines = 3
        modeDetail.maximumNumberOfLines = 2
        footer.lineBreakMode = .byTruncatingMiddle
        keyHints.stringValue = HomeChiefOnboardingStrings.keyHints
        models.setAccessibilityLabel(HomeChiefOnboardingStrings.models)
        efforts.setAccessibilityLabel(HomeChiefOnboardingStrings.reasoning)
        effortSegments.setAccessibilityLabel(HomeChiefOnboardingStrings.reasoning)
        modes.setAccessibilityLabel(HomeChiefOnboardingStrings.permissions)
        // Concentric: a row's pill sits `inset` in from its column, so its radius is the card's less the inset,
        // never below a list row's own.
        let rowInset: CGFloat = variant == .controlCenter ? 8 : 6
        for list in [models, efforts, modes] {
            list.inset = rowInset
            list.rowRadius = max(6, min(10, variant.cornerRadius - rowInset - 4))
        }
        models.onPick = { [weak self] id in self?.onAction(.model(id.isEmpty ? nil : id)) }
        efforts.onPick = { [weak self] id in self?.onAction(.effort(id)) }
        effortSegments.onPick = { [weak self] id in self?.onAction(.effort(id)) }
        modes.onPick = { [weak self] raw in
            guard let self, snapshot?.canChooseMode == true, let mode = ChiefPermissionMode(rawValue: raw) else { return }
            onAction(.choose(mode))
        }
        signIn.onClick = { [weak self] in
            guard let self, let id = snapshot?.engine.harness else { return }
            onAction(.signIn(id))
            onClose()
        }
        for view in parts { addSubview(view) }
        for view in hiddenParts { view.isHidden = true }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(HomeChiefOnboardingStrings.models)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    /// Every part, back to front.
    private var parts: [NSView] {
        [searchWell, harnessTrack, accountWell, avatar, searchIcon, searchField, models, efforts, effortSegments, modes, modeDetail,
         reasoningHeader, permissionsHeader, harnessHeader, accountHeader, noReasoning, accountText, footer, keyHints, signIn]
    }

    /// The parts this design does not use.
    private var hiddenParts: [NSView] {
        switch variant {
        case .lens: [searchWell, harnessTrack, accountWell, accountText, effortSegments, harnessHeader, accountHeader, keyHints]
        case .spotlight: [searchWell, harnessTrack, accountWell, accountText, avatar, effortSegments, harnessHeader, accountHeader]
        case .controlCenter: [accountWell, accountText, avatar, efforts, harnessHeader, accountHeader, keyHints]
        case .inspector: [harnessTrack, avatar, effortSegments, footer, keyHints]
        }
    }

    /// The look this design gives a harness.
    private var harnessLook: ChiefPickerHarnessButton.Look {
        switch variant {
        case .lens: .rail
        case .spotlight: .pill
        case .controlCenter: .segment
        case .inspector: .pill
        }
    }

    /// Shows `snapshot`; the search, the highlight and the scroll stay.
    func show(_ snapshot: ChiefPickerSnapshot) {
        let previous = self.snapshot
        self.snapshot = snapshot
        let engine = snapshot.engine
        if previous?.engine.harnesses.map(\.id) != engine.harnesses.map(\.id) { rebuildHarnesses(engine.harnesses) }
        for button in harnessButtons {
            button.isOn = button.harnessID == engine.harness
            button.show(account: engine.account(button.harnessID))
        }
        refreshModels()
        let levels = engine.efforts.compactMap { item in item.value.map { (value: $0, title: item.title) } }
        efforts.setEntries(levels.map { ChiefPickerEntry(id: $0.value, title: $0.title, detail: nil, isSelected: $0.value == engine.effort) },
                           emptyText: "")
        noReasoning.isHidden = !levels.isEmpty || hiddenParts.contains(noReasoning)
        effortSegments.setItems(levels)
        effortSegments.selected = engine.effort
        modes.setEntries(ChiefPermissionMode.allCases.map { mode in
            ChiefPickerEntry(id: mode.rawValue, title: HomeChiefOnboardingStrings.mode(mode), detail: nil, isSelected: mode == snapshot.mode)
        }, emptyText: "")
        // An administrator's mode: shown, not offered (dimmed, and a pick does nothing).
        modes.alphaValue = snapshot.canChooseMode ? 1 : 0.5
        modeDetail.stringValue = snapshot.modeManaged ? HomeChiefOnboardingStrings.managed : HomeChiefOnboardingStrings.modeDetail(snapshot.mode)
        let account = engine.account(engine.harness)
        let receipt = [account?.authSource, account?.endpoint].compactMap { $0 }
        footer.stringValue = receipt.isEmpty ? (account.map { _ in HomeChiefOnboardingStrings.notSignedIn } ?? "") : receipt.joined(separator: " · ")
        let status = account.map { $0.ready ? HomeChiefOnboardingStrings.ready
            : $0.installed ? HomeChiefOnboardingStrings.notSignedIn : HomeChiefOnboardingStrings.notInstalled }
        accountText.stringValue = [status, account?.authSource, account?.endpoint].compactMap { $0 }.joined(separator: "\n")
        signIn.isHidden = account == nil || account?.ready == true
        avatar.show(harness: engine.harness, ink: ink)
        applyInk()
        needsLayout = true
    }

    private func rebuildHarnesses(_ harnesses: [HomeChiefOnboardingEngine.Harness]) {
        for button in harnessButtons { button.removeFromSuperview() }
        harnessButtons = harnesses.map { harness in
            let button = ChiefPickerHarnessButton(harness: harness, look: harnessLook)
            button.onClick = { [weak self] in self?.onAction(.harness(harness.id)) }
            button.applyInk(ink)
            addSubview(button)
            return button
        }
    }

    /// The models that match the search.
    private func refreshModels() {
        guard let engine = snapshot?.engine else { return }
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        let entries = engine.models.filter { !$0.isHeader }.compactMap { item -> ChiefPickerEntry? in
            guard needle.isEmpty || item.title.lowercased().contains(needle) || (item.value?.lowercased().contains(needle) ?? false) else { return nil }
            return ChiefPickerEntry(id: item.value ?? "", title: item.title, detail: nil, isSelected: item.value == engine.model)
        }
        models.setEntries(entries, emptyText: HomeChiefOnboardingStrings.noModels)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyInk()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyInk()
        needsLayout = true
    }

    private func applyInk() { // theme-scoped
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ink = dark ? .dark : .light
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        searchIcon.contentTintColor = ink.secondary
        searchField.textColor = ink.text
        searchField.placeholderAttributedString = NSAttributedString(string: HomeChiefOnboardingStrings.searchModels, attributes: [
            .foregroundColor: ink.tertiary, .font: searchField.font ?? NSFont.systemFont(ofSize: TypeScale.Base.body),
        ])
        (searchField.currentEditor() as? NSTextView)?.insertionPointColor = ink.text
        searchWell.layer?.backgroundColor = ink.track.cgColor
        harnessTrack.layer?.backgroundColor = ink.track.cgColor
        accountWell.layer?.backgroundColor = ink.inset.cgColor
        accountWell.layer?.borderColor = ink.separator.cgColor
        accountWell.layer?.borderWidth = hairline
        for header in [reasoningHeader, permissionsHeader, harnessHeader, accountHeader] { header.textColor = ink.secondary }
        for label in [modeDetail, accountText, footer] { label.textColor = ink.secondary }
        for label in [noReasoning, keyHints] { label.textColor = ink.tertiary }
        models.applyInk(ink)
        efforts.applyInk(ink)
        effortSegments.applyInk(ink, hover: ink.hover)
        modes.applyInk(ink)
        signIn.applyInk(.init(text: ink.blue, hoverText: ink.blue, hoverFill: ink.hover, pressedFill: ink.selection))
        moreSettings.applyInk(.init(text: ink.secondary, hoverText: ink.text, hoverFill: ink.hover, pressedFill: ink.selection))
        moreKey.textColor = ink.tertiary
        for button in harnessButtons { button.applyInk(ink) }
        for line in lines { line.layer?.backgroundColor = ink.separator.cgColor }
        avatar.show(harness: snapshot?.engine.harness, ink: ink)
    }

    var hairline: CGFloat { 1 / max(1, window?.backingScaleFactor ?? 2) }

    /// Keeps one hairline view per rect in `rects`.
    func syncLines(_ rects: [CGRect]) {
        while lines.count < rects.count {
            let line = NSView()
            line.wantsLayer = true
            line.layer?.backgroundColor = ink.separator.cgColor
            line.setAccessibilityElement(false)
            addSubview(line, positioned: .below, relativeTo: searchIcon)
            lines.append(line)
        }
        for (line, rect) in zip(lines, rects) {
            line.isHidden = false
            if line.frame != rect { line.frame = rect }
        }
        for line in lines.dropFirst(rects.count) { line.isHidden = true }
    }

    /// Puts the keys in the search, so typing filters at once.
    /// Command-Comma: More Settings… (the app's own Settings… would open the general page).
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, event.charactersIgnoringModifiers == "," {
            moreSettings.onClick()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    func focusSearch() {
        FocusRoute(.person, "Chief model picker opened: its search field").moveKeyboard(in: window, to: searchField)
    }

    func controlTextDidChange(_ obj: Notification) {
        query = searchField.stringValue
        refreshModels()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveUp(_:)): models.moveHighlight(-1)
        case #selector(NSResponder.moveDown(_:)): models.moveHighlight(1)
        case #selector(NSResponder.insertNewline(_:)):
            if models.pickHighlighted() { onClose() }
        case #selector(NSResponder.cancelOperation(_:)): onClose()
        case #selector(NSResponder.moveLeft(_:)) where query.isEmpty: stepHarness(-1)
        case #selector(NSResponder.moveRight(_:)) where query.isEmpty: stepHarness(1)
        case #selector(NSResponder.insertTab(_:)): stepEffort()
        case #selector(NSResponder.insertBacktab(_:)): stepMode()
        default: return false
        }
        return true
    }

    private func stepHarness(_ step: Int) {
        guard let engine = snapshot?.engine else { return }
        let ids = engine.harnesses.map(\.id)
        guard !ids.isEmpty else { return }
        let current = engine.harness.flatMap { ids.firstIndex(of: $0) } ?? 0
        let next = (current + step + ids.count) % ids.count
        onAction(.harness(ids[next]))
    }

    private func stepEffort() {
        guard let engine = snapshot?.engine else { return }
        let values = engine.efforts.compactMap(\.value)
        guard !values.isEmpty else { return }
        let current = engine.effort.flatMap { values.firstIndex(of: $0) } ?? -1
        onAction(.effort(values[(current + 1) % values.count]))
    }

    private func stepMode() {
        guard let snapshot, snapshot.canChooseMode else { return }
        let all = ChiefPermissionMode.allCases
        let current = all.firstIndex(of: snapshot.mode) ?? all.startIndex
        let next = all.index(after: current) == all.endIndex ? all.startIndex : all.index(after: current)
        onAction(.choose(all[next]))
    }

    override func layout() {
        super.layout()
        layoutParts()
    }
}

/// The lens rail's account mark: a person in a 30 pt circle with the picked harness's mark on a badge at its
/// bottom trailing corner.
final class ChiefPickerAvatar: NSView {
    private let person = NSImageView()
    private let badge = NSView()
    private let mark = NSImageView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        badge.wantsLayer = true
        person.image = NSImage(systemSymbolName: "person.fill", accessibilityDescription: nil)
        person.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: TypeScale.regular)
        mark.imageScaling = .scaleProportionallyDown
        for view in [person, badge, mark] as [NSView] { addSubview(view) }
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    func show(harness: String?, ink: HomeChiefOnboardingInk) { // theme-scoped
        layer?.backgroundColor = ink.insetStrong.cgColor
        layer?.borderColor = ink.separatorStrong.cgColor
        layer?.borderWidth = 1 / max(1, window?.backingScaleFactor ?? 2)
        person.contentTintColor = ink.secondary
        badge.layer?.backgroundColor = ink.raised.cgColor
        badge.layer?.borderColor = ink.separatorStrong.cgColor
        badge.layer?.borderWidth = 1 / max(1, window?.backingScaleFactor ?? 2)
        mark.image = harness.flatMap { HomeChiefHarnessMark.image(for: $0, side: 10, dark: ink.isDark) }
        mark.contentTintColor = ink.text
        badge.isHidden = harness == nil
        mark.isHidden = harness == nil
    }

    override func layout() {
        super.layout()
        let side = min(bounds.width, bounds.height)
        layer?.cornerRadius = side / 2
        person.frame = bounds.insetBy(dx: 7, dy: 7)
        let badgeSide: CGFloat = 15
        badge.frame = CGRect(x: bounds.maxX - badgeSide + 3, y: bounds.maxY - badgeSide + 3, width: badgeSide, height: badgeSide)
        badge.layer?.cornerRadius = badgeSide / 2
        mark.frame = badge.frame.insetBy(dx: 2.5, dy: 2.5)
    }
}
