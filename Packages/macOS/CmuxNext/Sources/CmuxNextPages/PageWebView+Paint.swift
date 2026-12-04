import CmuxNextWakeups
import Foundation

extension PageWebView {
    /// Runs `body` once the current document has painted its first frame
    /// (``PagePaintProbe``), now if it has. A pane keeps its outgoing content
    /// until then (no-flicker audit).
    public func whenPainted(_ body: @escaping () -> Void) {
        if hasPainted { body() } else { paintWaiters.append(body) }
    }
}

#if DEBUG || CMUX_BENCH_HOOKS
extension PageWebView {
    /// A ``ChatOpenTrace`` mark of this page, when it is an agent chat's page.
    func traceMark(_ mark: ChatOpenTrace.Mark) {
        guard ChatOpenTrace.shared.isArmed, descriptor.id == ChatOpenTrace.agentPageID else { return }
        ChatOpenTrace.shared.mark(mark, page: self)
    }

    /// The page in a pane was told visible after it was hidden (an adopted New Tab spare, a tab shown again), and then
    /// its first frame (an animation frame and a task in the page): unbound marks, the first of each after arming, so a
    /// shown spare marks them though the trace binds the pane made after it (its replacement).
    func traceShownAgain() {
        guard ChatOpenTrace.shared.isArmed, descriptor.id == ChatOpenTrace.agentPageID, !inOffscreenParking, !liesOutsideWindowContent else { return }
        ChatOpenTrace.shared.mark(.pageToldVisible)
        afterNextFrame { ChatOpenTrace.shared.mark(.pageFrameAfterShow) }
    }
}
#endif

extension PageWebView {
    /// Reports `chat_page.<step>` (`setup_done`, `committed`) to ``onLaunchStep`` in every build: the agent chat
    /// page's host makes them launch marks (the App keeps the first of each name, the chat in front at a relaunch),
    /// splitting `chromium_page.browser_created` to `agent_pane.painted` in nightly launch data, which
    /// ``ChatOpenTrace`` splits only in DEBUG and bench builds. `chat_page.painted` comes from ``whenPainted(_:)``.
    func chatLaunchMark(_ step: String) {
        onLaunchStep?("chat_page." + step)
    }
}
