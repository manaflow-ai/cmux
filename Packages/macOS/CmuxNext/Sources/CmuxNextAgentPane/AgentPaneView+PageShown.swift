public import AppKit
import CmuxNextPages
import CmuxNextWakeups

/// A picture of the chat that stands in under its pane (a relaunch's last frame) goes once the window shows the page,
/// not at the page's paint report. Chromium draws a relaunched chat's page in its own layer, which joins the window
/// only after the page reports its paint (the host view attaches, then moves in place): a picture cleared at the
/// report left frames of an empty pane before the chat (Leo, paraphrased: the loading after restarting is really bad;
/// 2026-11-30, frames 31 to 38 of a relaunch blank).
extension AgentPaneView {
    /// Runs `body` once, when the page has painted (``AgentPaneModel/whenPainted(_:)``) and the window shows it in
    /// place (``whenPageDrawsInPlace(limit:_:)``), or `limit` after the paint at the latest.
    package func whenPageShown(limit: Duration = .seconds(3), _ body: @escaping @MainActor () -> Void) {
        model.whenPainted { [weak self] in
            guard let self else { return body() }
            whenPageDrawsInPlace(limit: limit, body)
        }
    }

    /// Runs `body` once the page reports frames (an animation frame and a task, ``PageWebView/afterNextFrame(_:)``)
    /// begun while it lay where it shows: in a window, not hidden, not held away (``holdsPageAway``, a move's wait),
    /// inside the window, and, in Chromium, drawing in that window (``PageChromiumPage/drawsInWindow``). Two such
    /// frames in a row: the first can be the one Chromium hands the window as it attaches. At `limit` it runs all the
    /// same; at once for a page in WebKit (its frames draw in this view's own layer) or with no page.
    package func whenPageDrawsInPlace(limit: Duration = .seconds(3), _ body: @escaping @MainActor () -> Void) {
        guard let page, page.showsChromium else { return body() }
        let wait = PageShownWait(body)
        wait.deadline.schedule(after: limit) { @MainActor [wait] in wait.finish() }
        nextFrameInPlace(wait, counted: 0)
    }

    private func nextFrameInPlace(_ wait: PageShownWait, counted: Int) {
        guard !wait.done else { return }
        guard let page, page.showsChromium else { return wait.finish() }
        let inPlace = pageLiesInPlace
        page.afterNextFrame { [weak self, wait] in
            guard let self else { return wait.finish() }
            let shown = inPlace && pageLiesInPlace ? counted + 1 : 0
            if shown >= 2 { wait.finish() } else { nextFrameInPlace(wait, counted: shown) }
        }
    }

    /// Whether the page's frames reach the window where this pane shows it now (``whenPageDrawsInPlace(limit:_:)``).
    var pageLiesInPlace: Bool {
        guard let window, !isHiddenOrHasHiddenAncestor, !holdsPageAway, chromiumMove == nil, chromiumMoveWait == nil else { return false }
        let content = pageContent
        guard content.window === window else { return false }
        let rect = content.convert(content.bounds, to: nil)
        guard !rect.isEmpty, rect.intersects(CGRect(origin: .zero, size: window.frame.size)) else { return false }
        return page?.chromiumPage?.drawsInWindow ?? true
    }
}

/// One ``AgentPaneView/whenPageDrawsInPlace(limit:_:)``: its body runs once, at its frames or its deadline.
@MainActor
private final class PageShownWait {
    let deadline = DemandTimer(owner: "agentPane.pageShown.deadline")
    private var body: (@MainActor () -> Void)?
    var done: Bool { body == nil }

    init(_ body: @escaping @MainActor () -> Void) { self.body = body }

    func finish() {
        deadline.cancel()
        let run = body
        body = nil
        run?()
    }
}
