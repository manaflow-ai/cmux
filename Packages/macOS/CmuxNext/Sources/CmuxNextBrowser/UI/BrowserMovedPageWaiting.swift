/// A pane's view of a web tab, as the pane's paint hold asks it whether it can be shown yet. The App declares the
/// browser's view to be one, beside the hold's own protocol: that protocol is in a package this one does not see, and
/// these members are what it asks for.
///
/// A web tab whose page the app just moved into its pane's Chromium window has no frame there yet
/// (``CEFMovedPageFrames``): the pane keeps what it showed until the page drew. A page the app did not move waits for
/// nothing, and its pane shows it at once, as before.
@MainActor
public protocol BrowserMovedPageWaiting: AnyObject {
    /// The web tab the view shows.
    var tab: any BrowserTab { get }
}

extension BrowserMovedPageWaiting {
    /// Its tab's page changed Chromium window and has not drawn in the one it joined.
    public var awaitsFirstPaint: Bool { CEFMovedPageFrames.pending(of: tab) != nil }

    /// Runs `body` once that page drew there or its wait ended; now when nothing waits.
    public func whenFirstPainted(_ body: @escaping () -> Void) {
        guard let wait = CEFMovedPageFrames.pending(of: tab) else { return body() }
        wait.whenDrawn(body)
    }
}
