public import AppKit
public import CmuxNextPages
import CmuxNextWakeups
import QuartzCore
import WebKit

/// A web update or the live web loop reloads every open chat page in place (``WebBundleServedViews/reload(_:to:)``).
/// The reload showed: the page went blank, the loading state came, the composer drew again, in every chat a window
/// shows. Leo, 2026-11-22: "we need to have far more graceful reloads that appear to just be instantly gracefully
/// transitioned. my composer is ideally untouched as much as possible. likewise with my drafts. ... no shift, no
/// anything, just... ok now it changed. don't bother \"appearing to\" reload the whole thing. we can fake the
/// transition harder."
///
/// So a shown chat reloads under a picture of itself: the picture is taken, laid over the page, the page reloads under
/// it (its draft, attachments, scroll and focus come back by themselves, webSwap.ts), and the picture goes in one step
/// in the turn the new page reports it drew the chat as it stands. A page that reports only a partial frame shows
/// ``settleWithin`` after it; one that reports nothing shows after ``limit`` all the same.
extension AgentPaneView: WebReloadCovering {
    /// The longest the picture stays when the reloaded page never reports a frame (a hung or crashed web process).
    static let reloadCoverLimit: Duration = .seconds(2)
    /// How long the picture waits for the settled chat after the reloaded page drew a partial one.
    static let reloadCoverSettleWithin: Duration = .milliseconds(400)

    /// Nothing to hold: a chat out of sight, one never drawn (its loading state covers it), or one in Chromium,
    /// whose child window draws over any cover in this view.
    public var coversNextReload: Bool {
        reloadCover != nil || (window != nil && !isHiddenOrHasHiddenAncestor && model.hasPainted && !pageDrawsOverCovers
            && !holdsPageAway && !drawsUnseenForHold && pageContent.frame.width >= 1 && pageContent.frame.height >= 1)
    }

    public func reloadUnderCover(cause: PageReloadCause, _ reload: @escaping @MainActor () -> Void) {
        recordReload(cause, covered: coversNextReload)
        guard coversNextReload else { return reload() }
        if let cover = reloadCover {
            cover.reset(committedDocuments: documentCover.documents, limit: Self.reloadCoverLimit) { [weak self, weak cover] in if let self, let cover, reloadCover === cover { dropReloadCover() } }
            return reload()
        }
        // task-owner: one picture per covered reload; the reload runs when it ends, with the picture or without it
        Task { [weak self] in
            let image = await self?.snapshotPage()
            guard let self, window != nil, !isHiddenOrHasHiddenAncestor else { return reload() }
            if let cover = reloadCover {
                cover.reset(committedDocuments: documentCover.documents, limit: Self.reloadCoverLimit) { [weak self, weak cover] in if let self, let cover, reloadCover === cover { dropReloadCover() } }
                return reload()
            }
            guard let image else { return reload() }
            showReloadCover(image)
            reload()
        }
    }

    /// One `reload` ring line: who asked (``PageReloadCause``; `unknown` for a page's own), and whether a
    /// picture holds the chat through it.
    func recordReload(_ cause: PageReloadCause?, covered: Bool) {
        flickerLog?.record("reload", ["cause": cause?.rawValue ?? "unknown", "page": AgentPageFlickerLog.pageName(self),
                                      "engine": engineName, "covered": covered])
    }

    private func showReloadCover(_ image: NSImage) {
        let cover = AgentPaneReloadCover(image: image, frame: pageContent.frame, scale: window?.backingScaleFactor ?? 2, committedDocuments: documentCover.documents)
        reloadCover = cover
        let drop: @MainActor () -> Void = { [weak self, weak cover] in if let self, let cover, reloadCover === cover { dropReloadCover() } }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        addSubview(cover, positioned: .above, relativeTo: pageContent)
        CATransaction.commit()
        cover.reset(committedDocuments: documentCover.documents, limit: Self.reloadCoverLimit, drop: drop)
        model.reloadPaintWaiters.append { [weak self, weak cover] settled in
            guard let self, let cover, reloadCover === cover else { return }
            cover.handlePaint(settled: settled, documents: documentCover.documents, settleWithin: Self.reloadCoverSettleWithin,
                              afterNextFrame: { redraw.afterNextFrame($0) }, drop: drop)
        }
    }

    /// Takes the picture away in one step, showing the reloaded page under it.
    func dropReloadCover() {
        guard let cover = reloadCover else { return }
        reloadCover = nil
        model.reloadPaintWaiters.removeAll()
        cover.limit.cancel()
        cover.settle.cancel()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cover.removeFromSuperview()
        CATransaction.commit()
    }
}

/// The chat's picture held over its page while the page reloads (``AgentPaneView/reloadUnderCover(cause:_:)``). It takes no
/// clicks and says nothing to accessibility: the page under it is the chat.
final class AgentPaneReloadCover: NSView {
    /// Ends the hold when the reloaded page never reports a frame.
    let limit = DemandTimer(owner: "agentPane.reloadCover.limit")
    /// Ends the hold a short while after a partial frame, when the settled one does not come.
    let settle = DemandTimer(owner: "agentPane.reloadCover.settle")
    var sawPartialFrame = false
    /// Committed document count when this cover went up (or reset); only a newer document's paint ends it.
    var committedDocuments: Int

    init(image: NSImage, frame: NSRect, scale: CGFloat, committedDocuments: Int) {
        self.committedDocuments = committedDocuments
        super.init(frame: frame)
        wantsLayer = true
        AgentPagePicture.draw(image, at: nil, in: self, scale: scale)
        autoresizingMask = [.width, .height] // follows the pane through a resize during the hold
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Resets the commit gate, partial-frame settle timer, and upper-bound limit for a new or back-to-back reload.
    func reset(committedDocuments: Int, limit duration: Duration, drop: @escaping @MainActor () -> Void) {
        self.committedDocuments = committedDocuments
        sawPartialFrame = false
        settle.cancel()
        limit.schedule(after: duration) { @MainActor in drop() }
    }

    /// Ignores late paint reports from the outgoing document and drops once the newly committed document paints.
    func handlePaint(settled: Bool, documents: Int, settleWithin: Duration,
                     afterNextFrame: (@escaping () -> Void) -> Void, drop: @escaping @MainActor () -> Void) {
        guard documents > committedDocuments else { return }
        if settled {
            let committed = committedDocuments
            afterNextFrame { [weak self] in
                guard let self, committed == committedDocuments else { return }
                drop()
            }
        } else if !sawPartialFrame {
            sawPartialFrame = true
            settle.schedule(after: settleWithin) { @MainActor in drop() }
        }
    }
}
