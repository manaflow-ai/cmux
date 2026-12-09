public import AppKit

/// A ``DrawnParkable`` whose page is one `PageWebView` (an internal page: Settings, Markdown, a file viewer): it names its
/// page and the rest follows. HYPOTHESIS from code reading, not measured here: such a page in Chromium drops its frame
/// when its pane hides it, as a chat did (`PageWebView+DrawnAway`: 0.5 to 1.25 s blank on the switch back; Leo,
/// 2026-11-22, ask-5c771af51e: "constant rerenders on every page still").
@MainActor
public protocol DrawnWebParkable: DrawnParkable {
    var drawnWebPage: PageWebView? { get }
}

extension DrawnWebParkable {
    public var keepsDrawnNow: Bool { drawnWebPage.map { $0.showsChromium && $0.hasPainted } ?? false }

    public func parkedAway() {
        guard let page = drawnWebPage else { return }
        page.setDrawnAway(true)
        PageWebView.syncChromiumVisibility(in: page)
        page.chromiumWindowMoved()
    }

    public func parkedBack() { drawnWebPage?.setDrawnAway(false) }
    public func placeAfterDrawnPark() {}

    /// The view is in its pane at its frame: the page's child window follows it.
    public func shownAfterDrawnPark() {
        layoutSubtreeIfNeeded()
        drawnWebPage?.chromiumWindowMoved()
    }

    /// ``PageWebView/clearAreaSnapshot()``, not ``PageWebView/snapshot()``: Chromium's snapshot is a JPEG with no alpha, so
    /// over a see-through window the page's clear areas came out black and the switch back showed a black page under
    /// the one drawing clear over it (the class of cmux#58354, Cmd-R in a chat).
    public func drawnPicture() async -> NSImage? { await drawnWebPage?.clearAreaSnapshot() }

    /// The page's web contents in this view. The picture is the page's, not the view's: under a bar of the view's own
    /// (a Markdown tab's row) it drew at the pane's top, so the switch back showed the page's first row on the bar's
    /// line for a frame (film of a bench build, 2026-12-08). A Chromium page's contents start one point under the
    /// page view's top (``PageWebView/chromiumFrameBand``).
    public var drawnPictureArea: CGRect? {
        guard let page = drawnWebPage else { return nil }
        let frame = convert(page.bounds, from: page)
        let band = page.showsChromium ? PageWebView.chromiumFrameBand : 0
        let top = (isFlipped ? frame.minY - bounds.minY : bounds.maxY - frame.maxY) + band
        let area = CGRect(x: frame.minX - bounds.minX, y: top, width: frame.width, height: max(0, frame.height - band))
        return area.origin == .zero ? nil : area
    }
    public func standOverDrawnPicture() {}
    public func drawnPictureWent() {}

    public func afterDrawnFrame(_ run: @escaping @MainActor () -> Void) {
        guard let page = drawnWebPage else { return run() }
        page.afterNextFrame { run() }
    }
}
