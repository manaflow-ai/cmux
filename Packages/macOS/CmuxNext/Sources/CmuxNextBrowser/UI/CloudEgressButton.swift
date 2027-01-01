public import AppKit
import CmuxNextActions
import CmuxNextDesign
public import CmuxNextIcons

extension BrowserEgressSwitch {
    /// The machine's glyph: the cloud, or a computer for an SSH host.
    public var machineIcon: IconName { machineIsCloud ? .cloud : .machineRemote }

    /// The hover text: where this page loads from and what a click does.
    var help: String {
        switch (choice, leavesFromCloud) {
        case (.automatic, true): Strings.egressHelpAutomaticCloud(machineName)
        case (.automatic, false): Strings.egressHelpAutomaticLocal(machineName)
        case (.cloud, _): Strings.egressHelpCloud(machineName)
        case (.local, _): Strings.egressHelpLocal(machineName)
        }
    }

    /// The accessibility label: where the page loads from.
    var label: String { leavesFromCloud ? Strings.egressFromMachine(machineName) : Strings.egressFromThisMac }
}

/// The egress switch, right before Annotate Page in the omnibar of a Cloud browser tab: the cloud while the page
/// loads from the Cloud machine, the Mac while it loads from this Mac. A click sends every site the other way
/// (`BrowserEgressSwitch.toggled`); its menu (right click, or Control-click) offers all three choices, Automatic
/// included. The plate, size and hover are the star's, as Annotate Page's.
final class CloudEgressButton: NSView, PointerHoverReporting {
    private let image = InkCenteredGlyphView()
    private var hover: PointerHover?
    private var isHovered: Bool { hover?.isHovering ?? false }
    var isPointerHovering: Bool { isHovered }
    /// A choice was made (a click's toggle or a menu row).
    var onChoose: ((BrowserEgressSwitch.Choice) -> Void)?
    /// Shows `menu` under the button; tests replace it (a real menu runs its own tracking loop).
    var popUpMenu: (NSMenu, NSView) -> Void = { menu, view in
        menu.popUp(positioning: nil, at: CmuxPopoverAnchor.menuPoint(for: menu, in: view, gap: PopupPlacement.defaultGap), in: view)
    }

    /// What the switch shows; nil while hidden.
    private(set) var shown: BrowserEgressSwitch?
    /// The menu's three choices, actions of the switch's own registry: `makeMenuItem` builds the rows and the registry
    /// runs them, with no selector of their own (check-menu-actions.py). Not the app's registry: there they would join
    /// the palette and the control catalog as bare choices. Its rows' target holds it weakly; the switch keeps it.
    private lazy var choiceActions: ActionRegistry = {
        let registry = ActionRegistry()
        for choice in BrowserEgressSwitch.Choice.allCases {
            registry.register(Action(id: Self.actionID(of: choice), title: choice.rawValue) { [weak self] in
                self?.onChoose?(choice)
            })
        }
        return registry
    }()
    struct GlyphKey: Hashable {
        let icon: IconName
        let size: CGFloat
    }

    struct TintState: Equatable {
        let inkColor: CGColor
    }

    struct FillState: Equatable {
        let fillColor: CGColor?
    }

    private static let glyphCacheLimit = 8
    private let density = DensityBinding()
    private var cachedGlyphs: [GlyphKey: NSImage] = [:]
    private(set) var appliedGlyphKey: GlyphKey?
    private(set) var appliedTintState: TintState?
    private(set) var appliedFillState: FillState?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerCurve = .circular
        translatesAutoresizingMaskIntoConstraints = false
        image.autoresizingMask = [.width, .height]
        addSubview(image)
        NSLayoutConstraint.activate([
            density.bind(widthAnchor.constraint(equalToConstant: 0)) { OmnibarStyle.starPlateSize },
            density.bind(heightAnchor.constraint(equalToConstant: 0)) { OmnibarStyle.starPlateSize },
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityIdentifier("cmux.browser.cloudEgress")
        hover = PointerHover(self) { [weak self] _ in self?.paintFill(animated: true) }
        density.update { [weak self] in
            self?.applyImage()
            self?.applySpacing()
        }
        applyTint()
        density.start()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Shows `state` (nil hides nothing here: the bar hides the view).
    func show(_ state: BrowserEgressSwitch?) {
        guard state != shown else { return }
        shown = state
        guard let state else { return }
        toolTip = state.help
        setAccessibilityLabel(state.label)
        setAccessibilityValue(state.choice.rawValue)
        setAccessibilityHelp(state.help)
        applyImage()
    }

    /// The glyph shown now (tests).
    var shownIcon: IconName? { shown.map { $0.leavesFromCloud ? $0.machineIcon : .machineLocal } }

    private func applyImage() {
        guard let icon = shownIcon else { return }
        let size = AnnotatePageButton.side(star: OmnibarStyle.starIconSize)
        let key = GlyphKey(icon: icon, size: size)
        if appliedGlyphKey == key, image.glyph != nil { return }
        let glyph: NSImage
        if let cached = cachedGlyphs[key] {
            glyph = cached
        } else {
            if cachedGlyphs.count >= Self.glyphCacheLimit {
                cachedGlyphs.removeAll(keepingCapacity: true)
            }
            glyph = NSImage.icon(icon, size: size)
            cachedGlyphs[key] = glyph
        }
        image.glyph = glyph
        appliedGlyphKey = key
    }

    private func applySpacing() {
        guard let stack = superview as? NSStackView, stack.arrangedSubviews.contains(self) else { return }
        stack.setCustomSpacing(AnnotatePageButton.starSpacing, after: self)
    }

    override func layout() {
        super.layout()
        let radius = OmnibarStyle.starPlateCornerRadius(side: min(bounds.width, bounds.height))
        if layer?.cornerRadius != radius { layer?.cornerRadius = radius }
        if image.frame != bounds { image.frame = bounds }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// A click (or VoiceOver's press) toggles.
    func press() {
        guard let shown else { return }
        onChoose?(shown.toggled)
    }

    override func accessibilityPerformPress() -> Bool {
        press()
        return true
    }

    override func accessibilityPerformShowMenu() -> Bool {
        showChoices()
        return true
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { return showChoices() }
        press()
    }

    override func rightMouseDown(with event: NSEvent) { showChoices() }

    /// The three choices, the current one checked.
    func choicesMenu() -> NSMenu? {
        guard let shown else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for choice in BrowserEgressSwitch.Choice.allCases {
            let title = switch choice {
            case .automatic: Strings.egressMenuAutomatic(shown.machineName)
            case .cloud: Strings.egressMenuCloud(shown.machineName)
            case .local: Strings.egressMenuLocal
            }
            guard let item = choiceActions.makeMenuItem(for: Self.actionID(of: choice)) else { continue }
            item.title = title
            item.image = Self.menuIcon(of: choice, in: shown)
            item.state = choice == shown.choice ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    /// A row's glyph: the machine for every site from it, this Mac for every site from here; Automatic, none.
    static func menuIcon(of choice: BrowserEgressSwitch.Choice, in shown: BrowserEgressSwitch) -> NSImage? {
        switch choice {
        case .automatic: nil
        case .cloud: NSImage.icon(shown.machineIcon, size: 16)
        case .local: NSImage.icon(.machineLocal, size: 16)
        }
    }

    /// A choice's action in the menu's registry, which `ActionRegistry.menuRun(of:)` reads off its row.
    static func actionID(of choice: BrowserEgressSwitch.Choice) -> ActionID {
        ActionID(rawValue: "browser.egress.\(choice.rawValue)")
    }

    private func showChoices() {
        guard let menu = choicesMenu() else { return }
        popUpMenu(menu, self)
    }

    /// No cursor rect of its own: the bar's arrow shows over it (`OmnibarPointer`).
    override func resetCursorRects() {}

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
        applySpacing()
        hover?.refresh()
        applyTint()
        if window != nil { needsDisplay = true }
    }

    nonisolated override var wantsUpdateLayer: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTint()
        needsDisplay = true
    }

    /// Re-reads the bar's ink (a look change: glass, transparency; `AddressBarView.repaintInk`).
    func repaintInk() { applyTint(); needsDisplay = true }

    private func applyTint() {
        performWithTheme {
            let ink = OmnibarStyle.inBarIconInk(for: self)
            let nextTint = TintState(inkColor: ink.cgColor)
            if appliedTintState == nextTint, image.contentTintColor != nil { return }
            image.contentTintColor = ink
            appliedTintState = nextTint
        }
    }

    override func updateLayer() {
        if layer?.animation(forKey: "backgroundColor") == nil { paintFill(animated: false) }
    }

    private func paintFill(animated: Bool) {
        guard let layer else { return }
        performWithTheme {
            let fill = isHovered ? OmnibarStyle.starHoverFill(isDark: themeScope.tokens.isDark) : nil
            let fillCG = fill?.cgColor
            let nextState = FillState(fillColor: fillCG)
            let shown = fill == nil && layer.backgroundColor?.alpha == 0 ? nil : layer.backgroundColor
            if !animated,
               layer.animation(forKey: "backgroundColor") == nil,
               appliedFillState == nextState,
               shown == fillCG {
                return
            }
            ChromeHover.paint(layer, fill, animated: animated && window != nil)
            appliedFillState = nextState
        }
    }
}
