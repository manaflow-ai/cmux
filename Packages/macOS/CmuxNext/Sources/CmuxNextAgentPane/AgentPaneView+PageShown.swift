public import AppKit
import CmuxNextPages
import CmuxNextWakeups

/// A picture of the chat that stands in under its pane (a relaunch's last frame) goes once the window shows the page,
/// not at the page's paint report. Chromium draws a relaunched chat's page in its own layer, which joins the window
/// only after the page reports its paint (the host view attaches, then moves in place): a picture cleared at the
/// report left frames of an empty pane before the chat (Leo, paraphrased: the loading after restarting is really bad;
/// 2026-11-30, frames 31 to 38 of a relaunch blank).
extension AgentPaneView {
    /// Wires the clearing of a picture of this chat that stands in under its pane (a relaunch's last frame): `clear`
    /// runs once the page painted and shows in place (``whenPageShown(limit:_:)``), or once its loading state left
    /// (``AgentPaneLoadingView/whenRevealed(_:)``, a page that never reported) and its frames show in place. Answers
    /// whether the picture's own limit may take it now: only once the page showed.
    package func clearPictureWhenShown(limit: Duration, _ clear: @escaping @MainActor () -> Void) -> () -> Bool {
        let shown = PictureShown()
        loadingView.whenRevealed { [weak self] in
            PictureShown.handleReveal(self, limit: limit, clear)
        }
        whenPageShown(limit: limit) {
            shown.value = true
            clear()
        }
        return { [weak self] in self.map { ($0.model.hasPainted || ($0.model.newTab != nil && $0.model.hasBootPainted)) && shown.value } ?? true }
    }

    /// Runs `body` once, when the page has painted (``AgentPaneModel/whenPainted(_:)``) and the window shows it in
    /// place (``whenPageDrawsInPlace(limit:_:)``), or `limit` after the paint at the latest.
    package func whenPageShown(limit: Duration = .seconds(3), _ body: @escaping @MainActor () -> Void) {
        (model.newTab != nil ? model.whenBootShowsOrPainted : model.whenPainted) { [weak self] in
            guard let self else { return body() }
            if AgentPaneLaunchImagePolicy.isSeeThrough(self), !holdsPageAway { return body() }; whenPageDrawsInPlace(limit: limit, body)
        }
    }

    /// Runs `body` once the page reports frames (an animation frame and a task, ``PageWebView/afterNextFrame(_:)``;
    /// in WebKit, its presentation too) begun while it lay where it shows: in a window, not hidden, not held away
    /// (``holdsPageAway``, a move's wait), revealed (its loading state left, its fade done), inside the window, and, in
    /// Chromium, drawing in that window (``PageChromiumPage/drawsInWindow``). In Chromium two such frames in a row: the
    /// first can be the one it hands the window as it attaches. At `limit` it runs all the same; at once with no page.
    /// WebKit waits too: a relaunched chat's WebKit page reported its paint at alpha 0, under its loading state, and
    /// the picture going then left 3 to 4 frames of the bare ground (2026-11-30, cmux#68720's frames).
    package func whenPageDrawsInPlace(limit: Duration = .seconds(3), _ body: @escaping @MainActor () -> Void) {
        guard page != nil else { return body() }
        let wait = PageShownWait(body)
        wait.deadline.schedule(after: limit) { @MainActor [wait] in wait.finish() }
        nextFrameInPlace(wait, counted: 0)
    }

    private func nextFrameInPlace(_ wait: PageShownWait, counted: Int) {
        guard !wait.done else { return }
        guard let page else { return wait.finish() }
        // Out of place it draws no frame that counts, and a WebKit page at alpha 0 may draw none at all: a frame asked
        // for then never came, and the page that showed after it was never counted (cmux#68720's hold step). Look again
        // a frame later, and ask the page for frames only once it lies in place.
        guard pageLiesInPlace else {
            return wait.recheck.schedule(after: isHiddenOrHasHiddenAncestor || page.isDrawnAway ? .milliseconds(250) : .milliseconds(16)) { @MainActor [weak self, wait] in
                guard let self else { return wait.finish() }
                nextFrameInPlace(wait, counted: 0)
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
        if AgentPaneLaunchImagePolicy.isSeeThrough(view), !view.holdsPageAway { return clear() }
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

    /// Whether `view` (or `scope` before `view` mounts) has a transparent wallpaper/glass page background.
    @MainActor public static func isSeeThrough(_ view: AgentPaneView) -> Bool {
        !AgentPaneView.pageIsOpaque(view.surfaceKind, in: view)
    }

    /// Wires a launch picture standing under `view`: holds Chromium off-screen until painted, raises opaque
    /// pictures on WebKit reveal (or clears see-through pictures atomically before live transparent content appears),
    /// and clears once the page shows. Returns the post-paint clear guard for the pane's launch-image deadline.
    @MainActor public static func attachLaunchPicture(
        to view: AgentPaneView, in scope: NSView, newTab: Bool, rebuilt: Bool, limit: Duration,
        raise: @escaping @MainActor () -> Void, clear: @escaping @MainActor () -> Void
    ) -> () -> Bool {
        let seeThrough = !AgentPaneView.pageIsOpaque(newTab ? .newTabPage : .agentPane, in: scope)
        view.standOverPicture()
        view.holdChromiumPageUntilPainted(rebuilt: rebuilt, beforeReveal: seeThrough ? clear : nil)
        view.whenPageShowsOverPicture { [weak view] in
            if seeThrough { if view?.holdsPageAway != true { clear() } } else { raise() }
        }
        return view.clearPictureWhenShown(limit: limit, clear)
    }
}
