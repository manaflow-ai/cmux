import Foundation

/// The omnibar's address and the end of an edit for the tab.
extension BrowserChromeView {
    /// The address the omnibar shows for `state`: the page's URL, or the
    /// address that failed to load while its error page shows. Chrome keeps
    /// the failed address in the omnibox (the error page commits it), so
    /// the bar never names the previous page over an error for another
    /// one; WebKit moves its URL back to the old page when a load fails.
    nonisolated static func omnibarURL(for state: BrowserTabState) -> URL? {
        if state.processExit == nil, let failing = state.loadError?.failingURL { return failing }
        return state.url
    }

    /// Ends the omnibar's edit before the pane shows another tab (`AddressBarView.endEditingForTabSwitch`).
    ///
    /// A tab with no address (a blank tab, or the New Tab page) that CLOSED with its card of recent pages open, onto
    /// another such tab of this chrome, keeps that
    /// card on screen (`OmnibarKeptCard`): the next tab's bar takes the keyboard and asks for the same kind of rows a
    /// few frames later, and they replace the old ones in place. Before, the card left with the closed tab and a new
    /// one faded in, on every such close. Any other switch takes the card away at once, as before.
    ///
    /// - Parameter next: The tab the pane shows next when the tab that leaves closed; nil for a plain switch.
    /// - Returns: Whether the card stays.
    @discardableResult
    public func endOmnibarEditing(closingOnto next: BrowserEntry? = nil) -> Bool {
        let bar = addressBar, leaving = bar.state
        let open = bar.keptCard.isKept || (leaving.isPopupOpen && leaving.isZeroPrefix && leaving.keyword == nil)
        let keeps = open && bar.panel.isVisible && leaving.permanentText.isEmpty && !isOmnibarHidden && next.map { restsBlank($0) } == true
        if keeps { bar.keptCard.begin(focused: leaving.hasFocus) } else { bar.keptCard.drop() }
        bar.endEditingForTabSwitch()
        return keeps
    }

    /// Whether `next`'s omnibar shows here with no address (a blank tab, or the New Tab page) and no typed text: what
    /// `bind(_:state:)` restores for it.
    private func restsBlank(_ next: BrowserEntry) -> Bool {
        let resting = next.state.omnibar ?? OmnibarState(pageURL: next.effectiveURL)
        return resting.permanentText.isEmpty && resting.retainedText == nil && !next.state.isOmnibarHidden
            && (next.state.chrome == nil || next.state.chrome === self)
    }

    /// What an omnibar boundary loads: a commit loads here, another
    /// disposition opens elsewhere, Enter in a keyword session gives the
    /// extension the text.
    func performOmnibarEnd(_ event: OmnibarEvent) {
        let provider = tab as? any BrowserOmniboxKeywordProviding
        switch event {
        case .didEndEditing(.commit(let url)):
            // The person's own navigation replaces the address the page slept on.
            wakingAddress = nil
            loads.httpsFallback.committed(url)
            if loadOverride?(url) == true { return }
            onTypedCommit?()
            tab.load(url)
        case .didEndEditing(.open(let url, let disposition)):
            onOpenURL.map { $0(url, disposition) } ?? tab.load(url)
        case .didOpenInBackground(let url):
            onOpenURL.map { $0(url, .newBackgroundTab) } ?? tab.load(url)
        case .didEndEditing(.keyword(let extensionID, let text, let disposition)):
            provider?.omniboxKeywordEntered(extensionID, text: text, disposition: disposition)
        case .didEnterKeywordInBackground(let extensionID, let text):
            provider?.omniboxKeywordEntered(extensionID, text: text, disposition: .newBackgroundTab)
        case .didEndEditing(.cmuxLink(let text, let background)):
            addressBar.suggestionEngine.openCmuxLink(text, background)
        case .didEndEditing(.switchToTab(let key)):
            addressBar.suggestionEngine.revealTab(key)
        case .didBeginEditing, .didEndEditing(.cancel), .didEndEditing(.blur):
            break
        }
    }
}
