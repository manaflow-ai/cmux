public import AppKit
public import CmuxNextDesign
public import CmuxNextDesignTokens
import QuartzCore

/// The bar over a New Tab page (cx-e2aa, Lawrence 2026-10-09: "we should show the omnibar in new
/// tab page"). The App gives the pane its omnibar row once (`view.topBar.set`): the browser's own
/// chrome, so the New Tab bar is the browser tab's bar to the pixel. The pane shows it on top while
/// the page is a New Tab page (spare, adopted, recycled or restored alike) and gives the page the
/// whole pane once it becomes a chat. The bar never covers the page: the page is laid out below it,
/// and each layout of the pane puts the bar on top, full width, at the height it asks for now
/// (density follows live).
@MainActor public final class AgentPaneTopBar {
    private weak var pane: AgentPaneView?
    /// The bar the App put over the page, shown or not.
    public private(set) var view: NSView?
    private var height: () -> CGFloat = { 0 }
    /// Inset reserved for a New Tab page's bar before its bar view attaches (e.g. a parked spare in `NewTabSparePool`).
    private var reservedHeight: (@MainActor () -> CGFloat)?
    /// Focus Location Bar (Cmd-L) on the page while the bar shows: the bar's field takes the keyboard.
    private var focusField: (@MainActor () -> Void)?
    /// Called when the bar hides (e.g. a New Tab becomes a chat) so an open omnibar edit or suggestion card closes.
    /// Passes `resignKeyboard == false` when focus is immediately moving to the chat in the same call.
    private var onHideBar: (@MainActor (_ resignKeyboard: Bool) -> Void)?

    init(pane: AgentPaneView) { self.pane = pane }

    /// Puts `bar` (nil: none) over the page while the page is a New Tab page; `height` is read at
    /// each layout, so a density change resizes the row. `focus`: Cmd-L on the page focuses the bar's field.
    public func set(_ bar: NSView?, height: @escaping @MainActor () -> CGFloat, focus: (@MainActor () -> Void)? = nil,
                    onHide: (@MainActor (_ resignKeyboard: Bool) -> Void)? = nil) {
        focusField = focus
        onHideBar = onHide
        guard let pane else { return }
        if view !== bar { view?.removeFromSuperview() }
        view = bar
        self.height = height
        reservedHeight = nil
        if let bar, bar.superview !== pane { pane.addSubview(bar) }
        update()
    }

    /// Cmd-L: the shown bar's field takes the keyboard; false without a bar that shows and takes it.
    func focusLocation() -> Bool {
        guard shows, let focusField else { return false }
        focusField()
        return true
    }

    /// Reserves top-bar height while the page is a New Tab page before its bar view attaches (never double-counted once `set` runs).
    public func reserveHeight(_ height: @escaping @MainActor () -> CGFloat) {
        reservedHeight = height
        pane?.needsLayout = true
    }

    /// The page draws its New Tab view: it is a New Tab page, and no start took the view for a chat that has no session yet.
    var drawsNewTab: Bool { pane.map { $0.model.newTab != nil && !$0.model.newTabViewLeft } ?? false }

    /// Whether the bar shows now: there is one and the page draws its New Tab view.
    var shows: Bool { view != nil && drawsNewTab }

    private var shownHeight: CGFloat {
        if shows { return max(0, height()) }
        guard drawsNewTab, let reservedHeight else { return 0 }
        return max(0, reservedHeight())
    }

    /// The pane shows its tab strip right above the bar (``ToolbarEdgeHosting/meetsTabStrip``): the bar's open card
    /// reaches up to the tabs, as a browser tab's does.
    var meetsTabStrip: Bool {
        get { (view as? any ToolbarEdgeHosting)?.meetsTabStrip ?? false }
        set { (view as? any ToolbarEdgeHosting)?.meetsTabStrip = newValue }
    }

    /// The pane closes while it is a New Tab page: the page discards a chat a chip pick started
    /// behind it, never sent (cx-e2aa). A pane that became a chat keeps its chat.
    public func discardUnsentChat() {
        guard let pane, pane.model.newTab != nil else { return }
        pane.evaluateScript("window.dispatchEvent(new Event('acpmux-newtab-close'))")
    }

    /// Where the page draws: under the bar while it shows, else the whole pane.
    func contentFrame(in bounds: NSRect) -> NSRect {
        guard let pane else { return bounds }
        let inset = min(shownHeight, bounds.height)
        guard inset > 0 else { return bounds }
        return NSRect(x: bounds.minX, y: pane.isFlipped ? bounds.minY + inset : bounds.minY,
                      width: bounds.width, height: bounds.height - inset)
    }

    /// Where the page view goes: ``contentFrame(in:)``, one point taller at the top while the page shows
    /// in Chromium. A Chrome-style page window lays its web contents one point under its top edge and
    /// draws Chrome's frame there, which showed as a grey hairline under the tab bar (the New Tab page,
    /// Lucas 2026-11-10). One point higher, the web contents start where the content area does, and the
    /// pane clips the frame's point away (the page window shows only inside the content area).
    func pageFrame(in bounds: NSRect) -> NSRect {
        let frame = contentFrame(in: bounds)
        guard let pane, pane.page?.engineDecision.engine == .cef else { return frame }
        let band = Self.chromiumFrameBand
        return NSRect(x: frame.minX, y: pane.isFlipped ? frame.minY - band : frame.minY,
                      width: frame.width, height: frame.height + band)
    }

    /// The pane's `layout()`: puts the bar at the top (``place()``), and gives where the page view goes (``pageFrame(in:)``).
    func placeBar(pageIn bounds: NSRect) -> NSRect {
        place()
        return pageFrame(in: bounds)
    }

    /// The points of a Chrome-style page window above its web contents.
    static let chromiumFrameBand: CGFloat = 1

    /// Puts the bar at the pane's top edge at its height now, or hides it (the pane's `layout()`).
    func place() {
        guard let pane, let bar = view else { return }
        bar.isHidden = !shows
        let height = shownHeight
        let frame = NSRect(x: pane.bounds.minX, y: pane.isFlipped ? pane.bounds.minY : pane.bounds.maxY - height,
                           width: pane.bounds.width, height: height)
        if bar.frame != frame { bar.frame = frame }
    }

    /// Transitions chrome, surface theme, and pane/tab-row layout in one disabled-actions transaction
    /// as soon as the page leaves or returns to its New Tab surface, avoiding a delayed background/theme
    /// flash when `session/new` later clears `model.newTab`.
    func handleNewTabChange() {
        guard let pane else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let changedTopBar = update()
        pane.applyTheme()
        if changedTopBar {
            pane.needsLayout = true
            pane.superview?.superview?.needsLayout = true
            if let host = pane.superview?.superview {
                host.layoutSubtreeIfNeeded()
            } else {
                pane.layoutSubtreeIfNeeded()
            }
            // Force the Chromium child window to follow the vacated/claimed top-bar frame immediately
            // in the same transaction instead of waiting for a later coalesced pagesNeedUpdate tick.
            pane.page?.chromiumWindowMoved()
        }
    }

    /// The page became a New Tab page or a chat: the bar shows or leaves, and a bar that leaves
    /// with the keyboard gives it to the page. The pane's tab row learns the row came or went.
    /// Returns true when the top bar's visibility or reserved inset changed and needs layout.
    @discardableResult
    func update() -> Bool {
        guard let pane else { return false }
        guard let bar = view else {
            guard reservedHeight != nil else { return false }
            pane.needsLayout = true
            pane.superview?.superview?.needsLayout = true
            return true
        }
        let wasHidden = bar.isHidden
        if !shows {
            let hadFocus = (pane.window?.firstResponder as? NSView)?.isDescendant(of: bar) == true
            if !wasHidden || hadFocus { onHideBar?(!hadFocus) }
            if hadFocus { pane.focusChat() }
        }
        place()
        pane.needsLayout = true
        pane.superview?.superview?.needsLayout = true // the pane's tab row divider follows `showsToolbarRow`
        return wasHidden != bar.isHidden
    }
}

/// A New Tab page's bar is a browser toolbar row at the pane's top: the pane leaves its tab row's divider out over it
/// and tells it when its tab strip sits right above (`PaneContentView`), as for a browser tab. The row never moves to
/// the bottom edge (`browser.toolbarPosition`): the page under it lays out from the top.
extension AgentPaneView: ToolbarEdgeHosting {
    public var toolbarPosition: ToolbarPosition {
        get { .top }
        set {} // swiftlint:disable:this unused_setter_value
    }
    public var showsToolbarRow: Bool { topBar.shows }
    public var meetsTabStrip: Bool {
        get { topBar.meetsTabStrip }
        set { topBar.meetsTabStrip = newValue }
    }
}
