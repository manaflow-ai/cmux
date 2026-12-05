public import AppKit
import CmuxNextCompat
import CmuxNextWakeups

/// A menu cmux draws on its own glass (``GlassMenuMaterial``) from a plain `NSMenu`: the same rows,
/// actions, validation, shortcuts, checks, subtitles and submenus, drawn as the web's menus are, so a
/// native menu and a web one side by side are one material. The account menu at the sidebar's
/// bottom-left is the first (Leo, 2026-11-11: "Well, that's the whole point, right? Like that's what we
/// wanted to do anyways. have better design (systems too)"). Standard right-click menus stay `NSMenu`
/// (Lawrence's ask: right-click context menus are standard macOS menus).
///
/// The popup is a ``NativePopupPanel`` under a ``NativePopupHost`` (placement, the one-frame open and
/// the fade on close, the dismiss rules) with ``Glass/makeMenuPanel(content:cornerRadius:interactive:)``
/// as its card, at ``GlassMenuMaterial/menuCornerRadius`` around a hover pill of the surface radius: the Codex and
/// ChatGPT menus' look (Lawrence 2026-11-23: "we need better menu design. potentially let's just match these
/// screenshots"), with plain icons in the secondary ink. Rows are ``PopupRowView``s on the menu grid (``MenuMetrics``). The pointer and the
/// keys share one highlight: Up and Down move it, Right or Return opens a submenu beside its row, Left
/// closes one layer, Escape closes the menu, Return or a click runs the row. A row runs after the menu
/// has closed, on the next turn of the run loop, as a chosen `NSMenuItem` does.
@MainActor
public final class GlassMenu {
    /// The menu being drawn; its items are read at each open (`update()` validates them first).
    public let menu: NSMenu
    /// Called once when the menu closes, whether a row ran or not.
    public var onClose: (() -> Void)?

    let panel = NativePopupPanel(identifier: "cmux.glass-menu")
    let host: NativePopupHost
    let list = GlassMenuListView()
    let surface: OverlaySurfaceView
    /// The theme file's fill and rim over the glass (``MenuLook``); nil while the look sets neither.
    var lookView: GlassMenuLookView?
    weak var parentMenu: GlassMenu?
    /// The submenu open beside this menu, else nil.
    private(set) var child: GlassMenu?
    /// The row the open submenu belongs to.
    var childRow: Int?
    /// The name, colors and search box over the rows (``GlassMenuHeaderView``); root only.
    var header: GlassMenuHeaderView?
    /// The rows as the menu has them, the ones a cleared search shows again.
    var baseRows: [GlassMenuRow] = []
    /// The rows a search shows that the menu does not have (Rename, a submenu's row by its path), and their actions.
    let searchRows = NSMenu()
    var searchActions: [GlassMenuClosureTarget] = []
    /// The pointer's rest before a submenu opens or closes (``SubmenuMotion``), and what it runs.
    lazy var submenuTimer = DemandTimer(owner: "glassMenu.submenu")
    var pendingSubmenu: (() -> Void)?
    private var scope: ThemeScope?
    /// The control the menu opened from: a click on it is the control's (it closes the menu
    /// itself, a toggle), not a click outside that closes and then reopens it.
    private weak var anchorView: NSView?
    var closed = false
    /// A picked row is blinking before the chain closes (root only).
    private var blinking = false
    /// The row blinking: its item, the menu it is in and its index (root only).
    private var blinkPick: (item: NSMenuItem, menu: GlassMenu, index: Int)?
    /// Every submenu's popup this chain opened, held weakly (root only): ``closeWithoutFade()`` reaches one
    /// still fading after its menu let it go.
    private let submenuHosts = NSHashTable<NativePopupHost>.weakObjects()
    /// The submenus' panels (root only): a submenu's fade can outlive its menu and host, and keeps its panel.
    private let submenuPanels = NSHashTable<NativePopupPanel>.weakObjects()
    /// The blink's two steps (root only).
    private lazy var blinkTimer = DemandTimer(owner: "glassMenu.blink")
    /// The menu holds itself while it is open (its owner may keep no reference); closing lets go.
    private var holdsSelf: GlassMenu?

    public init(menu: NSMenu) {
        self.menu = menu
        host = NativePopupHost(panel: panel)
        host.closesPanelWhenHidden = true
        surface = Glass.makeMenuPanel(content: list)
        surface.samplesBehindWindow = true
        // The rounder card, and its shadow, at the menu radius (the host gives a card the popup radius).
        panel.adoptPopupStyle(card: surface).cornerRadius = GlassMenuMaterial.menuCornerRadius
        panel.setAccessibilityRole(.menu)
        host.onDismiss = { [weak self] in self?.finish(runs: nil) }
        // A click in a submenu, or in the menu a submenu opened from, is inside the menu.
        host.keepsOpen = { [weak self] event in
            guard let self else { return false }
            return self.isInChain(event.window) || self.isOnAnchor(event)
        }
        // A submenu giving the keys back, or taking them, never closes a layer: the root's rules
        // (a click elsewhere, the app going inactive, Escape) close the whole chain.
        host.keepsOpenOnKeyLoss = { [weak self] in self.map { $0.child != nil || $0.parentMenu != nil } ?? false }
        list.onPick = { [weak self] index in self?.pick(index) }
        list.onOpenSubmenu = { [weak self] index in self?.openSubmenu(index, fromKeyboard: true) }
        list.onHoverRow = { [weak self] index in self?.hoverRow(index) }
        list.onBack = { [weak self] in self?.closeLayer() }
        list.onKeyEquivalent = { [weak self] event in self?.headerKey(event) == true || self?.runKeyEquivalent(event) == true }
        list.onTypeText = { [weak self] event in self?.header?.typeOnRows(event) ?? false }
        list.onTypeSelect = { [weak self] index in
            self?.closeChild()
            self?.list.highlight(index)
        }
        list.onCancel = { [weak self] in self?.root.finish(runs: nil) }
    }

    /// Whether the menu is on screen.
    public var isShown: Bool { host.isShown }

    /// Opens the menu over `anchor` (a control in a window) in `anchor`'s theme: above it with its
    /// leading edges lined up (`preferred` .above, the sidebar's bottom-left), or below. `trailing`
    /// lines up the trailing edges instead (a toolbar's last button, the browser's More). Returns
    /// false when it cannot show (no window, no visible row).
    @discardableResult
    public func show(from anchor: NSView, preferred: PopupPlacement.Side = .below, trailing: Bool = false) -> Bool {
        guard let window = anchor.window else { return false }
        anchorView = anchor
        let rect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        return show(at: rect, in: window, preferred: preferred, trailing: trailing, scope: anchor.themeScope.fullStrength)
    }

    /// Opens the menu at `anchor` (screen) over `window`, in `scope` (the window's when nil);
    /// `trailing` lines up the trailing edges.
    @discardableResult
    public func show(at anchor: CGRect, in window: NSWindow, preferred: PopupPlacement.Side = .below,
                     trailing: Bool = false, scope: ThemeScope? = nil) -> Bool {
        present(at: anchor, in: window, preferred: preferred, trailing: trailing, sideBySide: false, makeKey: true,
             scope: scope ?? window.themeScope.fullStrength)
    }

    private func present(at anchor: CGRect, in window: NSWindow, preferred: PopupPlacement.Side, trailing: Bool = false,
                         sideBySide: Bool, makeKey: Bool, scope: ThemeScope) -> Bool {
        menu.update()
        let rows = GlassMenuRow.rows(of: menu)
        guard rows.contains(where: { $0.item != nil }) else { return false }
        self.scope = scope
        scope.adopt(panel)
        applyLook(MenuStyle.active.spec.look(over: DesignSettings.shared.menuLook))
        if parentMenu == nil { installHeader() }
        baseRows = rows
        list.load(rows)
        guard host.show(size: cardSize(), anchor: anchor, in: window, preferred: preferred, trailing: trailing, makeKey: makeKey,
                        sideBySide: sideBySide) != nil else { return false }
        // The rows fill the card the host placed (a screen too short for them shortens it).
        surface.layoutSubtreeIfNeeded()
        layoutCard()
        holdsSelf = self
        panel.makeFirstResponder(list)
        header?.focusFirstBox()
        list.postAccessibility(list, GlassMenuListView.menuOpened, nil)
        return true
    }

    /// Closes the menu and its submenus without running a row: a blink under way ends, and its row never runs.
    public func close() {
        root.cancelBlink()
        root.finish(runs: nil)
    }

    /// Whether a picked row is blinking before the chain closes (tests).
    var isBlinking: Bool { root.blinking }

    /// Ends a running blink now, as its timer would: the chain closes and the row runs (tests).
    func finishBlinkNow() {
        let root = root
        guard root.blinking else { return }
        root.blinkTimer.cancel()
        root.endBlink()
    }

    /// Takes the chain's panels down at once, a fade under way too (tests: no panel outlives its test).
    func closeWithoutFade() {
        let root = root
        root.cancelBlink()
        if !root.closed { root.finish(runs: nil, animated: false) }
        root.host.hide(animated: false)
        root.submenuHosts.allObjects.forEach { $0.hide(animated: false) }
        for panel in root.submenuPanels.allObjects {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            panel.close()
        }
    }

    /// Reads the menu's stepper rows (``GlassMenuStepperItem``) again, in its submenus too: the
    /// owner's state they show changed (a page's zoom settled after a press).
    public func refreshControls() {
        list.refreshControls()
        child?.refreshControls()
    }

    /// Opens the submenu of the shown menu's row titled `title` as Right on it does (keys and
    /// highlight in the submenu), then each later title's in that submenu. Returns false when a
    /// title names no enabled submenu row (captures and tests: a capture slot's app never takes
    /// the keys, so posted arrows cannot reach the menu).
    @discardableResult
    public func openSubmenus(_ titles: [String]) -> Bool {
        var menu = self
        for title in titles {
            guard let index = (0..<menu.list.rowCount).first(where: { menu.list.row(at: $0)?.item?.title == title }),
                  menu.list.row(at: index)?.item?.submenu != nil else { return false }
            menu.list.highlight(index)
            menu.openSubmenu(index, fromKeyboard: true)
            guard let next = menu.child else { return false }
            menu = next
        }
        return true
    }

    /// Loads the menu's rows without showing it (tests drive the rows and keys directly).
    func loadRows() {
        menu.update()
        list.load(GlassMenuRow.rows(of: menu))
    }

    // MARK: Press tracking

    /// Follows the press that opened the menu, as an `NSMenu` tracks the press on its pop-up button
    /// (Lawrence, 2026-11-17: "now mousedown drag mouseup doesnt work like it does natively"). The
    /// control that took the press keeps the mouse, so its drags and its release reach the control,
    /// never the menu's panels: the control hands each one here.
    ///
    /// - A drag over a row highlights it (and opens its submenu); off every row, the deepest menu
    ///   shows no highlight.
    /// - A release on an enabled row without a submenu runs it. A release elsewhere in the menu
    ///   (a separator, a disabled row, a submenu's row) leaves it open.
    /// - A release on the control is a click: the menu stays open for a second click.
    /// - A release anywhere else closes the menu and runs nothing.
    ///
    /// - Parameter event: a `leftMouseDragged` or `leftMouseUp` of the press, in the control's window.
    public func trackPress(_ event: NSEvent) {
        let root = root
        guard !root.closed, root.isShown, let window = event.window else { return }
        let point = window.convertPoint(toScreen: event.locationInWindow)
        let hit = root.hit(at: point)
        switch event.type {
        case .leftMouseDragged:
            guard let (menu, index) = hit else {
                root.deepest.list.highlight(nil)
                return
            }
            if let index, let item = menu.list.row(at: index)?.item, item.isEnabled {
                menu.hoverRow(index)
            } else if menu.child == nil {
                menu.list.highlight(nil)
            }
        case .leftMouseUp:
            if let (menu, index) = hit {
                guard let index, let item = menu.list.row(at: index)?.item, item.isEnabled, item.submenu == nil,
                      !(item is GlassMenuStepperItem) else { return }
                menu.blinkThenFinish(runs: item, at: index)
                return
            }
            if root.isOnAnchor(screenPoint: point) { return }
            root.finish(runs: nil)
        default:
            return
        }
    }

    /// The stepper row of this menu (or a submenu) whose button `event`'s key equivalent runs.
    private func stepperPart(matching event: NSEvent) -> (GlassMenuStepperItem, NSMenuItem)? {
        func find(in menu: NSMenu) -> (GlassMenuStepperItem, NSMenuItem)? {
            for item in menu.items where !item.isHidden {
                if let stepper = item as? GlassMenuStepperItem, let part = stepper.part(matching: event) { return (stepper, part) }
                if let submenu = item.submenu, let found = find(in: submenu) { return found }
            }
            return nil
        }
        return find(in: menu)
    }

    /// The last open menu of the chain (the root without a submenu open).
    private var deepest: GlassMenu { child?.deepest ?? self }

    /// The menu of the chain under `point` (screen), innermost first, with the row under it (nil on
    /// the inset or a gap).
    private func hit(at point: CGPoint) -> (GlassMenu, Int?)? {
        var chain: [GlassMenu] = []
        var menu: GlassMenu? = self
        while let current = menu {
            chain.append(current)
            menu = current.child
        }
        for current in chain.reversed() where current.isShown && current.panel.frame.contains(point) {
            let local = current.list.convert(current.panel.convertPoint(fromScreen: point), from: nil)
            return (current, current.list.index(at: local))
        }
        return nil
    }

    private func isOnAnchor(screenPoint point: CGPoint) -> Bool {
        guard let anchor = anchorView, let window = anchor.window else { return false }
        return anchor.bounds.contains(anchor.convert(window.convertPoint(fromScreen: point), from: nil))
    }

    // MARK: Rows

    func hovered(_ index: Int) {
        list.highlight(index)
        guard let row = list.row(at: index), let item = row.item, item.isEnabled, item.submenu != nil else {
            closeChild()
            takeKeys()
            return
        }
        openSubmenu(index, fromKeyboard: false)
    }

    /// The pointer in this menu: its keys follow the pointer, as a menu's do.
    func takeKeys() {
        guard !panel.isKeyWindow, NSApp.isActive else { return }
        panel.makeKey()
        panel.makeFirstResponder(list)
    }

    func pick(_ index: Int) {
        guard let row = list.row(at: index), let item = row.item, item.isEnabled else { return }
        if item.submenu != nil { return openSubmenu(index, fromKeyboard: true) }
        // A stepper row's buttons run its items; the row itself never closes the menu.
        if item is GlassMenuStepperItem { return }
        blinkThenFinish(runs: item, at: index)
    }

    /// The picked row blinks as a system menu's does (``MenuDismissMotion``: its highlight off, then on),
    /// then the chain closes with the fade and the row runs. A menu off screen, or with Animations off,
    /// closes at once. Clicks and keys during the blink do nothing.
    private func blinkThenFinish(runs item: NSMenuItem, at index: Int) {
        let root = root
        guard !root.blinking else { return }
        guard !root.closed, isShown, Motion.canAnimate(in: list), Motion.overlays.duration(.fadeOut) > 0 else {
            return root.finish(runs: item)
        }
        root.blinking = true
        root.blinkPick = (item, self, index)
        root.setChainIgnoresMouse(true)
        list.highlight(nil)
        root.blinkTimer.schedule(after: .milliseconds(Int(MenuDismissMotion.blinkOff * 1000))) { @MainActor [weak root] in
            root?.blinkOn()
        }
    }

    /// The blink's second step: the row lit again, then the close.
    private func blinkOn() {
        guard let pick = blinkPick, !closed else { return }
        pick.menu.list.highlight(pick.index)
        blinkTimer.schedule(after: .milliseconds(Int(MenuDismissMotion.blinkOn * 1000))) { @MainActor [weak self] in
            self?.endBlink()
        }
    }

    /// The blink's end: the chain closes with the fade and the picked row runs.
    private func endBlink() {
        guard let pick = blinkPick else { return }
        blinkPick = nil
        setChainIgnoresMouse(false)
        blinking = false
        finish(runs: pick.item)
    }

    /// The owner closed the menu during a blink: the blink ends and its row does not run.
    private func cancelBlink() {
        guard blinking else { return }
        blinkTimer.cancel()
        blinkPick = nil
        blinking = false
        setChainIgnoresMouse(false)
    }

    private func setChainIgnoresMouse(_ ignores: Bool) {
        var menu: GlassMenu? = self
        while let current = menu {
            current.panel.ignoresMouseEvents = ignores
            menu = current.child
        }
    }

    /// Runs the root menu's item whose key equivalent `event` presses; false when none does.
    func runKeyEquivalent(_ event: NSEvent) -> Bool {
        let root = root
        // Keys during a blink do nothing, as clicks do: the picked row runs, never another.
        if root.blinking { return true }
        // A stepper's shortcut (⌘- ⌘= ⌘0 on the zoom row) steps it in place: the menu stays open.
        // It runs after the key, as the row's arrow keys do (``GlassMenuStepperRowView/handleKey(_:)``).
        if let (stepper, part) = root.stepperPart(matching: event) {
            MainRunLoopBlock.perform { [weak root] in
                stepper.run(part)
                root?.refreshControls()
            }
            return true
        }
        guard let item = GlassMenuRow.item(matching: event, in: root.menu) else { return false }
        root.finish(runs: item)
        return true
    }

    func openSubmenu(_ index: Int, fromKeyboard: Bool) {
        guard let row = list.row(at: index), let item = row.item, item.isEnabled, let submenu = item.submenu,
              let view = list.view(at: index), let window = panel.parent, let scope else { return }
        if let child, child.menu === submenu {
            if fromKeyboard { child.takeKeys(); child.list.highlightFirst() }
            return
        }
        closeChild()
        let next = GlassMenu(menu: submenu)
        root.submenuHosts.add(next.host)
        root.submenuPanels.add(next.panel)
        next.parentMenu = self
        child = next
        childRow = index
        let rect = submenuAnchor(row: panel.convertToScreen(view.convert(view.bounds, to: nil)))
        guard next.present(at: rect, in: window, preferred: .below, sideBySide: true, makeKey: fromKeyboard, scope: scope) else {
            child = nil
            return
        }
        if !fromKeyboard { animateOpen(of: next) }
        if fromKeyboard { next.list.highlightFirst() } else { takeKeys() }
    }

    /// Closes the open submenu: at once when it closes on its own (Left, the pointer on another row), as
    /// the system's does; with the fade when the whole chain closes (``finish(runs:alone:)``).
    func closeChild(animated: Bool = false) {
        guard let child else { return }
        childRow = nil
        child.finish(runs: nil, alone: true, animated: animated)
        self.child = nil
    }

    /// Left: a submenu closes alone and gives the keys back to the menu it opened from.
    private func closeLayer() {
        guard let parentMenu else { return }
        parentMenu.closeChild()
        parentMenu.takeKeys()
    }

    private var root: GlassMenu { parentMenu?.root ?? self }

    private func isOnAnchor(_ event: NSEvent) -> Bool {
        guard let anchor = root.anchorView, let window = anchor.window, event.window === window else { return false }
        return anchor.bounds.contains(anchor.convert(event.locationInWindow, from: nil))
    }

    /// `window` is one of this chain's panels.
    private func isInChain(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        var menu: GlassMenu? = root
        while let current = menu {
            if current.panel === window { return true }
            menu = current.child
        }
        return false
    }

    /// Closes this menu and its submenus. Any dismiss of a submenu closes the whole chain unless
    /// `alone`. The root runs `item` on the next turn of the run loop, after its panels have gone.
    private func finish(runs item: NSMenuItem?, alone: Bool = false, animated: Bool = true) {
        if !alone, let parentMenu { return parentMenu.root.finish(runs: item) }
        guard !closed, !blinking || item != nil else { return }
        closed = true
        // A name typed in the header is kept when the menu closes without Return, as Chrome keeps it:
        // the panel only orders out, so the header never leaves its window to see the close.
        if parentMenu == nil { header?.menuClosed() }
        closeChild(animated: animated)
        list.postAccessibility(list, GlassMenuListView.menuClosed, nil)
        host.hide(animated: animated)
        holdsSelf = nil
        guard parentMenu == nil else { return }
        let done = onClose
        onClose = nil
        // The item's menu is held strongly here: `NSMenuItem.menu` is weak, and once `holdsSelf`
        // lets go nothing else may keep the NSMenu (the sidebar holds its GlassMenu weakly), so
        // reading `item.menu` on the next turn found nil and the row's action never ran (review
        // P1-F1 of #41538). The root menu is held too, which keeps a submenu's chain alive.
        let owner = item?.menu
        let rootMenu = menu
        // A run-loop callout, as the profile menu's open is: the row's action runs outside any
        // event the menu handled.
        MainRunLoopBlock.perform {
            done?()
            withExtendedLifetime(rootMenu) {
                guard let item, let owner else { return }
                let index = owner.index(of: item)
                if index >= 0 { owner.performActionForItem(at: index) }
            }
        }
    }
}
