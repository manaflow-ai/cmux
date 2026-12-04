import AppKit
public import CmuxNextAgentPane
import CmuxNextCloudUI
import CmuxNextDesign
import CmuxNextPages
import CmuxNextTabs
import CmuxNextWakeups

/// One that painted and is shown again waits for its frame at the size it
/// shows at (`AgentPageRedraw`, a moved Chromium page: `AgentPaneView.movedPageWaits`).
extension AgentPaneView: PaneFirstPaintGated {
    public var awaitsFirstPaint: Bool { !model.hasPainted || redraw.awaits(self) || movedPageWaits }

    public func whenFirstPainted(_ body: @escaping () -> Void) {
        guard model.hasPainted else { return model.whenPainted(body) }
        // It may answer from this view's own layout(): the hold ends once the window's pass is done.
        whenDrawnAtItsSize { [weak self] in
            if let window = self?.window as? ShellWindow { window.afterLayoutPass(body) } else { body() }
        }
    }
}

/// A page tab: transparent until its document paints, like an agent page
/// (no-flicker audit). Content that is not a page has nothing to wait for.
extension InternalPageView: PaneFirstPaintGated {
    public var awaitsFirstPaint: Bool { (content as? PageWebView).map { !$0.hasPainted } ?? false }

    public func whenFirstPainted(_ body: @escaping () -> Void) {
        guard let page = content as? PageWebView else { return body() }
        page.whenPainted(body)
    }
}

/// The Cloud progress page in a window's content area: transparent until it paints, like a page tab.
extension CloudProgressHost: PaneFirstPaintGated {}

extension PaneContentView {
    /// Re-applies page visibility after an outer alpha hold is released (for example, launch
    /// reveal). Chromium lives in a child window and does not observe that alpha transition.
    func refreshChromiumVisibility() {
        guard let content else { return }
        PageWebView.syncChromiumVisibility(in: content)
    }

    var keptView: NSView? { paintHold.kept.flatMap { $0.superview === contentHost ? $0 : nil } } // what a hold keeps on screen here
    /// Whether ``show(_:)`` of `view` keeps what shows until it paints; the strip's cell then waits for the hold's end too.
    func holdsForPaint(_ view: NSView?) -> Bool { !isBandActive && PanePaintHold.holds(view, replacing: keptView ?? content.flatMap { $0.superview === contentHost ? $0 : nil }) }
    /// `incoming` stays invisible until it paints; `outgoing` and the strip's cells stay shown until then (cx-f6i7: a strip that hides stays, `outgoing` keeps its place under it).
    /// The end syncs the strip with its content only while it selects `tab` (`incoming`'s); another selection (a second cold Cmd-T) keeps both until its show.
    func beginPaintHold(outgoing: NSView, incoming: NSView, tab: String? = nil) {
        if hidesStrip, !stripView.isHidden, !isBandActive, outgoing.frame.height > 0 {
            holdKeepsStrip = true
            // The host is not flipped: a fixed height on the strip's far side.
            outgoing.autoresizingMask = barPosition == .top ? [.width, .maxYMargin] : [.width, .minYMargin]
        }
        paintHoldTab = tab.map(TabID.init); let owns = { [weak self] in self.map { $0.paintHoldTab == nil || $0.stripView.model.selectedID == $0.paintHoldTab } ?? true }; paintHold.begin(outgoing: outgoing, incoming: incoming, in: contentHost, keepingPlaceIn: holdKeepsStrip ? nil : self, release: { [weak self] outgoing in
            guard let self, outgoing.superview === contentHost, outgoing !== content else { return }
            retire(outgoing)
            (outgoing as? PaneContentChrome)?.onPaneHeaderHeightChange = nil
        }, ended: { [weak self] in
            // The strip (its cell for the shown tab too), ring and corners change with the swap, in its transaction.
            guard let self else { return }
            if stripView.window != nil { stripView.syncFromModel(withContent: owns()) }; BenchSpans.mark((content as? AgentPaneView)?.model.hasPainted == false ? "pane.holdEnd.unpainted" : "pane.holdEnd.painted")
            let keptStrip = holdKeepsStrip; holdKeepsStrip = false
            refreshContentFrame()
            refreshNativeToolOwner()
            guard keptStrip else { return }
            needsLayout = true
            layoutSubtreeIfNeeded()
        }, defersEnd: { !owns() }) // another selected tab: its show ends or hands off this hold, not this page's paint
    }

    /// The strip's drawn height: while a hold keeps it after it hid, its
    /// shown height (the content already takes its place, unseen).
    var shownStripHeight: CGFloat {
        guard holdKeepsStrip, paintHold.kept != nil else { return stripHeight }
        return PaneChromeMetrics.current.resolvedStripHeight(scale: window?.backingScaleFactor ?? 2)
    }

    /// Ends the hold: the outgoing view goes and the incoming one shows, in one frame.
    func endPaintHold() {
        paintHold.end()
    }
}
