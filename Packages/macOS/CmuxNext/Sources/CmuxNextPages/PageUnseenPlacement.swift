public import AppKit

/// Where a page tab's page lies in its view: across it, or the same size outside the window while its pane's paint
/// hold has it drawn unseen.
///
/// A pane that switches to a page that has not painted keeps the tab before it until the page's first frame (the
/// paint hold makes the incoming view clear). A Chromium page draws in a window of its own, which a clear ancestor
/// does not hide, so in place it was told hidden, and a hidden Chromium page draws no frame: the frame the hold waited
/// for could not come, and the tab before it stayed for the hold's whole limit, 500 ms, whatever the page took. For
/// the hold the page lies outside the window, at its size, told visible; the hold's end puts it back in the
/// transaction that shows it. A WebKit page draws under a clear view as it is, and stays in place.
@MainActor
public final class PageUnseenPlacement {
    /// How far outside the window the page lies (as a held chat page).
    public static let offset: CGFloat = -100_000
    /// The page lies outside the window for a hold.
    public private(set) var isUnseen = false
    private let sides: [NSLayoutConstraint]
    private weak var content: NSView?
    private weak var host: NSView?

    /// Places `content` across `host`: its leading and trailing edges on the host's.
    public init(_ content: NSView, in host: NSView) {
        self.content = content
        self.host = host
        sides = [content.leadingAnchor.constraint(equalTo: host.leadingAnchor), content.trailingAnchor.constraint(equalTo: host.trailingAnchor)]
        NSLayoutConstraint.activate(sides)
    }

    /// A hold made the host clear until its page painted. True when the page now draws out of sight: a Chromium page
    /// not there already, or a page whose Chromium page is still being made. A tab shown in the turn it was opened or
    /// reopened has none yet when its pane's hold asks: asked only of a page that existed, it stayed in place, the
    /// Chromium page arrived under the clear view and was told hidden, and the tab before it stayed for the hold's
    /// whole limit (journal of a bench twin, 2026-12-08, a Markdown tab reopened: `unseen=0`, an end at the limit with
    /// `painted=0`, its first frame a few refreshes later; once its page existed: `unseen=1`, an end the next refresh).
    public func drawUnseen() -> Bool {
        guard !isUnseen, (content as? PageWebView)?.isOnChromium == true else { return false }
        place(unseen: true)
        return true
    }

    /// The host lays out (a page's change of engine asks for it): a page out of sight whose Chromium page could not
    /// be made shows in WebKit, which draws under a clear view where it is, so it is back across its host now. The
    /// hold that asked finds it in place when it ends.
    public func layOutByEngine() {
        guard isUnseen, (content as? PageWebView)?.isOnChromium != true else { return }
        isUnseen = false
        for side in sides { side.constant = 0 }
        (content as? PageWebView)?.drawsWhileAway = false
    }

    /// The hold ended: the page is back across its host, in the caller's transaction.
    public func endUnseen() {
        guard isUnseen else { return }
        place(unseen: false)
    }

    private func place(unseen: Bool) {
        isUnseen = unseen
        for side in sides { side.constant = unseen ? Self.offset : 0 }
        host?.layoutSubtreeIfNeeded()
        // Out of sight it keeps drawing until the hold ends, not only until its first frame (`PageWebView.drawsAway`);
        // set once it lies there, so the page is told where it is now.
        (content as? PageWebView)?.drawsWhileAway = unseen
        (content as? PageWebView)?.chromiumWindowMoved()
    }
}
