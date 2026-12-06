import AppKit
public import CmuxNextDesign
import QuartzCore

/// A browser chrome's address field in the pane's tab row (``OmnibarPlacement/compact``). The chrome keeps its one
/// toolbar row and puts it over the tab row: Back, Forward and Reload start where the first tab did, then the field,
/// a tab tall, filled as the selected tab and ``width`` wide; the tabs start after it; the toolbar buttons sit at the
/// row's trailing end, before the pane's own. The field holds the page icon, the address and the star, and keeps its
/// width with the keyboard, as Helium's (Lucas 2026-12-04). The pane lays the chrome under its tab row for this and
/// gives the row's numbers at each layout (``PaneTabRowFieldHosting``). A row with no room for the field and two whole
/// tabs keeps the field under it.
@MainActor
public final class BrowserTabRowField: PaneTabRowFieldHosting {
    private weak var chrome: BrowserChromeView?
    /// The chrome is a New Tab page's row (``NewTabOmnibarRow``): it keeps room for the pinned extensions it cannot run.
    var isNewTabRow = false
    /// The row is a pane's own field for tabs with none (a terminal, a chat): it shows no toolbar buttons.
    private var fieldOnly = false
    /// The pane's offer; nil: the pane has no row for the field.
    private var offer: PaneTabRowFieldOffer?
    /// The pane whose offer the field holds.
    private weak var owner: AnyObject?
    /// The field is in the tab row now.
    private(set) var inRow = false
    /// The field's trailing edge in the row; active only there.
    private var edge: NSLayoutConstraint?
    /// The extension slot right after the field; active only out of the row.
    private var slotAfterField: NSLayoutConstraint?
    /// What the field told its pane it takes of the row.
    private var take: PaneTabRowFieldTake?
    public var onTabRowFieldChange: (() -> Void)?

    /// The field of `chrome`, a pane's content or a New Tab page's row, for the pane's tab row.
    public static func host(of chrome: BrowserChromeView?) -> (any PaneTabRowFieldHosting)? { chrome?.hosted.rowField }

    /// Whether `bar` is the field of a chrome that draws it in the tab row.
    static func isInTabRow(_ bar: NSView) -> Bool { chrome(over: bar)?.hosted.rowField.inRow ?? false }

    /// The chrome that holds `view`.
    private static func chrome(over view: NSView) -> BrowserChromeView? {
        var next = view.superview
        while let current = next {
            if let chrome = current as? BrowserChromeView { return chrome }
            next = current.superview
        }
        return nil
    }

    /// The chrome's link from its field to its extension slot, which the tab row breaks: the field ends at ``edge``
    /// there and the buttons stay at the row's end.
    func keep(_ constraint: NSLayoutConstraint, of chrome: BrowserChromeView) -> NSLayoutConstraint {
        (self.chrome, slotAfterField) = (chrome, constraint)
        return constraint
    }

    /// The row is a pane's own field for tabs with none: no toolbar buttons. A New Tab page's row keeps the toolbar
    /// buttons, as a browser tab's: the tabs end at one place on both, with no empty room after them (Lucas
    /// 2026-12-04).
    func showFieldOnly() {
        fieldOnly = true
        for view in [chrome?.extensionSlot as NSView?, chrome?.toolbarButtons] { view?.isHidden = true }
    }

    // MARK: What the chrome's constraints read (nil: the toolbar row's own)

    var height: CGFloat? { inRow ? offer?.height : nil }
    var barTop: CGFloat? {
        guard inRow, let offer, let chrome else { return nil }
        let scale = OmnibarStyle.scale(of: chrome)
        return OmnibarStyle.onPixels(offer.tabTop + (offer.tabHeight - OmnibarStyle.barHeight(scale: scale)) / 2, scale: scale)
    }
    var leading: CGFloat? { inRow ? offer?.leading : nil }
    var navigationLeading: CGFloat? { leading }
    var trailing: CGFloat? { inRow ? offer.map { $0.trailingInset + buttonSpacing } : nil }
    private var scale: CGFloat { chrome.map(OmnibarStyle.scale(of:)) ?? 2 }
    private var buttonSpacing: CGFloat { OmnibarStyle.buttonSpacing(scale: scale) }

    // MARK: The row's shares

    /// The field's width in the tab row. Helium's is about 350 pt (Lucas 2026-12-04: "i think we can get away with
    /// 300px width").
    static let width: CGFloat = 300
    /// The room of Back, Forward and Reload before the field, with the gap after them. Every tab's row keeps it, by
    /// the pane's numbers alone: a row without the buttons (a New Tab page's, a terminal's) starts its field there,
    /// so the field ends at one place on every kind of tab and a tab switch moves no tab.
    private var groupShare: CGFloat {
        3 * (OmnibarStyle.buttonSize(scale: scale) + buttonSpacing) - buttonSpacing + OmnibarStyle.barMargin(scale: scale)
    }
    /// The toolbar buttons at the row's end with the gaps around them; 0 before the first layout and with none.
    private var buttonsShare: CGFloat {
        guard !fieldOnly, let chrome, let gap = offer?.gap, chrome.toolbarButtons.frame.width > 0 else { return 0 }
        return chrome.toolbarButtons.frame.maxX - min(chrome.extensionSlot.frame.minX, chrome.toolbarButtons.frame.minX) + buttonSpacing + gap + pinnedRoom
    }
    /// A New Tab page runs no extension action, so its row shows no pinned extension. The row keeps their room: the
    /// tabs end where a browser tab's do, and a switch between the two moves no tab.
    private var pinnedRoom: CGFloat {
        guard isNewTabRow, let host = chrome?.tab as? any BrowserExtensionActionHosting, host.showsExtensionToolbar else { return 0 }
        let pinned = host.extensionStore.extensions.count { $0.isPinned && $0.isEnabled && $0.hasAction }
        return CGFloat(min(pinned, ExtensionActionToolbar.maxVisible)) * (OmnibarStyle.buttonSize(scale: scale) + buttonSpacing)
    }
    /// The row has room for the buttons, the field and two whole tabs, by the pane's numbers alone: every tab of a
    /// pane answers the same, whatever toolbar buttons its chrome shows.
    private var fits: Bool { offer.map { $0.width - $0.leading - groupShare - Self.width >= 2 * Metrics.tabMaxWidth } ?? false }
    /// Where the field ends in the row.
    private var edgeConstant: CGFloat { (offer?.leading ?? 0) + groupShare + Self.width }

    private var wantsRow: Bool {
        guard offer != nil, let chrome, chrome.toolbarPosition == .top, !chrome.isToolbarHidden else { return false }
        return fits && OmnibarPlacement.current == .compact
    }

    private var currentTake: PaneTabRowFieldTake? {
        guard wantsRow, let offer else { return nil }
        return PaneTabRowFieldTake(lead: edgeConstant + offer.gap - offer.tabInset, trail: buttonsShare)
    }

    // MARK: PaneTabRowFieldHosting

    public func takeTabRowField(_ offer: PaneTabRowFieldOffer?, from pane: AnyObject) -> PaneTabRowFieldTake? {
        // The chrome moved to another pane, which made its offer first: the pane it left has nothing to withdraw.
        if offer == nil, let owner, owner !== pane { return nil }
        owner = offer == nil ? nil : pane
        self.offer = offer
        apply()
        take = currentTake
        return take
    }

    /// What the chrome's constraints and its field's fill read of the row: a change applies them again.
    private struct Applied: Equatable {
        var inRow: Bool
        var height, tabTop, tabHeight, leading, trailingInset: CGFloat?
        var dims: Bool
    }
    private var applied = Applied(inRow: false, dims: false)

    /// Puts the row in the tab row or back under it, as the placement and the pane's offer say now.
    private func apply() {
        guard let chrome else { return }
        inRow = wantsRow
        let edge = edge ?? chrome.addressBar.trailingAnchor.constraint(equalTo: chrome.toolbar.leadingAnchor)
        self.edge = edge
        if inRow {
            slotAfterField?.isActive = false
            if edge.constant != edgeConstant { edge.constant = edgeConstant }
            edge.isActive = true
        } else {
            edge.isActive = false
            slotAfterField?.isActive = true
        }
        let row = inRow ? offer : nil
        let now = Applied(inRow: inRow, height: row?.height, tabTop: row?.tabTop, tabHeight: row?.tabHeight, leading: row?.leading,
                          trailingInset: row?.trailingInset, dims: row?.dims ?? false)
        guard now != applied else { return }
        applied = now
        placeNavigation()
        // A fade that hides the group ends it itself (``changeNavigation(animated:_:)``). The pane's offer can come
        // right after a morph started the fade: hiding the group here cut it.
        let group = chrome.hosted.navigation
        let fades = group.layer?.animationKeys()?.contains { $0.hasPrefix("navigation.slide.") } ?? false
        if navigationShows || !fades { group.isHidden = !navigationShows }
        applyFill()
        chrome.density.reapply()
        chrome.needsLayout = true
        // A New Tab page places its row at the row's height, which follows where the field sits.
        (chrome.superview as? NewTabOmnibarRow)?.superview?.needsLayout = true
    }

    /// The bar keeps the share of the selected tab's fill that the pane's tabs keep now (a window that is not main
    /// dims them), in the tab row and under it.
    private func applyFill() {
        chrome?.addressBar.pill.tabFillShare = (inRow ? applied.dims : underTabsDims) ? PaneTabRowFieldRow.backgroundWindowFillShare : 1
    }
    private var underTabsDims = false
    public func tabsDim(_ dims: Bool) {
        guard dims != underTabsDims else { return }
        underTabsDims = dims
        applyFill()
    }

    /// After each layout of the chrome: the toolbar buttons' width decides where the tabs end; a change lays the pane
    /// out again.
    func report() {
        guard offer != nil, let chrome else { return }
        chrome.toolbar.layoutSubtreeIfNeeded() // Auto Layout may set the buttons' frames after the chrome's own layout
        guard currentTake != take else { return }
        onTabRowFieldChange?()
    }

    // MARK: Back, Forward and Reload

    /// Back, Forward and Reload show on a browser tab, before the field and outside its fill, also in the tab row
    /// (Lucas 2026-12-04: "its so crowded there now, and then we lose space for text") and while the field has the
    /// keyboard. A row with no page behind it shows none (a New Tab page's, a terminal's; Lucas 2026-12-05: "add the
    /// arrows and reload back on real pages, just not on the new tab page"): its field starts where the buttons would.
    private var navigationShows: Bool { chrome?.showsNavigation ?? false }

    /// The field starts after the group where it shows, at the row's inset without it.
    private func placeNavigation() {
        guard let chrome, let after = chrome.hosted.fieldAfterNavigation, let inset = chrome.hosted.fieldAtInset else { return }
        let beside = navigationShows
        guard after.isActive != beside else { return }
        (beside ? inset : after).isActive = false
        (beside ? after : inset).isActive = true
    }

    /// Shows or hides Back, Forward and Reload after `change` (the chrome's ``BrowserChromeView/setShowsNavigation(_:animated:)``).
    /// `animated`: the row takes its new layout now and
    /// the render server shows the change on the `move` spring (``MotionMove``, additive: no main-thread work per
    /// frame), so the motion runs from the commit of the tab switch that asked for it. A per-frame layout of the row
    /// froze for about 150 ms after a switch, while the window's commits waited on the page (recorded 2026-12-02),
    /// then jumped. At once with Reduce Motion, speed off, or no window. A change during a slide stacks on it, from
    /// what is on screen.
    func changeNavigation(animated: Bool, _ change: () -> Void) {
        guard let chrome else { return change() }
        let (group, bar, toolbar) = (chrome.hosted.navigation, chrome.addressBar, chrome.toolbar)
        let move = animated ? MotionMove.spring(.move, in: Motion.overlays, window: chrome.window) : nil
        if move != nil { toolbar.layoutSubtreeIfNeeded() } // the place the slide starts from
        let from = (shows: navigationShows, bar: bar.frame.minX, alpha: group.isHidden ? 0 : group.alphaValue)
        change()
        placeNavigation()
        let shows = navigationShows
        guard shows != from.shows else { return }
        chrome.hosted.change += 1
        let turn = chrome.hosted.change
        group.isHidden = false
        group.alphaValue = shows ? 1 : 0
        guard let move else {
            let layers = [group.layer, bar.pill.layer, bar.chip.layer, bar.field.layer].compactMap(\.self)
            for layer in layers { for key in layer.animationKeys() ?? [] where key.hasPrefix("navigation.slide.") { layer.removeAnimation(forKey: key) } }
            group.isHidden = !shows; group.alphaValue = 1; return
        }
        toolbar.layoutSubtreeIfNeeded()
        let offset = from.bar - bar.frame.minX
        CATransaction.begin()
        CATransaction.setMainCompletion { [weak self, weak chrome] in
            // The group leaves once its fade ends, unless a newer change brought it back.
            guard let self, let chrome, chrome.hosted.change == turn, !self.navigationShows else { return }
            chrome.hosted.navigation.isHidden = true
            chrome.hosted.navigation.alphaValue = 1
        }
        let key = "navigation.slide.\(turn)"
        group.layer?.add(move.additive("opacity", from: from.alpha - (shows ? 1 : 0), to: 0), forKey: key)
        if offset != 0 { bar.slideLeadingEdge(by: offset, move: move, key: key) }
        CATransaction.commit()
    }
}
