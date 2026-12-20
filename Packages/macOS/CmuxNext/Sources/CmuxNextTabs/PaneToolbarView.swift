public import AppKit
import CmuxNextCompat
public import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextIcons

/// A pinned action's button (`tabs.toolbarButtons`): its symbol, its title and key in the tooltip.
public struct PaneToolbarItem: Equatable, Sendable {
    /// The catalog action it runs.
    public let id: String
    public let title: String
    public let symbol: String
    public let shortcut: String?
    /// On: the zoom button of a zoomed pane.
    public var lit = false
    public var alwaysVisible = false

    public init(id: String, title: String, symbol: String, shortcut: String?, lit: Bool = false, alwaysVisible: Bool = false) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.shortcut = shortcut
        self.lit = lit
        self.alwaysVisible = alwaysVisible
    }
}

/// The pane's controls at the tab bar's trailing end (``PaneToolbar``; Leo 2026-10-12, Lawrence
/// 2026-10-12): the actions the person pinned as buttons (`tabs.toolbarButtons`, none by default), a page's own
/// tools in the row, and a zoomed pane's Exit Zoom. The bar has no "…" pane actions menu (user 2026-11-23,
/// https://github.com/manaflow-ai/cmux/issues/53356: "this menu and the three dots ant the end, no more"): what it
/// listed stays on its keys, the strip's +, the tab's right-click and the command palette. Controls always show by default
/// (user 2026-11-15). In Minimal Mode they hide at rest
/// (`tabs.restingControlOpacity`, 0 by default; Lawrence 2026-10-20) while the tabs leave room, show
/// muted at rest once the tabs fill the bar (`tabs.crowdedControls`; Leo 2026-10-20), and fade in while
/// the pointer is over the tab bar or these controls (`HoverReveal`, like the strip's plus) and while
/// one has keyboard focus or a tool's menu is open. Their width is kept while they are faded, so no tab moves when they
/// appear. A zoomed pane shows its Exit Zoom button (``zoomButton``) in the trailing slot, at rest.
public final class PaneToolbarView: NSView {
    /// A non-interactive host glass surface behind a native row control. Native controls remain the
    /// hit target while the experiment borrows the App's shared chrome material.
    @MainActor private final class NativeGlassSurfaceView: NSView {
        let surface = Glass.makeHostSurface(level: .chrome)

        override init(frame: NSRect) {
            super.init(frame: frame)
            addSubview(surface)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func layout() {
            super.layout()
            surface.frame = bounds
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    /// Runs a pinned button's action (its catalog id).
    public var onPerform: ((String) -> Void)?
    public var onNativeTool: ((String, String?) -> Void)?
    /// Owner-checked URL selection, paired with the tab-row event publication.
    public var onNativeToolURL: ((String, String?, URL) -> Void)?
    public var onNativeToolPopup: ((String, NSRect, [String]) -> Bool)?, onNativeToolPopupClose: ((String) -> Void)? // +PagePopup
    var pagePopup: (id: String, hold: HoverReveal.Hold?)?
    /// Opens a validated native menu URL. Injectable for tests; production uses AppKit's workspace.
    public var openURL: (URL) -> Void = { NSWorkspace.shared.openInBackground($0) }
    /// The pane's tab bar, a sibling: hovering its frame reveals the controls too, and once its tabs
    /// fill it (``TabStripView/isCrowded``) the controls show at rest (`tabs.crowdedControls`).
    public weak var strip: TabStripView? {
        didSet {
            strip?.onCrowdedChange = { [weak self] _ in self?.applyRest() }
            strip?.onMovedInWindow = { [weak self] in self?.updateTopRowAlignment() }
            applyRest()
        }
    }

    /// The pane is zoomed: ``zoomButton`` shows in the trailing slot.
    public private(set) var zoomed = false
    public var isPaneFocused = true { didSet { if isPaneFocused != oldValue { applyTint() } } } // toggled native tools light only in focused pane
    public private(set) var items: [PaneToolbarItem] = []
    /// Buttons' room the bar keeps even while fewer show (``show(_:zoomed:reserving:nativeItems:)``).
    public private(set) var reservedCount = 0
    public private(set) var buttons: [TitlebarBandButton] = []
    public private(set) var nativeItems: [PaneTabRowTool] = []
    public private(set) var nativeButtons: [TitlebarBandButton] = []
    private var nativeGlass = false
    private var nativeGlassSurfaces: [NativeGlassSurfaceView] = []
    private var fadingOutNativeViews: [NSView] = []
    /// Each tab's room at the row's trailing end, so its pane's strip ends in one place whichever tab is selected.
    public private(set) var trailingSlots = PaneTrailingSlots()
#if DEBUG
    /// Test-only presenter hook. The production wrapper (the button's onMenuOpenChange HoverReveal hold) remains
    /// installed; this replaces only the blocking AppKit popup at its center.
    var nativeMenuPresenterOverride: (@MainActor (NSMenu, TitlebarBandButton) -> Void)?
    var nativeMenuPresentationObserver: ((NSMenu) -> Void)?
#endif
    /// A zoomed pane's indicator, in the trailing slot: its click restores the layout through the
    /// strip's ``TabStripIntent/toggleZoom(_:)``, the tab double-click's and Cmd-Shift-Return's one path.
    public let zoomButton = TitlebarBandButton(symbol: PaneZoomIndicatorView.symbol)
    /// The tab bar's tracking area (``refreshCorner()``) reports the pointer.
    public private(set) lazy var reveal = HoverReveal(region: self, tracksPointer: false)
    private var corner: NSTrackingArea?
    /// The layout screen whose one tracking area tells the corner the pointer (``PanePointerRegion``); nil: its own area.
    private weak var cornerArea: (any PanePointerArea)?
    private var restObservation: Task<Void, Never>?
    private weak var cornerHost: NSView?

    override public init(frame: NSRect) {
        super.init(frame: frame)
        zoomButton.roundsAsTabBarControl = true
        zoomButton.target = self
        zoomButton.action = #selector(exitZoom)
        zoomButton.longPressOpensMenu = false
        zoomButton.refusesFirstResponder = true
        zoomButton.setAccessibilityLabel(Strings.exitZoom)
        zoomButton.setAccessibilityIdentifier("cmux.pane.exitZoom")
        zoomButton.themedToolTip = Strings.exitZoom
        zoomButton.state = .on
        zoomButton.isHidden = true
        addSubview(zoomButton)
        // The grouped and glass styles' pill, under every button (`appearance.toolbarButtonStyle`).
        addSubview(groupPill, positioned: .below, relativeTo: nil)
        _ = reveal.add(groupPill)
        // Hidden at rest by default (Lawrence 2026-10-20; Leo's muted look is a value above 0); a Debug
        // Settings change applies at once. task-owner: this view (cancelled in deinit); event-driven.
        applyRest()
        restObservation = Task { [weak self] in
            for await _ in ObservationStream({
                (TabTunables.restingControlOpacity.value, TabTunables.crowdedControls.value, TabTunables.crowdedControlOpacity.value,
                 DesignSettings.shared.sidebarSections.hidesControlsUntilHover, DesignSettings.shared.toolbarButtonStyle)
            }) { self?.applyRest() }
        }
    }

    /// Hidden at rest while the tabs leave room; muted once they fill the bar (Leo 2026-10-20: no
    /// reservation of hidden icons, and no push or overlay that takes the rightmost tabs away).
    private func applyRest() {
        applyButtonStyle()
        reveal.restAlpha = TabTunables.restingControlAlpha(crowded: strip?.isCrowded ?? false, minimal: DesignSettings.shared.sidebarSections.hidesControlsUntilHover)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // cx-t7hu: not an isolated deinit; its runtime hop traps when released inside an action's task-local scope.
    nonisolated deinit {
        guard Thread.isMainThread else { return } // main-proof: returns off the main thread
        MainActor.assumeIsolated { restObservation?.cancel() }
    }

    override public var isFlipped: Bool { true }
    override public var mouseDownCanMoveWindow: Bool { false }

    /// The pinned buttons, the page's own tools and whether the pane is zoomed (its Exit Zoom shows without hover).
    ///
    /// - Parameter reserving: slots to keep even while fewer show: the most any tab of the pane shows, so the
    ///   strip's width (and every tab's) does not follow the selected tab.
    /// - Parameter zoomed: the pane is zoomed: ``zoomButton`` shows in the trailing slot.
    public func show(_ items: [PaneToolbarItem] = [], zoomed: Bool = false, reserving: Int = 0,
                     nativeItems: [PaneTabRowTool] = []) {
        let glassChanged = nativeItems.contains(where: \.glass) != self.nativeGlass
        guard items != self.items || zoomed != self.zoomed || reserving != reservedCount
            || nativeItems != self.nativeItems || glassChanged else { return }
        reservedCount = reserving
        self.nativeGlass = nativeItems.contains(where: \.glass)
        if items != self.items { setButtons(items) }
        if nativeItems != self.nativeItems || glassChanged { setNativeButtons(nativeItems) }
        applyButtonStyle()
        self.zoomed = zoomed
        zoomButton.isHidden = !zoomed
        applyTint()
        reveal.isEnabled = !zoomed
        invalidateIntrinsicContentSize()
        needsLayout = true
        superview?.needsLayout = true // the strip gives up this width (PaneContentView+Toolbar)
        refreshCorner()
    }

    private func setButtons(_ items: [PaneToolbarItem]) {
        self.items = items
        buttons.forEach { reveal.remove($0); $0.removeFromSuperview() }
        buttons = items.enumerated().map { index, item in
            let button = TitlebarBandButton(symbol: item.symbol)
            button.roundsAsTabBarControl = true
            button.tag = index
            button.target = self
            button.action = #selector(press(_:))
            button.longPressOpensMenu = false
            button.setAccessibilityLabel(item.title)
            button.setAccessibilityIdentifier("cmux.pane.toolbar.\(item.id)")
            button.themedToolTip = item.title
            button.themedToolTipShortcut = item.shortcut
            button.state = item.lit ? .on : .off
            addSubview(button)
            if !item.alwaysVisible { reveal.add(button) }
            return button
        }
    }

    /// A cmux pack icon name the web side sends where no SF Symbol fits (the Session Info toggle's
    /// two-row `view.list.short`, Leo 2026-11-04: "make our session info button 2 rows too"); nil
    /// leaves an SF Symbol name to TitlebarBandButton, so the other tools keep their symbols.
    private static func packGlyph(_ name: String, _ side: CGFloat) -> NSImage? {
        guard NSImage(systemSymbolName: name, accessibilityDescription: nil) == nil else { return nil }
        let icon = IconName(name)
        return IconPack.bundled.drawing(for: icon) == nil ? nil : NSImage.icon(icon, size: side)
    }

    private func clearFadingOutNativeViews() {
        guard !fadingOutNativeViews.isEmpty else { return }
        fadingOutNativeViews.forEach { $0.removeFromSuperview() }
        fadingOutNativeViews = []
    }

    private func canReuseNativeButtons(for items: [PaneTabRowTool]) -> Bool {
        guard items.count == nativeButtons.count, items.count == nativeItems.count else { return false }
        for (old, new) in zip(nativeItems, items) {
            if old.id != new.id || old.symbol != new.symbol || old.text != new.text || old.glass != new.glass {
                return false
            }
        }
        return true
    }

    private func configureNativeButton(_ button: TitlebarBandButton, index: Int, item: PaneTabRowTool) {
        button.tag = index
        button.setAccessibilityLabel(item.label)
        button.setAccessibilityIdentifier("cmux.pane.native-toolbar.\(item.id)")
        button.themedToolTip = item.label
        button.state = item.toggled ? .on : .off
        button.isEnabled = item.enabled
        button.badge = item.badge
        button.target = self
        button.action = #selector(pressNative(_:))
        if item.menu.isEmpty {
            button.pressMenu = nil
        } else {
            button.pressMenu = { [weak self, weak button] in self?.pressMenu(item, button) }
#if DEBUG
            let present = button.presentMenu
            button.presentMenu = { [weak self] menu, source in
                self?.nativeMenuPresentationObserver?(menu)
                if let override = self?.nativeMenuPresenterOverride {
                    override(menu, source)
                } else {
                    present(menu, source)
                }
            }
#endif
        }
        if !item.contextMenu.isEmpty {
            button.menuProvider = { [weak self] in self?.contextMenu(for: item) }
        } else {
            button.menuProvider = nil
        }
        if !item.menu.isEmpty || !item.contextMenu.isEmpty {
            var menuHold: HoverReveal.Hold?
            button.onMenuOpenChange = { [weak self] open in
                guard let self else { return }
                if open {
                    menuHold = self.reveal.hold()
                } else {
                    menuHold?.release()
                    menuHold = nil
                }
            }
        } else {
            button.onMenuOpenChange = nil
        }
    }

    private var shouldAnimateNativeTransition: Bool {
        guard window != nil else { return false }
        let policy = Motion.tabs.policy(in: window)
        return policy.animationsEnabled && !policy.reduceMotion
    }

    private func setNativeButtons(_ items: [PaneTabRowTool]) {
        prunePagePopup(for: items)
        clearFadingOutNativeViews()
        // Fast path when switching between two GUI chats with the same tool slots: update buttons
        // in-place with zero subview churn and zero flicker.
        if canReuseNativeButtons(for: items) {
            nativeItems = items
            for (index, item) in items.enumerated() {
                configureNativeButton(nativeButtons[index], index: index, item: item)
            }
            return
        }
        let wasEmpty = nativeButtons.isEmpty
        let outgoingButtons = nativeButtons
        let outgoingGlass = nativeGlassSurfaces
        outgoingButtons.forEach { reveal.remove($0) }
        if items.isEmpty && !wasEmpty && shouldAnimateNativeTransition {
            let outgoing: [NSView] = outgoingGlass + outgoingButtons
            for view in outgoing {
                if let button = view as? NSControl { button.isEnabled = false }
                view.wantsLayer = true
            }
            fadingOutNativeViews = outgoing
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.11
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                for view in outgoing { view.animator().alphaValue = 0 }
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    for view in outgoing { view.removeFromSuperview() }
                    self?.fadingOutNativeViews.removeAll { v in outgoing.contains { $0 === v } }
                }
            })
        } else {
            outgoingButtons.forEach { $0.removeFromSuperview() }
            outgoingGlass.forEach { $0.removeFromSuperview() }
        }
        nativeGlassSurfaces = []
        // A chat's own menu ("chat-menu") is a tool like the others, last in the row.
        nativeItems = items
        nativeButtons = items.enumerated().map { index, item in
            let button = TitlebarBandButton(symbol: item.symbol, text: item.text)
            button.roundsAsTabBarControl = true
            PaneToolbarHeaderGlyph.style(button, fallback: Self.packGlyph)
            button.tag = index
            button.setAccessibilityLabel(item.label)
            button.setAccessibilityIdentifier("cmux.pane.native-toolbar.\(item.id)")
            button.themedToolTip = item.label
            button.state = item.toggled ? .on : .off
            button.isEnabled = item.enabled
            button.badge = item.badge
            if item.menu.isEmpty {
                button.target = self
                button.action = #selector(pressNative(_:))
            } else {
                button.target = self
                button.action = #selector(pressNative(_:))
                button.pressMenu = { [weak self, weak button] in self?.pressMenu(item, button) }
#if DEBUG
                let present = button.presentMenu
                button.presentMenu = { [weak self] menu, source in
                    self?.nativeMenuPresentationObserver?(menu)
                    if let override = self?.nativeMenuPresenterOverride {
                        override(menu, source)
                    } else {
                        present(menu, source)
                    }
                }
#endif
            }
            if !item.contextMenu.isEmpty {
                button.menuProvider = { [weak self] in self?.contextMenu(for: item) }
            }
            if !item.menu.isEmpty || !item.contextMenu.isEmpty {
                var menuHold: HoverReveal.Hold?
                button.onMenuOpenChange = { [weak self] open in
                    guard let self else { return }
                    if open {
                        menuHold = self.reveal.hold()
                    } else {
                        menuHold?.release()
                        menuHold = nil
                    }
                }
            }
            if nativeGlass {
                let surface = NativeGlassSurfaceView(frame: .zero)
                nativeGlassSurfaces.append(surface)
                addSubview(surface)
            }
            addSubview(button)
            reveal.add(button)
            return button
        }
        if wasEmpty && !nativeButtons.isEmpty && shouldAnimateNativeTransition {
            for view in (nativeGlassSurfaces as [NSView]) + (nativeButtons as [NSView]) {
                view.wantsLayer = true
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0.0
                fade.toValue = Float(view.alphaValue)
                fade.duration = 0.13
                fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                view.layer?.add(fade, forKey: "cmux.nativeToolsFadeIn")
            }
        }
    }

    func menu(for tool: PaneTabRowTool) -> NSMenu? {
        menu(for: tool, only: nil)
    }

    private func menu(for tool: PaneTabRowTool, only menuItemID: String?) -> NSMenu? {
        let menu = NSMenu(title: tool.label)
        let invoke = onNativeTool
        let invokeURL = onNativeToolURL
        menu.autoenablesItems = false
        let rows: [PaneTabRowMenuItem]
        if let menuItemID {
            guard let item = findMenuItem(menuItemID, in: tool.menu) else { return nil }
            rows = item.children
        } else {
            rows = tool.menu
        }
        for item in rows {
            if item.separatorBefore { menu.addItem(.separator()) }
            menu.addItem(menuItem(item, tool: tool, ancestorsEnabled: tool.enabled, invoke: invoke, invokeURL: invokeURL))
        }
        if tool.id == "chat-menu", menuItemID == nil {
            let overflow = nativeOverflowItems()
            if !overflow.isEmpty {
                if !menu.items.isEmpty { menu.insertItem(.separator(), at: 0) }
                overflow.reversed().forEach { menu.insertItem($0, at: 0) }
            }
        }
        return menu
    }

    private func findMenuItem(_ id: String, in rows: [PaneTabRowMenuItem]) -> PaneTabRowMenuItem? {
        for row in rows {
            if row.id == id { return row }
            if let found = findMenuItem(id, in: row.children) { return found }
        }
        return nil
    }

    private func isNativeToolActive(_ tool: PaneTabRowTool) -> Bool { nativeItems.contains(tool) }

    /// Opens a page-supplied native menu from its button, optionally focused on a row's children for palette expansion.
    public func presentNativeMenu(toolID: String, menuItemID: String? = nil) {
        layoutSubtreeIfNeeded()
        guard let index = nativeItems.firstIndex(where: { $0.id == toolID }), nativeButtons.indices.contains(index),
              !nativeButtons[index].isHidden, let menu = menu(for: nativeItems[index], only: menuItemID), !menu.items.isEmpty else { return }
        nativeButtons[index].presentMenu(menu, nativeButtons[index])
    }

    private func contextMenu(for tool: PaneTabRowTool) -> NSMenu? {
        guard !tool.contextMenu.isEmpty else { return nil }
        let menu = NSMenu(title: tool.label)
        menu.autoenablesItems = false
        for item in tool.contextMenu {
            if item.separatorBefore { menu.addItem(.separator()) }
            menu.addItem(menuItem(item, tool: tool, ancestorsEnabled: tool.enabled, invoke: onNativeTool, invokeURL: onNativeToolURL))
        }
        return menu
    }

    /// Native tools remain reachable from the chat's own menu when a narrow pane cannot fit every
    /// supplied button: only those whose button is hidden, so a tool that shows is not listed twice.
    /// The same invoker path keeps the page event identical to a direct press.
    public func nativeOverflowItems() -> [NSMenuItem] {
        let invoke = onNativeTool
        let invokeURL = onNativeToolURL
        return foldedNativeTools().map { tool in
            let row = NSMenuItem(title: tool.text ?? tool.label, action: nil, keyEquivalent: "")
            row.image = Self.menuGlyph(tool.symbol)
            row.isEnabled = tool.enabled
            row.state = tool.toggled ? .on : .off
            let invoker = NativeMenuInvoker(enabled: { [weak self] in
                tool.enabled && self?.nativeItems.contains(tool) == true
            }) {
                guard tool.menu.isEmpty else { return }
                invoke?(tool.id, nil)
            }
            row.action = #selector(NativeMenuInvoker.run)
            row.target = invoker
            row.representedObject = invoker
            if !tool.menu.isEmpty {
                let submenu = NSMenu(title: tool.label)
                submenu.autoenablesItems = false
                for item in tool.menu {
                    if item.separatorBefore { submenu.addItem(.separator()) }
                    submenu.addItem(menuItem(item, tool: tool, ancestorsEnabled: tool.enabled, invoke: invoke, invokeURL: invokeURL))
                }
                row.submenu = submenu
            }
            return row
        }
    }

    private func menuItem(_ item: PaneTabRowMenuItem, tool: PaneTabRowTool, ancestorsEnabled: Bool,
                          invoke: ((String, String?) -> Void)?, invokeURL: ((String, String?, URL) -> Void)?) -> NSMenuItem {
        let row = NSMenuItem(title: item.label, action: #selector(NativeMenuInvoker.run), keyEquivalent: "")
        let enabled = ancestorsEnabled && item.enabled
        row.isEnabled = enabled
        if let checked = item.checked { row.state = checked ? .on : .off }
        let invoker = NativeMenuInvoker(enabled: { [weak self] in
            enabled && self?.isNativeToolActive(tool) == true
        }) {
            guard item.children.isEmpty else { return }
            if let rawURL = item.url, let url = URL(string: rawURL) {
                invokeURL?(tool.id, item.id, url)
            } else {
                invoke?(tool.id, item.id)
            }
        }
        row.target = invoker
        row.representedObject = invoker
        if !item.children.isEmpty {
            let submenu = NSMenu(title: item.label)
            submenu.autoenablesItems = false
            for child in item.children {
                if child.separatorBefore { submenu.addItem(.separator()) }
                submenu.addItem(self.menuItem(child, tool: tool, ancestorsEnabled: enabled, invoke: invoke, invokeURL: invokeURL))
            }
            row.submenu = submenu
        }
        return row
    }

    /// Nothing to offer: no width, so the strip keeps the whole bar.
    override public var intrinsicContentSize: NSSize {
        let allButtons = buttons + nativeButtons
        let count = max(shownCount, reservedCount)
        guard count > 0 else { return NSSize(width: 0, height: NSView.noIntrinsicMetric) }
        let buttonWidth = allButtons.reduce(CGFloat.zero) { $0 + $1.preferredWidth }
        let reservedWidth = CGFloat(max(0, count - allButtons.count)) * Metrics.tabBarControlSide // the zoom button, pins another tab shows
        let gaps = CGFloat(max(count - 1, 0)) * Self.toolGap
        return NSSize(width: buttonWidth + reservedWidth + gaps + Self.trailingGap, height: NSView.noIntrinsicMetric)
    }

    private var shownCount: Int { buttons.count + nativeButtons.count + (zoomed ? 1 : 0) }

    /// The bar's width beside a page whose own tools share the tab row (a chat's header): what it shows now and the
    /// trailing gap, never room kept for a hidden pin (``reservedCount``). That room is the selected tab's to keep the
    /// strip still; beside a chat it is an empty slot after the chat's own tools (Leo 2026-11-07: "there's sometimes
    /// this, like, ghost area where it thinks there's, like, a fifth icon"). With nothing shown the chat's last tool
    /// sits on the pane's trailing control column in every pane.
    public var tabRowWidth: CGFloat {
        let allButtons = buttons + nativeButtons
        let buttonWidth = allButtons.reduce(CGFloat.zero) { $0 + $1.preferredWidth }
        let gaps = CGFloat(max(shownCount - 1, 0)) * Self.toolGap
        return buttonWidth + (zoomed ? 1 : 0) * Metrics.tabBarControlSide + gaps + Self.trailingGap
    }

    /// The bar's width in a pane `width` wide, which gives it at most half: `sharing`, beside a chat's tools in the row
    /// (``tabRowWidth(fitting:)``, only the buttons that still show), else what the strip keeps for it (``fittedWidth(cap:)``).
    public func paneWidth(in width: CGFloat, sharing: Bool) -> CGFloat {
        sharing ? tabRowWidth(fitting: cap(in: width)) : fittedWidth(cap: width / 2)
    }

    /// The bar's width beside its tab alone in a pane that gives it at most `cap`: its intrinsic width (with the room kept
    /// for pins another tab shows) while that fits, else only what ``layout()`` still shows at the cap
    /// (``tabRowWidth(fitting:)``). The capped intrinsic width kept the room of the buttons that fold at the cap (the
    /// + menu's creation buttons, a button with no whole slot) empty beside the tabs, which then shrank to fit the rest
    /// (Leo 2026-11-24: "why half of the space taken up by blank!?").
    public func fittedWidth(cap: CGFloat) -> CGFloat {
        let intrinsic = intrinsicContentSize.width
        return intrinsic <= cap ? intrinsic : min(max(0, cap), tabRowWidth(fitting: cap))
    }

    /// The bar's width beside a parked chat in a pane `width` wide (#37548): its width the last time a chat of the pane
    /// was selected, else the trailing gap alone (beside a chat the bar shows no pin), never the bar as it is
    /// beside the terminal selected now.
    public func paneWidthBesideChat(in width: CGFloat) -> CGFloat { min(trailingSlots.parkedChatToolbar ?? Self.trailingGap, width / 2) }

    /// Points the strip of a pane `width` wide gives up at the row's trailing end (``PaneTrailingSlots``): what the
    /// selected tab of `model` takes now (`tools`: this bar and its page's tools in the row), or more where another of its
    /// tabs takes more. `recording`: the selected tab's own content shows (no outgoing page a paint hold keeps, no key
    /// resize's hold), so its need is kept: this bar as it is now, and `sharer`'s tools.
    public func stripSlot(_ tools: CGFloat, in width: CGFloat, of model: TabStripModel, recording: Bool, sharer: PaneTabRowSharing?) -> CGFloat {
        if recording, let selected = model.selectedID {
            trailingSlots.record(.init(intrinsic: fittedWidth(cap: width / 2), shared: sharer == nil ? nil : tabRowWidth,
                                       tools: sharer?.tabRowToolsNeed), for: selected, live: model.tabs)
        }
        return max(tools, trailingSlots.reserve(in: width, besides: model.selectedID))
    }

    /// ``tabRowWidth`` in a pane that gives the bar at most `limit` points: what ``layout()`` draws at that width, by
    /// the same ``foldPlan(room:)``. A narrow pane folds buttons into the chat's "..." in ``foldOrder`` (pins stay in the
    /// tab bar's right-click), and the one at the edge narrows by the rest, so the bar follows a divider point by point. A
    /// bar as wide as the cap kept the room of folded buttons empty in the row beside the chat's tools (#37548, Leo
    /// 2026-11-07: "there's sometimes this, like, ghost area where it thinks there's, like, a fifth icon or something").
    public func tabRowWidth(fitting limit: CGFloat) -> CGFloat {
        let full = tabRowWidth
        guard full > limit else { return full }
        let plan = foldPlan(room: limit - Self.trailingGap)
        return max(0, min(limit, plan.drawnWidth + Self.trailingGap))
    }

    // MARK: Folding (Leo 2026-11-29; 2026-12-08)

    /// Which buttons a narrow bar folds and how far the next one narrows: ``layout()`` and ``tabRowWidth(fitting:)``
    /// read one plan, so the width the strip gives up is the width the buttons draw, in the same layout pass as the
    /// divider or pane resize (Leo 2026-12-08: "get them to resize and move faster and be more responsive when i move
    /// the dividers").
    struct FoldPlan: Equatable {
        /// Indices into ``buttons`` + ``nativeButtons`` that are folded away.
        var folded: Set<Int> = []
        /// The button at the fold's edge, narrowed by ``shrink`` points (its glyph scales and fades with it).
        var shrinking: Int?
        var shrink: CGFloat = 0
        /// The buttons' width as drawn, gaps and Exit Zoom's slot included, the trailing gap not.
        var drawnWidth: CGFloat = 0
    }

    /// A chat tool's place in the fold, by its wire id (header/nativeRowTools.ts): lower folds first, nil never.
    /// The web row's order (Leo 2026-11-29: "its browser icon then terminal icon should gradually just shrink out of
    /// view, leaving only the session info, then leaving only hte ellipsis"): the quick actions, trailing first; the
    /// Needs You and pull request chips; the panel toggle (Session Info or the summary); never the chat's "...". The
    /// person's pinned pane buttons fold last of all (pinned buttons fold into More last, #77345).
    static func foldRank(nativeID id: String) -> Int? {
        switch id {
        case "chat-menu": nil
        case "needsYou", "pullRequest": 1
        case "inspector", "summary": 2
        default: 0
        }
    }

    static let pinnedFoldRank = 3

    /// Every foldable button's index in ``buttons`` + ``nativeButtons``, the first to fold first: by rank, then the
    /// trailing one first within a rank. The + menu's creation buttons fold before anything (they stay in its menu).
    var foldOrder: [Int] {
        var ranked: [(rank: Int, index: Int)] = []
        for (index, item) in items.enumerated() {
            ranked.append((item.alwaysVisible ? -1 : Self.pinnedFoldRank, index))
        }
        for (offset, item) in nativeItems.enumerated() {
            guard let rank = Self.foldRank(nativeID: item.id) else { continue }
            ranked.append((rank, items.count + offset))
        }
        return ranked.sorted { $0.rank != $1.rank ? $0.rank < $1.rank : $0.index > $1.index }.map(\.index)
    }

    /// The plan for buttons that must fit `room` points (the bar's width less its trailing gap).
    func foldPlan(room: CGFloat) -> FoldPlan {
        Self.foldPlan(widths: (buttons + nativeButtons).map(\.preferredWidth), order: foldOrder, gap: Self.toolGap,
                      fixed: zoomed ? Metrics.tabBarControlSide + Self.toolGap : 0, room: room)
    }

    /// `widths` laid from the trailing end with `gap` between, after `fixed` points (Exit Zoom's slot): while they pass
    /// `room`, whole buttons fold in `order`, and the next one narrows by what is still over, so the row is exactly
    /// `room` wide at every width (header/headerOverflow.ts `headerFoldPlan`, the web row's same plan).
    static func foldPlan(widths: [CGFloat], order: [Int], gap: CGFloat, fixed: CGFloat, room: CGFloat) -> FoldPlan {
        let natural = fixed + widths.reduce(0, +) + CGFloat(max(0, widths.count - 1)) * gap
        var plan = FoldPlan(drawnWidth: natural)
        var over = natural - max(0, room)
        guard over > 0 else { return plan }
        for index in order {
            let step = widths[index] + gap
            if over >= step {
                plan.folded.insert(index)
                plan.drawnWidth -= step
                over -= step
                continue
            }
            // Quarter points: a sub-pixel step of a divider lays nothing out again.
            plan.shrink = (over * 4).rounded(.up) / 4
            plan.shrinking = index
            plan.drawnWidth -= plan.shrink
            return plan
        }
        return plan // nothing left to fold: layout() hides what still has no slot
    }

    /// How much of the narrowing button's glyph still shows (1: all), for its fade.
    var shrinkLeft: (index: Int, left: CGFloat)?

    /// The gap between the pane's tool buttons: a look's `appearance.metrics.toolbarButtonGap` (its header buttons'
    /// pitch less their size), else half a `space1`.
    static var toolGap: CGFloat { Metrics.lookOverride(.toolbarButtonGap) ?? Metrics.space1 / 2 }

    override public func layout() {
        super.layout()
        let side = Metrics.tabBarControlSide, gap = Self.toolGap
        // Fixed slots from the trailing end: Exit Zoom in the last while the pane is zoomed, the buttons before it in
        // order, so fewer pins leave room only at the leading end.
        let y = buttonTop
        appliedButtonTop = y
        let allButtons = buttons + nativeButtons
        let widths = allButtons.map(\.preferredWidth)
        // One plan with tabRowWidth(fitting:): the folded buttons hide (the chat's "..." offers a page's tool, the tab
        // bar's right-click and the palette a pin), the one at the edge narrows, its glyph scaling down with its frame
        // (TitlebarBandButton `scaleProportionallyDown`) and fading (applyTint), as the web row's did.
        let plan = foldPlan(room: bounds.width - Self.trailingGap)
        var cursor = bounds.width - Self.trailingGap + PaneToolbarHeaderGlyph.nudge(allButtons, folded: plan.folded, zoomed: zoomed, side: side)
        zoomButton.frame = zoomFrame(trailing: bounds.width - Self.trailingGap)
        if zoomed { cursor -= side + gap }
        shrinkLeft = nil
        for index in allButtons.indices.reversed() {
            let button = allButtons[index]
            if plan.folded.contains(index) {
                button.isHidden = true
                hideGlass(of: index)
                continue
            }
            var width = widths[index], slot = widths[index] + gap
            if plan.shrinking == index {
                width = max(0, widths[index] - plan.shrink)
                slot = max(0, slot - plan.shrink)
                shrinkLeft = (index, max(0, 1 - plan.shrink / (widths[index] + gap)))
            }
            let x = cursor - width
            // A button with no room left at all (nothing more can fold) hides instead of drawing over its neighbor.
            button.isHidden = width < 1 || x < 0
            button.frame = PaneToolbarHeaderGlyph.frame(button, x: max(0, x), y: y, width: max(1, width), row: side)
            if index >= buttons.count {
                let nativeIndex = index - buttons.count
                if nativeGlassSurfaces.indices.contains(nativeIndex) {
                    let surface = nativeGlassSurfaces[nativeIndex]
                    surface.frame = button.frame
                    surface.isHidden = button.isHidden
                }
            }
            cursor -= slot
        }
        layoutGroupPill()
        applyTint()
    }

    private func hideGlass(of index: Int) {
        let nativeIndex = index - buttons.count
        if nativeGlassSurfaces.indices.contains(nativeIndex) { nativeGlassSurfaces[nativeIndex].isHidden = true }
    }

    // MARK: The pill (`appearance.toolbarButtonStyle`)

    /// The grouped and glass styles' one pill behind the shown buttons; hidden in the other styles. It fades with the
    /// buttons (``reveal``), so a Minimal Mode bar at rest shows no empty pill.
    let groupPill = ToolbarGroupPill()

    /// The style's hover on the pane's own buttons: inside a pill they brighten their glyph only.
    private func applyButtonStyle() {
        let style = DesignSettings.shared.toolbarButtonStyle
        let paintsFill = style.hoverStyle?.paintsFill ?? true
        for button in buttons + nativeButtons + [zoomButton] { button.hover.paintsFill = paintsFill }
        groupPill.style = style
        needsLayout = true
    }

    /// The pill around every button that shows, padded by a quarter step, its ends round.
    private func layoutGroupPill() {
        let shown = (buttons + nativeButtons + [zoomButton]).filter { !$0.isHidden }.map(\.frame)
        groupPill.frame = Self.groupPillFrame(around: shown, padding: Metrics.space1 / 4)
        groupPill.isHidden = !DesignSettings.shared.toolbarButtonStyle.drawsGroup || shown.isEmpty
    }

    /// The pill's frame around `frames`, `padding` out on every side; zero with nothing to hold.
    static func groupPillFrame(around frames: [NSRect], padding: CGFloat) -> NSRect {
        guard let first = frames.first else { return .zero }
        return frames.dropFirst().reduce(first) { $0.union($1) }.insetBy(dx: -padding, dy: -padding)
    }

    /// The Exit Zoom button's slot: the trailing one, on the row, at a tab bar button's size.
    func zoomFrame(trailing: CGFloat) -> NSRect {
        let side = Metrics.tabBarControlSide
        return NSRect(x: max(0, trailing - side), y: buttonTop, width: side, height: side)
    }

    @objc private func exitZoom() {
        guard let model = strip?.model, let id = model.selectedID ?? model.tabs.first?.id else { return }
        model.send(.toggleZoom(id))
    }

    /// The last button's gap to the trailing edge: its center on the pane's trailing control column,
    /// above the browser toolbar's ⋮ (`Metrics.paneTrailingControlCenter`, Lawrence msg 19627).
    static var trailingGap: CGFloat { max(0, Metrics.paneTrailingControlCenter - Metrics.tabBarControlSide / 2) }

    /// The buttons' gap above them in a bar `height` tall, which is also the trailing button's gap to
    /// the trailing edge, so it rests evenly in the pane's corner as the first tab does.
    static func edgeInset(height: CGFloat) -> CGFloat {
        max(0, ((height - Metrics.tabBarControlSide) / 2).rounded())
    }

    /// The buttons' top: ``edgeInset(height:)``, or in a minimal window's top row the top that centers them on the
    /// row's shared line with the tabs, the traffic lights and the sidebar's + (`TopRowLine`, Leo 2026-11-07).
    /// Measured where the pane will rest (the strip's ``TabStripView/restingDrop``), as the tabs are.
    var buttonTop: CGFloat {
        let side = Metrics.tabBarControlSide
        guard TopRowLineLook.tunable.value != .off, let window, let content = window.contentView else { return Self.edgeInset(height: bounds.height) }
        let resting = convert(bounds, to: nil).offsetBy(dx: 0, dy: -(strip?.restingDrop ?? 0))
        guard WindowTitlebar.isInTopRow(resting, in: window), let line = WindowTitlebar.topRowLine(in: window) else { return Self.edgeInset(height: bounds.height) }
        let viewTop = content.bounds.maxY - resting.maxY
        return min(max(0, line.controlTop(side: side, scale: window.backingScaleFactor) - viewTop), max(0, bounds.height - side))
    }

    /// The buttons' top the last layout applied; a move in the window that changes ``buttonTop`` lays out again.
    private var appliedButtonTop: CGFloat?

    /// Re-checks the buttons' place on the top row's line after the pane moved in its window without a
    /// resize (the strip's ``TabStripView/onMovedInWindow``); lays out only when it changes.
    func updateTopRowAlignment() {
        guard let appliedButtonTop, buttonTop != appliedButtonTop else { return }
        needsLayout = true
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTint()
    }

    /// Lit: the lit glyph (the accent, never fainter than at rest) and selection plate in the focused pane; else secondary text.
    func applyTint() { // +PagePopup lights a tool while its page popup is open
        zoomButton.contentTintColor = performWithTheme { Palette.litGlyph }
        let fade = shrinkLeft
        func ink(_ color: NSColor, _ index: Int) -> NSColor {
            guard let fade, fade.index == index else { return color }
            return color.withAlphaComponent(color.alphaComponent * fade.left)
        }
        for (index, (button, item)) in zip(buttons, items).enumerated() {
            button.contentTintColor = performWithTheme { ink(item.lit ? Palette.litGlyph : Palette.textSecondary, index) }
        }
        for (offset, (button, item)) in zip(nativeButtons, nativeItems).enumerated() {
            let lit = (item.toggled && isPaneFocused) || pagePopup?.id == item.id
            if button.hover.state.selected != lit { button.hover.state.selected = lit; button.hover.refresh(animated: false) }
            button.contentTintColor = performWithTheme { ink(lit ? Palette.litGlyph : Palette.textSecondary, buttons.count + offset) }
        }
    }

    // MARK: The tab bar

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTint()
        refreshCorner()
    }

    override public func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        refreshCorner()
    }

    override public func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        refreshCorner()
    }

    override public func viewDidHide() {
        super.viewDidHide()
        refreshCorner()
    }

    override public func viewDidUnhide() {
        super.viewDidUnhide()
        refreshCorner()
    }

    /// Tracks the tab bar and this view in the superview, so hovering the tabs reveals the controls
    /// like the strip's plus (the pane calls it after each layout: the strip's frame may change
    /// alone). An unchanged rect keeps its area (an exit between removal and a new area is lost,
    /// `HoverRevealProbe`). Reads the pointer once, so a bar that moves under a still pointer is
    /// right before the next move.
    public func refreshCorner() {
        let rect = strip.map { $0.frame.union(frame) } ?? frame
        // Any control that shows brightens on hover.
        let live = superview != nil && window != nil && (zoomed || !buttons.isEmpty || !nativeButtons.isEmpty) && !isHiddenOrHasHiddenAncestor
        // In a pane the screen's one area serves the corner by its geometry: no own area, which a resize moved with the
        // strip in every layout pass (RESIZE MAIN BUDGET, PaneMotionPointerAreasTests).
        let serving = live ? enclosingPanePointerArea : nil
        if serving !== cornerArea {
            cornerArea?.removePointerRegion(self)
            cornerArea = serving
            serving?.addPointerRegion(self)
        }
        if serving != nil {
            if let corner { cornerHost?.removeTrackingArea(corner) }
            (corner, cornerHost) = (nil, nil)
            return
        }
        if live, let corner, corner.rect == rect, cornerHost === superview { return }
        if let corner { cornerHost?.removeTrackingArea(corner) }
        corner = nil
        guard let host = superview, let window, live else {
            reveal.setPointerInside(false)
            return
        }
        let area = NSTrackingArea(rect: rect, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil)
        host.addTrackingArea(area)
        corner = area
        cornerHost = host
        reveal.setPointerInside(rect.contains(host.convert(window.mouseLocationOutsideOfEventStream, from: nil)))
    }

    // The tab bar's is this view's only tracking area (the reveal's probe and each button's hover own theirs).
    override public func mouseEntered(with event: NSEvent) { reveal.setPointerInside(true) }
    override public func mouseExited(with event: NSEvent) { reveal.setPointerInside(false) }

    @objc private func press(_ sender: TitlebarBandButton) {
        guard items.indices.contains(sender.tag) else { return }
        onPerform?(items[sender.tag].id)
    }

    @objc private func pressNative(_ sender: TitlebarBandButton) {
        guard sender.isEnabled, nativeItems.indices.contains(sender.tag) else { return }
        if !nativeItems[sender.tag].menu.isEmpty {
            sender.performPressMenu()
            return
        }
        onNativeTool?(nativeItems[sender.tag].id, nil)
    }
}

private final class NativeMenuInvoker: NSObject, NSMenuItemValidation {
    let enabled: () -> Bool
    let action: () -> Void
    init(enabled: @escaping () -> Bool, action: @escaping () -> Void) {
        self.enabled = enabled
        self.action = action
    }
    @objc func run() {
        guard enabled() else { return }
        action()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let value = enabled()
        menuItem.isEnabled = value
        return value
    }
}

// Like the strip's empty space (TabStripView+TitlebarDrag): in the window's top row, a press
// around the buttons moves the window; a button never does.
extension PaneToolbarView: TitlebarPressDeciding {
    public func titlebarPress(atWindowPoint windowPoint: CGPoint) -> TitlebarPress {
        let point = convert(windowPoint, from: nil)
        let onButton = ((buttons + nativeButtons).map { $0 as NSView } + [zoomButton]).contains { !$0.isHidden && $0.frame.contains(point) }
        return !onButton && WindowTitlebar.isInTopRow(self) ? .movesWindow : .staysPut
    }
}

/// In a pane the layout screen's one tracking area tells the toolbar's corner (its strip and itself, in its host's
/// coordinates) where the pointer is.
extension PaneToolbarView: PanePointerRegion {
    public var panePointerRegion: (view: NSView, rect: CGRect)? {
        superview.map { ($0, strip.map { $0.frame.union(frame) } ?? frame) }
    }

    public func panePointerInside(_ inside: Bool) { reveal.setPointerInside(inside) }
}
