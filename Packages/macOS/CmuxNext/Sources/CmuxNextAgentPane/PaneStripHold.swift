public import AppKit
import CmuxNextPages
import CmuxNextWakeups

/// A new pane whose first content is a page that has not painted keeps its tab strip and the page
/// invisible: the tab and its page show in one frame, never one first. Settings from Home's dock
/// (2026-11-16) showed its tab in a new column about 150-190 ms before its page drew; with the tab
/// held, the reclaimed page's stale render showed alone. A new pane has no outgoing view for
/// PanePaintHold to keep. A page that never reports its first frame shows after ``limit``.
///
/// Only a new pane: one that showed content before has its strip on screen. A close of the shown tab leaves such a
/// pane with no content before its next tab shows, and that read as a new pane: Cmd-W onto a Markdown tab that had
/// not drawn yet took the strip away with the page, the whole pane, for about 13 refreshes (recording, 2026-12-07),
/// where a browser or chat tab kept its strip. So the hold remembers that its pane showed content.
@MainActor
public final class PaneStripHold {
    /// The longest a tab waits for its page.
    public static let limit: Duration = .milliseconds(250)

    private weak var strip: NSView?
    private weak var page: NSView?
    private var token: UInt64 = 0
    private let deadline: DemandTimer
    /// The pane showed content before: its strip is on screen, and a hold would take it away.
    private var hasShownContent = false

    public init(owner: String) {
        deadline = DemandTimer(owner: owner)
    }

    /// Whether the strip waits for its page now.
    public var holding: Bool { strip != nil }

    /// The pane shows `view`: a hold for another view ends. When `first` (the pane holds no content now), the pane
    /// showed none before either (a new pane) and `view` waits for its first frame, `strip` stays invisible until it
    /// painted or ``limit`` passed; `view` with it. A strip already invisible (the launch reveal holds it) is left to its holder.
    public func follow(_ view: NSView?, strip: NSView, first: Bool) {
        if page !== view { end() }
        let isNewPane = !hasShownContent
        if view != nil { hasShownContent = true }
        guard first, isNewPane, !holding, let view, let gated = view as? PaneFirstPaintGated, gated.awaitsFirstPaint,
              strip.alphaValue > 0 else { return }
        token &+= 1
        let token = token
        self.strip = strip
        page = view
        strip.alphaValue = 0
        view.alphaValue = 0
        PageWebView.syncChromiumVisibility(in: view)
        gated.whenFirstPainted { [weak self] in self?.end(token) }
        deadline.schedule(after: Self.limit) { @MainActor [weak self] in self?.end(token) }
    }

    /// Ends the hold (only hold `token`, when given): the strip shows, in the page's frame.
    public func end(_ token: UInt64? = nil) {
        guard let strip, token == nil || self.token == token else { return }
        let page = page
        self.strip = nil
        self.page = nil
        deadline.cancel()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        strip.alphaValue = 1
        page?.alphaValue = 1
        CATransaction.commit()
        if let page { PageWebView.syncChromiumVisibility(in: page) }
    }
}
