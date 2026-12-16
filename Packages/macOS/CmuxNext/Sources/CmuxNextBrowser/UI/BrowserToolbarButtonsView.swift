public import AppKit
import CmuxNextActions
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextIcons

/// The trailing toolbar buttons (`BrowserToolbarButton`): media hub, zoom level,
/// Favorites, Downloads, design mode, theme, DevTools, profile and More. Engine-neutral: the states come from
/// `BrowserToolbarPolicy` over the bound tab, and a press only reports the
/// button (`onPress`); the App runs the button's catalog action. Holds no
/// key handling: shortcuts go through the action registry.
public final class BrowserToolbarButtonsView: NSStackView {
    /// A button was pressed. The App maps it to its action.
    public var onPress: ((BrowserToolbarButton) -> Void)?
    /// Each render's facts, for the omnibar's Annotate Page button (`BrowserChromeView.wireActions`).
    var onFacts: ((BrowserToolbarFacts) -> Void)?
    /// The display text of an action's shortcut, for the tooltips.
    public var shortcutHint: ((BrowserToolbarButton) -> String?)? { didSet { rebind() } }
    /// The tab's browser profile name, for the profile button's tooltip.
    public var profileName: String? { didSet { render() } }
    /// The tab's browser profile, drawn on the profile button as its avatar (its letter or icon on its
    /// color) in place of the plain person glyph; nil keeps the glyph (an incognito tab).
    public var profileBadge: BrowserProfileBadge? {
        didSet { if profileBadge != oldValue { applyProfileBadge() } }
    }
    /// The profile button's avatar, made the first time a profile shows (tests read it).
    private(set) var profileAvatar: ProfileBadgeView?

    private func applyProfileBadge() {
        guard let button = buttons[.profile] else { return }
        guard let profileBadge else { return button.glyphReplacement = nil }
        let side = ProfileBadgeView.side(forGlyph: OmnibarStyle.toolbarIconSize, limit: OmnibarStyle.buttonSize - 4)
        let avatar = profileAvatar ?? ProfileBadgeView(side: side)
        avatar.setSide(side)
        profileAvatar = avatar
        // Attach before `show` so `ProfileBadgeView.updateLayer` sees its `BrowserChromeView` ancestor on first paint.
        button.glyphReplacement = avatar
        avatar.show(profileBadge)
    }
    /// The App's downloads, read while rendering so an observable list
    /// redraws the button as downloads start and end. Set after `bind`, so
    /// it re-arms the observation to track the list.
    public var downloads: (() -> BrowserToolbarDownloads)? { didSet { rebind() } }
    /// Every tab's media, read the same way.
    public var media: (() -> BrowserToolbarMedia)? { didSet { rebind() } }
    /// The pinned buttons' ids (`browser.toolbarButtons`), read the same way,
    /// so a pin from any window or from cmux.json reaches every toolbar.
    public var pins: (() -> [String])? { didSet { rebind() } }
    private var batching = false
    private var batchedChange = false
    /// Sources set with no render (`batchSources(rendering: false)`): the next `bind` observes them, never skips.
    private var sourcesPending = false
    /// Renders so far (tests: a tab switch renders the toolbar once).
    private(set) var renders = 0

    /// Sets several sources (`shortcutHint`, `downloads`, `media`, `pins`) with one re-observation and render, or
    /// none when `rendering` is false (a `bind` follows and renders them).
    func batchSources(rendering: Bool = true, _ set: () -> Void) {
        batching = true
        set()
        batching = false
        if batchedChange {
            batchedChange = false
            if rendering { rebind() } else { sourcesPending = true }
        }
    }
    /// The media hub's cards, kept between opens.
    public let mediaRows = BrowserMediaRows()
    /// Design mode and color scheme of the bound tab.
    public private(set) var modes = BrowserPageModes()
    /// 0 shows every button; 1 hides unpinned design mode and DevTools; 2 also unpinned
    /// media, zoom, Favorites, Downloads, profile and theme (`BrowserToolbarButton.collapseLevel`);
    /// 3 the pinned ones too (`BrowserToolbarButton.pinnedCollapseLevel`). More lists the hidden ones.
    public private(set) var collapse = 0

    /// The buttons a person pinned (`browser.toolbarButtons`, set by the App);
    /// the others are rows of the More menu.
    public var pinned: Set<BrowserToolbarButton> = [] {
        didSet {
            guard pinned != oldValue else { return }
            relayoutChrome()
        }
    }

    /// True when the hosting `BrowserChromeView` renders zoom as the Helium-style `140%` pill inside
    /// `AddressBarView`, suppressing the duplicate outer magnifier toolbar button.
    public var hidesZoomButton = false {
        didSet {
            guard hidesZoomButton != oldValue else { return }
            relayoutChrome()
        }
    }

    /// The omnibar zoom pill view to anchor the Zoom popover under when `hidesZoomButton` is true.
    weak var zoomPopoverAnchor: NSView?

    /// The buttons not in the toolbar now: unpinned with nothing to show, collapsed, or never a
    /// toolbar button (the theme). The More menu offers their actions.
    public var menuButtons: [BrowserToolbarButton] {
        BrowserToolbarButton.allCases.filter { $0 != .overflow && !$0.isShown(at: collapse, facts, pinned: pinned) }
    }

    /// The buttons made so far: each is made the first time it shows (a new pane shows More
    /// alone by default; making all nine was a fifth of Shift-Cmd-L's key turn, #32909).
    private var buttons: [BrowserToolbarButton: ChromeIconButton] = [:]
    private var states: [BrowserToolbarButton: BrowserToolbarButtonState] = [:]
    private(set) weak var tab: (any BrowserTab)?
    private var observation: ObservationLoop?
    private var pageURL: URL?
    /// The last facts rendered: zoom and Downloads show only on some.
    private var facts = BrowserToolbarFacts(engine: .webkit, hostsDevTools: false)
    /// The glass menu open under a toolbar button (``presentGlass(_:from:)``), e.g. More or Profile.
    var openGlassMenu: GlassMenu?
    /// Which toolbar button opened ``openGlassMenu`` (a second press toggles it closed; another button switches).
    var openGlassButton: BrowserToolbarButton?
    /// The Zoom popover's Reset Zoom for All Sites row, an action of the toolbar's own registry: `makeMenuItem` builds
    /// the row and the registry runs it, with no selector of its own (check-menu-actions.py). Not the app's registry:
    /// there it would join the palette as a bare row. Its row's target holds it weakly; the toolbar keeps it.
    lazy var zoomMenuActions: ActionRegistry = {
        let registry = ActionRegistry()
        registry.register(Action(id: BrowserToolbarButtonsView.resetAllSitesZoomActionID, title: Strings.toolbarZoomResetAllSites) { [weak self] in
            self?.tab?.siteZoomLevels?.resetAll()
        })
        return registry
    }()
    static let resetAllSitesZoomActionID = ActionID(rawValue: "browser.zoom.resetAllSites")
    /// Shows a glass menu under its anchor, trailing edges lined up; false when it cannot show.
    /// Tests replace it: a real one needs a window on a screen.
    var showGlassMenu: (GlassMenu, NSView) -> Bool = { menu, anchor in menu.show(from: anchor, trailing: true) }

    public init() {
        super.init(frame: .zero)
        orientation = .horizontal
        translatesAutoresizingMaskIntoConstraints = false
        setHuggingPriority(.required, for: .horizontal)
        render()
        applyVisibility()
    }

    /// `button`'s view, made and put in its place in the row (the catalog's order) on first use.
    private func makeButton(_ button: BrowserToolbarButton) -> ChromeIconButton {
        if let view = buttons[button] { return view }
        let view = ChromeIconButton(icon: .placeholder, label: "", action: #selector(pressed(_:)), target: self, toolbar: true)
        view.setAccessibilityIdentifier(button.identifier)
        view.rightClickPresses = button.opensMenu
        view.opensOnPress = button.followsPress
        // One ⋮ in the pane: More draws the tab bar's glyph at Chrome's 20 pt box / 12 pt ink size (Lawrence msg 19627).
        if button == .overflow { view.iconSide = { OverflowButton.paneGlyphSize } }
        let order = BrowserToolbarButton.allCases
        view.tag = order.firstIndex(of: button) ?? 0
        buttons[button] = view
        insertArrangedSubview(view, at: order.prefix(view.tag).filter { buttons[$0] != nil }.count)
        if let state = states[button] { apply(state, to: view) }
        if button == .profile {
            view.onDensityChange = { [weak self] in self?.applyProfileBadge() }
            applyProfileBadge()
        }
        return view
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Shows `tab`'s states. A new page (another tab, or the chrome's tab
    /// swapped) gets the chosen color scheme and starts with design mode off.
    func bind(_ tab: any BrowserTab, modes tabModes: BrowserPageModes? = nil) {
        // The page's attach binds the tab a tab switch bound already (with its modes): it already observes it.
        if tab === self.tab, tabModes == nil || tabModes === modes, observation != nil, !sourcesPending { return }
        if let tabModes, tabModes !== modes {
            // Another tab of the pane: its own modes, as it left them, and the document they were for.
            modes.pageURL = pageURL
            modes = tabModes
            self.tab = tab
            pageURL = tabModes.pageURL ?? tab.state.url
        } else if self.tab !== tab {
            self.tab = tab
            pageURL = tab.state.url
            modes.designMode = false
            if modes.colorScheme != .system { (tab as? any BrowserColorSchemeApplying)?.applyColorScheme(modes.colorScheme) }
        }
        observe()
    }

    private func observe() {
        sourcesPending = false
        observation?.cancel()
        observation = ObservationLoop { [weak self] in self?.render() }
    }

    /// An App closure changed after `bind`: observe again so its reads count.
    private func rebind() {
        guard !batching else { return batchedChange = true }
        guard tab != nil else { return render() }
        observe()
    }

    /// Reads the states again, WebKit's inspector visibility included
    /// (`WebKitInspectorWatch` misses an inspector hidden without a view or
    /// window change): on a press, a menu, and when the toolbar is shown.
    public func refresh() {
        (tab as? WebKitTab)?.inspectorWatch.refresh()
        render()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { refresh() } else { onDetach?() }
    }

    /// The toolbar left the screen (its pane parked it, the tab closed or
    /// moved): a popup open under one of its buttons closes. Set by the popup.
    public var onDetach: (() -> Void)?

    public override func viewDidHide() {
        super.viewDidHide()
        onDetach?()
    }

    /// Shown again after its pane parked it (another tab showed).
    public override func viewDidUnhide() {
        super.viewDidUnhide()
        if window != nil { refresh() }
    }

    /// Shows `menu` at a point of a view and returns when it closes (`NSMenu.popUp`). Tests
    /// replace it: a real menu runs its own tracking loop.
    var popUpMenu: (NSMenu, NSPoint, NSView) -> Void = { menu, point, view in
        menu.popUp(positioning: nil, at: point, in: view)
    }

    /// The button's view, the anchor for its menu.
    public func button(_ button: BrowserToolbarButton) -> NSView? { buttons[button] }

    /// Whether `button` has anything to show, pinned or not, collapsed or
    /// not (the media hub only while a tab has media).
    public func hasContent(_ button: BrowserToolbarButton) -> Bool { button.hasContent(facts) }

    /// What `button` shows now (tests, `debug.extensions.toolbar`).
    public func state(_ button: BrowserToolbarButton) -> BrowserToolbarButtonState? { states[button] }

    /// Pops `menu` up under `button` (under More when the button is
    /// collapsed, at the top of the view when the toolbar is hidden) on the
    /// next run-loop turn, so a CLI or palette caller returns first. `themed` opens it in the
    /// toolbar's light or dark look (`NSMenu.themeRows(in:)`; the downloads and device menus), a
    /// standard macOS menu.
    public func present(_ menu: NSMenu, from button: BrowserToolbarButton, themed: Bool = false) {
        refresh()
        if themed { menu.themeRows(in: themeScope.fullStrength) }
        MainRunLoopBlock.perform { [weak self] in
            guard let self, let anchor = self.anchor(for: button) else { return }
            // Pressed while the menu is open, normal again when it closes (Chrome).
            let pressed = anchor as? ChromeIconButton
            pressed?.isMenuOpen = true
            self.popUpMenu(menu, CmuxPopoverAnchor.menuPoint(for: menu, in: anchor, gap: PopupPlacement.defaultGap), anchor)
            pressed?.isMenuOpen = false
        }
    }

    /// The view a popup of `button` opens under: the button, More when it is
    /// collapsed, the toolbar's view when the toolbar is hidden.
    public func popupAnchor(for button: BrowserToolbarButton) -> NSView? { anchor(for: button) }

    /// Draws `anchor` (a toolbar button) pressed while its popup is open, as its menu does (Chrome).
    public func setPopupOpen(_ open: Bool, anchor: NSView) { (anchor as? ChromeIconButton)?.isMenuOpen = open }

    func anchor(for button: BrowserToolbarButton) -> NSView? {
        if button == .zoom, hidesZoomButton, let pill = zoomPopoverAnchor, !pill.isHiddenOrHasHiddenAncestor, pill.window != nil {
            return pill
        }
        let shown = [button, .overflow].compactMap { buttons[$0] }.first { !$0.isHiddenOrHasHiddenAncestor && $0.window != nil }
        return shown ?? superview
    }

    private func isButtonShown(_ button: BrowserToolbarButton, at level: Int, _ facts: BrowserToolbarFacts) -> Bool {
        if button == .zoom, hidesZoomButton { return false }
        return button.isShown(at: level, facts, pinned: pinned)
    }

    /// Hides the buttons of collapse `level` and below (BrowserChromeView).
    func setCollapse(_ level: Int) {
        guard level != collapse else { return }
        collapse = level
        applyVisibility()
    }

    private func applyVisibility() {
        for button in BrowserToolbarButton.allCases {
            let shown = isButtonShown(button, at: collapse, facts)
            if shown { makeButton(button).isHidden = false } else { buttons[button]?.isHidden = true }
        }
    }

    /// Width of the buttons shown at collapse `level`, `button` square and `spacing` apart (the chrome's toolbar
    /// metrics, on the window's pixels).
    func width(collapse level: Int, button: CGFloat, spacing: CGFloat) -> CGFloat {
        let count = BrowserToolbarButton.allCases.filter { isButtonShown($0, at: level, facts) }.count
        return CGFloat(count) * button + CGFloat(max(0, count - 1)) * spacing
    }

    @objc private func pressed(_ sender: NSButton) {
        guard BrowserToolbarButton.allCases.indices.contains(sender.tag) else { return }
        refresh()
        onPress?(BrowserToolbarButton.allCases[sender.tag])
    }

    private func render() {
        renders += 1
        if let pins {
            let next = Set(pins().compactMap(BrowserToolbarButton.init(rawValue:)))
            if next != pinned { pinned = next }
        }
        let facts = currentFacts()
        onFacts?(facts)
        // Which buttons take room at all, whatever the collapse level:
        // leaving 100 % at level 2 may let level 0 fit again.
        let shown = { (facts: BrowserToolbarFacts) in BrowserToolbarButton.allCases.filter { self.isButtonShown($0, at: 0, facts) } }
        let relayout = shown(facts) != shown(self.facts)
        let zoomed = facts.zoom != self.facts.zoom
        self.facts = facts
        if zoomed { openGlassMenu?.refreshControls() }
        if relayout { relayoutChrome() }
        for button in BrowserToolbarButton.allCases {
            let state = BrowserToolbarPolicy.state(button, facts, shortcut: shortcutHint?(button))
            // Most tab state events (title, progress, address) change no
            // button: leave those buttons untouched.
            guard states[button] != state else { continue }
            states[button] = state
            if let view = buttons[button] { apply(state, to: view) }
        }
    }

    private func apply(_ state: BrowserToolbarButtonState, to view: ChromeIconButton) {
        view.showsToolTip = state.showsToolTip
        view.setIcon(state.icon, label: state.label)
        view.isEnabled = state.isEnabled
        view.isOn = state.isActive
        view.progress = state.progress
    }

    /// The zoom or Downloads button appeared or went, or the pins changed: the
    /// chrome collapses the toolbar again for the new width
    /// (`BrowserChromeView.applyToolbarLayout`).
    private func relayoutChrome() {
        applyVisibility()
        var view = superview
        while let current = view, !(current is BrowserChromeView) { view = current.superview }
        view?.needsLayout = true
    }

    private func currentFacts() -> BrowserToolbarFacts {
        let downloads = downloads?() ?? BrowserToolbarDownloads()
        let media = media?() ?? BrowserToolbarMedia()
        guard let tab else {
            return BrowserToolbarFacts(engine: .webkit, hostsDevTools: false, profileName: profileName, downloads: downloads, media: media)
        }
        let url = tab.state.url
        if url != pageURL {
            pageURL = url
            if modes.designMode { modes.designMode = false }
        }
        let hosting = tab as? any BrowserDevToolsHosting
        let webKit = tab as? WebKitTab
        return BrowserToolbarFacts(
            engine: tab.engineKind, hostsDevTools: hosting != nil || webKit != nil,
            devToolsOpen: hosting?.devTools.isOpen ?? webKit?.isInspectorVisible ?? false,
            designMode: modes.designMode, colorScheme: modes.colorScheme, profileName: profileName, zoom: tab.state.zoom,
            downloads: downloads, media: media
        )
    }

    /// The More menu's Show in Toolbar item (the last row of its Tools), with its pin icon: one checked row per pinnable
    /// button (`pinned`); choosing one calls `toggle`. Rows are disabled
    /// when `enabled` is false (a managed list).
    public func showInToolbarItem(enabled: Bool, toggle: @escaping (BrowserToolbarButton) -> Void) -> NSMenuItem {
        Self.showInToolbarItem(pinned: pinned.map(\.rawValue), enabled: enabled,
                               omitting: hidesZoomButton ? [.zoom] : [], toggle: toggle)
    }

    /// Static variant for toolbars without a `BrowserToolbarButtonsView` instance (e.g. New Tab omnibar).
    public static func showInToolbarItem(pinned: [String], enabled: Bool,
                                         omitting: Set<BrowserToolbarButton> = [],
                                         toggle: @escaping (BrowserToolbarButton) -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: BrowserToolbarButton.showInToolbarTitle, action: nil, keyEquivalent: "")
        // Every other More row has its icon; without one this row starts its text an empty icon slot in (Leo 2026-11-22).
        item.image = NSImage.menuSymbol("pin")
        let submenu = NSMenu(title: BrowserToolbarButton.showInToolbarTitle)
        submenu.autoenablesItems = false
        for button in BrowserToolbarButton.pinnable where !omitting.contains(button) {
            let trampoline = MenuTrampoline()
            trampoline.action = { toggle(button) }
            let row = NSMenuItem(title: button.pinTitle, action: #selector(MenuTrampoline.fire), keyEquivalent: "")
            row.target = trampoline
            row.representedObject = trampoline // the item keeps its target alive
            row.state = pinned.contains(button.rawValue) ? .on : .off
            row.isEnabled = enabled
            submenu.addItem(row)
        }
        item.submenu = submenu
        return item
    }
}
