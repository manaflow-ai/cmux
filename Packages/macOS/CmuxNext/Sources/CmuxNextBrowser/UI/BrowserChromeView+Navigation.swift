public import AppKit
import CmuxNextCompat
import CmuxNextDesign
import QuartzCore

/// Back, Forward and Reload in or out of the row. Every page's row shows them, a New Tab page's too (disabled there: no
/// history), so a switch between pages moves no field and no button (Lawrence 2026-12-07, `NewTabRowGeometryTests`).
/// Only a pane's own field for a tab with no address (a terminal's, a chat's) is made without them (`navigation: false`).
extension BrowserChromeView {
    /// The view the suggestion card is clipped to, when this chrome is only a toolbar row over another view (the New Tab
    /// page's bar, `AgentPaneTopBar`); nil: the chrome itself.
    public var cardClip: NSView? {
        get { hosted.cardClip }
        set { hosted.cardClip = newValue }
    }
    /// The toolbar row's height now (0 while it is hidden): a host that shows only the row sizes it to this.
    public var toolbarRowHeight: CGFloat { isToolbarHidden ? 0 : currentToolbarHeight }
    /// Whether the row shows Back, Forward and Reload (``setShowsNavigation(_:animated:)``).
    public internal(set) var showsNavigation: Bool {
        get { hosted.showsNavigation }
        set { hosted.showsNavigation = newValue }
    }
    var navigationGroup: NSStackView { hosted.navigation }

    /// Pins the navigation group at the toolbar's leading inset, and the field after it, or at the inset without it.
    func installNavigation(_ navigation: NSStackView, scale: @escaping @MainActor () -> CGFloat) {
        let afterNavigation = density.bind(addressBar.leadingAnchor.constraint(equalTo: navigation.trailingAnchor)) { OmnibarStyle.barMargin(scale: scale()) }
        let atInset = density.bind(addressBar.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor)) { [weak self] in self?.hosted.rowField.leading ?? OmnibarStyle.fieldInset(scale: scale()) }
        (hosted.fieldAfterNavigation, hosted.fieldAtInset) = (afterNavigation, atInset)
        let shows = showsNavigation
        NSLayoutConstraint.activate([
            density.bind(navigation.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor)) { [weak self] in self?.hosted.rowField.navigationLeading ?? OmnibarStyle.toolbarInset },
            navigation.centerYAnchor.constraint(equalTo: addressBar.centerYAnchor),
            shows ? afterNavigation : atInset,
        ])
        navigation.isHidden = !shows
    }

    /// Shows or hides Back, Forward and Reload (``BrowserTabRowField/changeNavigation(animated:_:)``).
    public func setShowsNavigation(_ shows: Bool, animated: Bool) {
        guard shows != showsNavigation else { return }
        hosted.rowField.changeNavigation(animated: animated) { showsNavigation = shows }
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
    /// The field in the pane's tab row (``OmnibarPlacement``).
    let rowField = BrowserTabRowField()

    init(showsNavigation: Bool) { self.showsNavigation = showsNavigation }

    /// The navigation group, made of `buttons`, for Auto Layout.
    func group(of buttons: [NSView]) -> NSStackView {
        for button in buttons { navigation.addArrangedSubview(button) }
        navigation.translatesAutoresizingMaskIntoConstraints = false
        return navigation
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

extension NSView {
    /// True when this view sits inside a New Tab page's toolbar row (excluding a pane's compact tab-row field).
    @MainActor var isInNewTabRow: Bool {
        var current: NSView? = self
        while let view = current {
            if let chrome = view as? BrowserChromeView {
                return chrome.hosted.rowField.isNewTabRow && !chrome.hosted.rowField.fieldOnly
            }
            current = view.superview
        }
        return false
    }
}
