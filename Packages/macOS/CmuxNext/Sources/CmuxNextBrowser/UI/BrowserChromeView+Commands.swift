import AppKit

// Chrome commands (key equivalents the chrome handles itself) and the
// trailing toolbar buttons' share of the width-driven toolbar collapse.
extension BrowserChromeView {
    /// The find pill on the current tab, made on first use (#32909); `shownFindBar` while it shows.
    var findBar: FindBarView { pageBars.findBar(on: tab) }
    var shownFindBar: FindBarView? { findBarFadingOut ? nil : pageBars.findBarIfMade.flatMap { $0.isHidden ? nil : $0 } }

    public func perform(_ command: BrowserChromeCommand) {
        switch command {
        case .focusAddressBar: addressBar.focus()
        case .findInPage: showFindBar()
        case .findNext: if let shown = shownFindBar { shown.findNext() } else { showFindBar() }
        case .findPrevious: if let shown = shownFindBar { shown.findPrevious() } else { showFindBar() }
        case .reload: addressBar.revert(); tab.reload()
        case .stop: tab.stop()
        case .goBack: addressBar.revert(); tab.goBack()
        case .goForward: addressBar.revert(); tab.goForward()
        case .zoomIn: tab.zoomIn(); siteZoom.userDidZoom()
        case .zoomOut: tab.zoomOut(); siteZoom.userDidZoom()
        case .resetZoom: tab.resetZoom(); siteZoom.userDidZoom()
        case .showDevTools: tab.showDevTools()
        }
    }

    /// The width the extension layout may use: the pane minus the trailing
    /// buttons. Buttons collapse into More, design mode and DevTools first, pinned ones last,
    /// while the omnibar would drop below its minimum with Forward shown and
    /// no extension button. `metrics` is the pass's ``toolbarMetrics``.
    func widthLeftByToolbarButtons(metrics: BrowserToolbarLayout.Metrics) -> CGFloat {
        // The toolbar's one button gap (``OmnibarStyle/buttonSpacing(scale:)``), between the omnibar and the trailing buttons too.
        let gap = metrics.navigationSpacing
        let roomy = BrowserToolbarLayout(visiblePinned: 0, showsForward: true)
        // Level 3 (pinned buttons fold into More too) only when the pinned set does not fit either.
        let level = (0...BrowserToolbarButton.maxCollapseLevel).first { candidate in
            let width = bounds.width - toolbarButtons.width(collapse: candidate, button: metrics.button, spacing: gap) - gap
            let address = BrowserToolbarLayout.addressWidth(width: width, layout: roomy, showsExtensions: extensionToolbar.isShowingExtensions,
                                                            metrics: metrics)
            return address >= metrics.minimumAddress
        } ?? BrowserToolbarButton.maxCollapseLevel
        toolbarButtons.setCollapse(level)
        return bounds.width - toolbarButtons.width(collapse: level, button: metrics.button, spacing: gap) - gap
    }
}
