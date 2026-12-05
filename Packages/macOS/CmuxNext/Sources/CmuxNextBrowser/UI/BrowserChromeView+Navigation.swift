public import AppKit
import CmuxNextCompat
import CmuxNextDesign
import QuartzCore

/// Back, Forward and Reload in or out of the row. The New Tab page's bar has none (the page has no history); when a pane
/// goes from a New Tab page to a browser tab, or back, the bar that shows next starts in the other bar's layout and
/// moves to its own: the buttons fade while the field's leading edge slides, so the two bars read as one (Lucas
/// 2026-12-02: "animate it very cleanly when changing between a new tab page and a page with omnibar").
extension BrowserChromeView {
    /// The view the suggestion card is clipped to, when this chrome is only a toolbar row over another view (the New Tab
    /// page's bar, `AgentPaneTopBar`); nil: the chrome itself.
    public var cardClip: NSView? {
        get { hosted.cardClip }
        set { hosted.cardClip = newValue }
    }
    /// The toolbar row's height now (0 while it is hidden): a host that shows only the row sizes it to this.
    public var toolbarRowHeight: CGFloat { isToolbarHidden ? 0 : currentToolbarHeight }
    /// ``toolbarRowHeight`` on `scale`'s pixels (nil: this view's window's): a row not in its window yet, measured for
    /// the window it is about to show in.
    public func toolbarRowHeight(scale: CGFloat?) -> CGFloat { scale.map { isToolbarHidden ? 0 : OmnibarStyle.toolbarHeight(scale: $0) } ?? toolbarRowHeight }
    /// Whether the row shows Back, Forward and Reload (``setShowsNavigation(_:animated:)``).
    public internal(set) var showsNavigation: Bool {
        get { hosted.showsNavigation }
        set { hosted.showsNavigation = newValue }
    }
    var navigationGroup: NSStackView { hosted.navigation }

    /// Pins the navigation group at the toolbar's leading inset, and the field after it, or at the inset without it.
    func installNavigation(_ navigation: NSStackView, scale: @escaping @MainActor () -> CGFloat) {
        let afterNavigation = density.bind(addressBar.leadingAnchor.constraint(equalTo: navigation.trailingAnchor)) { OmnibarStyle.barMargin(scale: scale()) }
        let atInset = density.bind(addressBar.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor)) { OmnibarStyle.toolbarInset }
        (hosted.fieldAfterNavigation, hosted.fieldAtInset) = (afterNavigation, atInset)
        NSLayoutConstraint.activate([
            density.bind(navigation.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor)) { OmnibarStyle.toolbarInset },
            navigation.centerYAnchor.constraint(equalTo: addressBar.centerYAnchor),
            showsNavigation ? afterNavigation : atInset,
        ])
        navigation.isHidden = !showsNavigation
    }

    /// Shows or hides Back, Forward and Reload. `animated`: the row takes its new layout now and the render server shows
    /// the change on the `move` spring (``MotionMove``, additive: no main-thread work per frame), so the motion runs
    /// from the commit of the tab switch that asked for it. A per-frame layout of the row froze for about 150 ms after
    /// a switch, while the window's commits waited on the page (recorded 2026-12-02), then jumped. At once with Reduce
    /// Motion, speed off, or no window. A change during a slide stacks on it, from what is on screen.
    public func setShowsNavigation(_ shows: Bool, animated: Bool) {
        guard shows != showsNavigation, let afterNavigation = hosted.fieldAfterNavigation, let atInset = hosted.fieldAtInset else { return }
        showsNavigation = shows
        hosted.change += 1
        let change = hosted.change
        let group = navigationGroup
        let move = animated ? MotionMove.spring(.move, in: Motion.overlays, window: window) : nil
        if move != nil { toolbar.layoutSubtreeIfNeeded() } // the place the slide starts from
        let fromX = addressBar.frame.minX
        let fromAlpha = group.isHidden ? 0 : group.alphaValue
        NSLayoutConstraint.deactivate([shows ? atInset : afterNavigation])
        NSLayoutConstraint.activate([shows ? afterNavigation : atInset])
        group.isHidden = false
        group.alphaValue = shows ? 1 : 0
        guard let move else {
            group.isHidden = !shows
            group.alphaValue = 1
            return
        }
        toolbar.layoutSubtreeIfNeeded()
        let offset = fromX - addressBar.frame.minX
        CATransaction.begin()
        CATransaction.setMainCompletion { [weak self] in
            // The group leaves once its fade ends, unless a newer change brought it back.
            guard let self, self.hosted.change == change, !self.showsNavigation else { return }
            self.navigationGroup.isHidden = true
            self.navigationGroup.alphaValue = 1
        }
        let key = "navigation.slide.\(change)"
        group.layer?.add(move.additive("opacity", from: fromAlpha - (shows ? 1 : 0), to: 0), forKey: key)
        if offset != 0 { addressBar.slideLeadingEdge(by: offset, move: move, key: key) }
        CATransaction.commit()
    }
}

/// What a chrome hosted as a row over another view needs (the New Tab page's bar): the view its suggestion card opens
/// over, and Back, Forward and Reload in or out of the row. Without navigation (the New Tab page has no history) the
/// field starts at the toolbar's inset, as ``OmnibarToolbarView`` without navigation.
@MainActor
struct HostedRow {
    weak var cardClip: NSView?
    var showsNavigation: Bool
    /// Back, Forward and Reload, at the row's leading edge.
    let navigation = NSStackView()
    /// The field after the navigation group, or at the toolbar's inset without it; one is active.
    var fieldAfterNavigation: NSLayoutConstraint?
    var fieldAtInset: NSLayoutConstraint?
    /// Counts ``BrowserChromeView/setShowsNavigation(_:animated:)`` changes: a fade's end hides the group only if no
    /// newer change came.
    var change = 0

    init(showsNavigation: Bool) { self.showsNavigation = showsNavigation }

    /// The navigation group, made of `buttons`, for Auto Layout.
    func group(of buttons: [NSView]) -> NSStackView {
        for button in buttons { navigation.addArrangedSubview(button) }
        navigation.translatesAutoresizingMaskIntoConstraints = false
        return navigation
    }
}

/// A pane goes from a New Tab page to a browser tab, or back (a pick that navigates the page, a tab switch): the
/// omnibar row that shows next starts in the layout of the row that showed, then moves to its own. The New Tab page's
/// row has no Back, Forward and Reload, a browser tab's has them: they fade in or out while the field slides, so the
/// two rows, two instances of ``BrowserChromeView``, read as one bar (Lucas 2026-12-02).
@MainActor
public struct OmnibarRowMorph {
    private let to: BrowserChromeView
    private let shows: Bool

    /// Nil unless the pane goes from one kind of row to the other (with navigation, without it). Then the next row
    /// takes the layout of the row that showed, at once.
    public init?(from: BrowserChromeView?, to: BrowserChromeView?) {
        guard let from, let to, from !== to, from.showsNavigation != to.showsNavigation else { return nil }
        self.to = to
        shows = to.showsNavigation
        to.setShowsNavigation(!shows, animated: false)
    }

    /// After the next row is in `pane`: lay out the toolbar row (or `pane` when the chrome has not been sized yet)
    /// so the slide starts at the previous row's layout, then move the row to its own layout.
    public func run(in pane: NSView) {
        if to.bounds.width > 0 {
            to.toolbar.layoutSubtreeIfNeeded()
        } else {
            pane.layoutSubtreeIfNeeded()
        }
        to.setShowsNavigation(shows, animated: true)
    }
}

extension AddressBarView {
    /// Shows the bar's leading edge `offset` points from where it is now, moving back on `move`: the background keeps
    /// its trailing edge and stretches, the chip and the text move with the edge, and the trailing badges stay.
    func slideLeadingEdge(by offset: CGFloat, move: MotionMove, key: String) {
        if let layer = pill.layer {
            // An edge at `offset` with the other fixed: the width by -offset, the position by the part of it on the
            // anchor's leading side (AppKit's backing layers anchor at the origin: all of it).
            layer.add(move.additive("bounds.size.width", from: -offset, to: 0), forKey: key)
            layer.add(move.additive("position.x", from: offset * (1 - layer.anchorPoint.x), to: 0), forKey: key + ".x")
        }
        for view in [chip, field as NSView] {
            view.layer?.add(move.additive("position.x", from: offset, to: 0), forKey: key)
        }
    }
}
