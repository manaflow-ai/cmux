/// A pane's view of a web tab, as the pane's paint hold asks it whether it can be shown yet. The App declares the
/// browser's view to be one, beside the hold's own protocol: that protocol is in a package this one does not see, and
/// these members are what it asks for.
///
/// Two web tabs have nothing to show in a pane yet, and the pane keeps what it showed until they have. A tab whose
/// page the app just moved into its pane's Chromium window has no frame there (``CEFMovedPageFrames``). A tab that no
/// pane shows and whose document is still on its way, as one a New Tab page's Return made for its address, has no
/// page area of its own (``CEFPageAreaFrames``). Any other page waits for nothing, and its pane shows it at once.
@MainActor
public protocol BrowserMovedPageWaiting: AnyObject {
    /// The web tab the view shows.
    var tab: any BrowserTab { get }
}

extension BrowserMovedPageWaiting {
    /// Its tab's page changed Chromium window and has not drawn in the one it joined. Such a page drew nowhere it
    /// can be seen, so a workspace's first frame waits for it too (the hold's `neverPainted`); a page whose document
    /// is on its way is waited for by its pane alone.
    public var awaitsMovedPage: Bool { CEFMovedPageFrames.pending(of: tab) != nil }

    /// A pane that shows the view now shows nothing of its page: ``awaitsMovedPage``, or no pane shows the tab and
    /// its document does not own its page area yet.
    public var awaitsFirstPaint: Bool { awaitsMovedPage || CEFPageAreaFrames.isAwaited(for: tab) }

    /// Runs `body` once the moved page drew, or the tab's document owns its page area, or that wait ended; now when
    /// nothing waits.
    public func whenFirstPainted(_ body: @escaping () -> Void) {
        if let wait = CEFMovedPageFrames.pending(of: tab) { return wait.whenDrawn(body) }
        CEFPageAreaFrames.whenOwned(tab, body)
    }
}
