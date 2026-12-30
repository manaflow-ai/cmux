import AppKit
public import CmuxNextAgentPane
import CmuxNextCloudUI
import CmuxNextDesign
import CmuxNextPages
public import CmuxNextTerminal
import CmuxNextWakeups

/// AgentPaneView's gate is in its own module (AgentPaneView+FirstPaintGated.swift); the shell window runs its blocks
/// after the layout pass.
extension ShellWindow: AfterLayoutPassScheduling {}

/// A page tab: transparent until its document paints, like an agent page
/// (no-flicker audit). Content that is not a page has nothing to wait for, and neither has a tab that came back and stands in for its page (`PageUnseenPlacement.standIn`).
extension InternalPageView: PaneFirstPaintGated, PanePaintHoldPagePlacing {
    public var awaitsFirstPaint: Bool { (content as? PageWebView).map { !$0.hasPainted && !pagePlacement.standsIn } ?? false }

    public func whenFirstPainted(_ body: @escaping () -> Void) {
        guard let page = content as? PageWebView else { return body() }
        page.whenPainted(body)
    }
}

/// Zero-copy reveal gate for a terminal whose target size/scale changed or whose volatile IOSurface
/// was purged while parked: holds the outgoing tab up to 100 ms (0 ms when unchanged) while keyboard
/// focus and keystrokes go straight to the incoming terminal.
extension TerminalHostView: PaneFirstPaintGated {
    public var awaitsFirstPaint: Bool { awaitsRevealPaint }
    public var neverPainted: Bool { false }
    public var paintHoldLimit: Duration? { .milliseconds(100) }
    public func whenFirstPainted(_ body: @escaping () -> Void) { whenRevealPainted(body) }
}

extension PaneContentView {
    /// Re-applies page visibility after an outer alpha hold is released (for example, launch
    /// reveal). Chromium lives in a child window and does not observe that alpha transition.
    func refreshChromiumVisibility() {
        guard let content else { return }
        PageWebView.syncChromiumVisibility(in: content)
    }

    /// `incoming` stays invisible until it paints; `outgoing` stays shown until then.
    /// A strip that hides with this swap stays, and `outgoing` keeps its place under it: the pane changes in
    /// one frame, when the swap shows (cx-f6i7).
    func beginPaintHold(outgoing: NSView, incoming: NSView) {
        if hidesStrip, !stripView.isHidden, !isBandActive, outgoing.frame.height > 0 {
            holdKeepsStrip = true
            // The host is not flipped: a fixed height on the strip's far side.
            outgoing.autoresizingMask = barPosition == .top ? [.width, .maxYMargin] : [.width, .minYMargin]
        }
        paintHold.begin(outgoing: outgoing, incoming: incoming, in: contentHost, keepingPlaceIn: holdKeepsStrip ? nil : self, release: { [weak self] outgoing in
            guard let self, outgoing.superview === contentHost, outgoing !== content else { return }
            retire(outgoing)
            (outgoing as? PaneContentChrome)?.onPaneHeaderHeightChange = nil
        }, ended: { [weak self] in
            // The strip, ring and corners change with the swap, in its transaction.
            guard let self else { return }
            let keptStrip = holdKeepsStrip
            holdKeepsStrip = false
            paintHold.retireOrphans(in: contentHost, keeping: content, eligible: { $0 is PaneParkableContent }) { retire($0) }; refreshContentFrame()
            refreshNativeToolOwner()
            syncStripSiteChrome()
            guard keptStrip || OmnibarPlacement.current != .separate else { return } // a field in the tab row stayed the kept view's until now (`OmnibarPlacement`): the incoming view's takes it
            needsLayout = true
            layoutSubtreeIfNeeded()
        })
    }

    /// The strip's drawn height: while a hold keeps it after it hid, its
    /// shown height (the content already takes its place, unseen).
    var shownStripHeight: CGFloat {
        guard holdKeepsStrip, paintHold.kept != nil else { return stripHeight }
        return PaneChromeMetrics.current.resolvedStripHeight(scale: targetBackingScale)
    }

    /// Ends the hold: the outgoing view goes and the incoming one shows, in one frame.
    func endPaintHold() { paintHold.end() }
    func resolvePaintHoldOnSwap(holds: Bool, kept: NSView?, view: NSView?) -> Bool {
        if !holds, kept != nil, holdKeepsStrip { holdKeepsStrip = false; needsLayout = true }
        return paintHold.resolveSwap(holds: holds, kept: kept, target: view) { [weak self] in guard let self, $0.superview === contentHost, $0 !== content else { return }; retire($0); ($0 as? PaneContentChrome)?.onPaneHeaderHeightChange = nil }
    }
}
