public import AppKit
import CmuxNextPages
import CmuxNextWakeups

/// A picture of the chat that stands in under its pane (a relaunch's last frame) goes once the window shows the page,
/// not at the page's paint report. Chromium draws a relaunched chat's page in its own layer, which joins the window
/// only after the page reports its paint (the host view attaches, then moves in place): a picture cleared at the
/// report left frames of an empty pane before the chat (Leo, paraphrased: the loading after restarting is really bad;
/// 2026-11-30, frames 31 to 38 of a relaunch blank).
extension AgentPaneView {
    /// Wires a launch picture standing under this pane: holds Chromium off-screen until painted, raises opaque pictures
    /// on WebKit reveal (or clears see-through pictures atomically before live transparent content appears), and clears
    /// once the page shows. Returns the post-paint clear guard for the pane's launch-image deadline.
    public func attachLaunchPicture(in scope: NSView, newTab: Bool, rebuilt: Bool, limit: Duration, raise: @escaping @MainActor () -> Void, clear: @escaping @MainActor () -> Void) -> () -> Bool {
        let seeThrough = !Self.pageIsOpaque(newTab ? .newTabPage : .agentPane, in: scope)
        standOverPicture(); holdChromiumPageUntilPainted(rebuilt: rebuilt, beforeReveal: seeThrough ? clear : nil)
        whenPageShowsOverPicture { [weak self] in if seeThrough { if self?.holdsPageAway != true { clear() } } else { raise() } }
        return clearPictureWhenShown(limit: limit, clear)
    }

    /// Wires clearing of a launch picture once painted/revealed in place; returns whether the deadline may clear it.
    package func clearPictureWhenShown(limit: Duration, _ clear: @escaping @MainActor () -> Void) -> () -> Bool {
        let shown = PictureShown()
        loadingView.whenRevealed { [weak self] in PictureShown.handleReveal(self, limit: limit, clear) }
        whenPageShown(limit: limit) { shown.value = true; clear() }
        return { [weak self] in self.map { ($0.model.hasPainted || ($0.model.newTab != nil && $0.model.hasBootPainted)) && shown.value } ?? true }
    }

    /// Runs `body` once the page has painted and shows in place (or `limit` after paint at the latest).
    package func whenPageShown(limit: Duration = .seconds(3), _ body: @escaping @MainActor () -> Void) {
        (model.newTab != nil ? model.whenBootShowsOrPainted : model.whenPainted) { [weak self] in
            guard let self else { return body() }
            if isPageSeeThrough, !holdsPageAway { return body() }; whenPageDrawsInPlace(limit: limit, body)
        }
    }

    /// Runs `body` once the page presents in-place frames (2 consecutive in Chromium, 1 in WebKit) or at `limit`.
    package func whenPageDrawsInPlace(limit: Duration = .seconds(3), _ body: @escaping @MainActor () -> Void) {
        guard page != nil else { return body() }
        let wait = PageShownWait(body)
        wait.deadline.schedule(after: limit) { @MainActor [wait] in wait.finish() }
        nextFrameInPlace(wait, counted: 0)
    }

    private func nextFrameInPlace(_ wait: PageShownWait, counted: Int) {
        guard !wait.done else { return }
        guard let page else { return wait.finish() }
        guard pageLiesInPlace else {
            return wait.recheck.schedule(after: isHiddenOrHasHiddenAncestor || page.isDrawnAway ? .milliseconds(250) : .milliseconds(16)) { @MainActor [weak self, wait] in
                guard let self else { return wait.finish() }; nextFrameInPlace(wait, counted: 0)
            }
        }
        page.afterNextFrame { [weak self, wait] in
            guard let self else { return wait.finish() }
            let shown = pageLiesInPlace ? counted + 1 : 0
            if shown >= (page.showsChromium ? 2 : 1) { wait.finish() } else { nextFrameInPlace(wait, counted: shown) }
        }
    }

    /// Whether the page's frames reach the window where this pane shows it now (``whenPageDrawsInPlace(limit:_:)``).
    var pageLiesInPlace: Bool {
        guard let window, !isHiddenOrHasHiddenAncestor, !holdsPageAway, chromiumMove == nil, chromiumMoveWait == nil else { return false }
        let content = pageContent
        guard content.window === window, content.alphaValue > 0, loadingView.superview == nil else { return false }
        let rect = content.convert(content.bounds, to: nil)
        guard !rect.isEmpty, rect.intersects(CGRect(origin: .zero, size: window.frame.size)) else { return false }
        return page?.chromiumPage?.drawsInWindow ?? true
    }
}

/// One ``AgentPaneView/whenPageDrawsInPlace(limit:_:)``: its body runs once, at its frames or its deadline.
@MainActor
private final class PageShownWait {
    let deadline = DemandTimer(owner: "agentPane.pageShown.deadline")
    let recheck = DemandTimer(owner: "agentPane.pageShown.recheck")
    private var body: (@MainActor () -> Void)?
    var done: Bool { body == nil }

    init(_ body: @escaping @MainActor () -> Void) { self.body = body }

    func finish() {
        deadline.cancel()
        recheck.cancel()
        let run = body
        body = nil
        run?()
    }

}

/// Whether the page under a picture showed (``AgentPaneView/clearPictureWhenShown(limit:_:)``).
@MainActor
private final class PictureShown {
    var value = false

    /// Only clear from a loading-cover reveal once the page painted or the cover explicitly left;
    /// an unmounted cover before `beginLoadingState` must wait for `whenPageShown` so `limit` cannot
    /// drop the cached picture while the page is still unpainted.
    static func handleReveal(_ view: AgentPaneView?, limit: Duration, _ clear: @escaping @MainActor () -> Void) {
        guard let view else { return clear() }
        let painted = view.model.hasPainted || (view.model.newTab != nil && view.model.hasBootPainted)
        guard painted || view.loadingView.leftFading != nil else { return }
        if view.isPageSeeThrough, !view.holdsPageAway { return clear() }
        view.whenPageDrawsInPlace(limit: limit, clear)
    }
}

/// Policy and size matching for launch images standing in for agent panes while they restore or defer.
public struct AgentPaneLaunchImagePolicy {
    public init() {}
    /// Bounded fallback for a launch image standing in for a deferred or restoring agent pane whose
    /// live view has not attached yet: outlasts daemon/session restart so the cached view never
    /// vanishes at the 3 s post-paint limit, while still clearing if no view ever materializes.
    public static let deferredLimit: Duration = .seconds(30)

    /// Acceptable host sizes for a launch image: the host size when installed, the image size,
    /// and (when present) the target `paneSize` of a sub-rect capture under a native row so growing
    /// the host to `paneSize` when the chat joins the tab row keeps the cached picture intact.
    public static func acceptedSizes(host: CGSize, image: CGSize, pane: CGSize?) -> [CGSize] {
        var sizes = [host, image]
        if let pane, pane != .zero { sizes.append(pane) }
        return sizes
    }
}
