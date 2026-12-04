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
        dropsPictureBelow = clear
        // A New Tab page's picture shows a composer that works. Over a page that has not drawn its own by
        // ``newTabPictureLimit`` (its composer's report never came: a stalled font or script, an error it does not say),
        // the picture goes and the pane shows the loading state: before, it stayed until the give-up, about 8 s.
        if model.newTab != nil {
            shown.limit.schedule(after: Self.newTabPictureLimit) { @MainActor [weak self] in
                guard let self, !model.hasPainted else { return }
                dropPictureBelow(showsLoading: true)
            }
        }
        loadingView.whenRevealed { [weak self] in
            guard let self else { return clear() }
            whenPageDrawsInPlace(limit: limit, clear)
        }
        whenPageShown(limit: limit) {
            shown.value = true
            clear()
        }
        return { [weak self] in self.map { $0.model.hasPainted && shown.value } ?? true }
    }

    /// How long a New Tab page's picture stands in for a page that has not reported its composer drawn
    /// (``clearPictureWhenShown(limit:_:)``). A cold page's composer drew 300 ms to 1.3 s after Cmd-T on build v4.
    static let newTabPictureLimit: Duration = .seconds(2)

    /// Runs `body` once, when the page has painted (``AgentPaneModel/whenPainted(_:)``) and the window shows it in
    /// place (``whenPageDrawsInPlace(limit:_:)``), or `limit` after the paint at the latest.
    package func whenPageShown(limit: Duration = .seconds(3), _ body: @escaping @MainActor () -> Void) {
        model.whenPainted { [weak self] in
            guard let self else { return body() }
            whenPageDrawsInPlace(limit: limit, body)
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
            return wait.recheck.schedule(after: .milliseconds(16)) { @MainActor [weak self, wait] in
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

    /// The page gave up on its first frame (``armPaintGiveUp()``) or keeps ending (``showCrashNotice()``): the picture
    /// under it goes. That picture shows a page that works (a New Tab page's composer and chips, a chat): over a page that
    /// never draws, it took clicks and keys for nothing and had no end (2026-12-04 review: after the give-up the cover
    /// waited for a document paint that never came). `showsLoading`: the pane shows the loading state in its place (a
    /// New Tab page's ground has none of its own; a chat's shows it when its picture goes).
    func dropPictureBelow(showsLoading: Bool) {
        let drop = dropsPictureBelow
        dropsPictureBelow = nil
        drop?()
        if showsLoading, !model.hasPainted { showsLoadingState = true }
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

/// A window that runs work after its current layout pass (now when none runs): for a view that must ask an ancestor for
/// another layout from inside its own `layout()`.
@MainActor
public protocol LayoutPassDeferring: NSWindow {
    func afterLayoutPass(_ block: @escaping () -> Void)
}

/// What a pane's paint hold asks of an agent page. One that painted and is shown again waits for its frame at the size
/// it shows at (``AgentPageRedraw``, a moved Chromium page: ``movedPageWaits``).
extension AgentPaneView: PaneFirstPaintGated {
    public var awaitsFirstPaint: Bool { !model.hasPainted || redraw.awaits(self) || movedPageWaits }

    public func whenFirstPainted(_ body: @escaping () -> Void) {
        guard model.hasPainted else { return model.whenPainted(body) }
        // It may answer from this view's own layout(): the hold ends once the window's pass is done.
        whenDrawnAtItsSize { [weak self] in
            if let window = self?.window as? any LayoutPassDeferring { window.afterLayoutPass(body) } else { body() }
        }
    }

    /// Its page drew no frame yet (``PaneFirstPaintGated/neverPainted``); a redraw at a new size is not this.
    public var neverPainted: Bool { !model.hasPainted }
    /// A hold's short limit passed before it painted: its pane draws its picture under it (``drawsLastPage``), true when
    /// one shows. False for a chat with none (a brand-new one): the hold keeps what it showed for it.
    public func standInUntilPainted() -> Bool {
        model.hasPainted || drawsLastPage?() == true
    }
    /// A New Tab page that never painted, with the last New Tab page's picture (its own clear areas clear, Chromium's too)
    /// under it in its pane now: the picture is that page, so the pane shows it at once, with the tab's cell, and the page
    /// replaces it at its first frame (``holdChromiumPageUntilPainted(rebuilt:)``). A chat's picture is an older moment of
    /// it: a chat keeps the hold, and its picture shows only at the hold's limit.
    public var standsInAtOnce: Bool { model.newTab != nil && !model.hasPainted && drawsLastPage?() == true }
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
    /// ``AgentPaneView/newTabPictureLimit``'s deadline.
    let limit = DemandTimer(owner: "agentPane.newTabPicture.limit")
}
