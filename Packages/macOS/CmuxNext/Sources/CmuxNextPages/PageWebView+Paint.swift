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
        traceFramesAtPage()
        if let view = chromiumSession?.page.contentView { PageLayerChangeWatch.start(on: view) }
        startShowProbes()
    }

    /// The page's own times after a show, each sent as its age at the answer: its first animation frame and a task, a
    /// second animation frame and a task, and its `visibilitychange` to visible (``traceToldHidden()`` listens for it).
    private func traceFramesAtPage() {
        let script = """
            const frame = (count) => new Promise((done) => {
                const step = (left) => requestAnimationFrame(() => left > 1 ? step(left - 1) : setTimeout(() => done(performance.now()), 0));
                step(count);
            });
            const [first, second] = await Promise.all([frame(1), frame(2)]);
            const now = performance.now(), visible = globalThis.__cmuxVisibleAt;
            return { first: now - first, second: now - second, visible: typeof visible === "number" ? now - visible : -1 };
            """
        // task-owner: one debug read of the page's own times; ends with the page's answer
        // main-hop-allow: debug and bench traces only, armed: it awaits the page's answer, which no frame queue can; its
        // main-actor work is three marks, one time per show of the traced page
        Task { @MainActor [weak self] in
            guard let self, let ages = await self.callPageFunction(script) as? [String: Any] else { return }
            let marks: [(String, ChatOpenTrace.Mark)] = [("first", .pageFrameAfterShowAtPage), ("second", .pageSecondFrameAfterShowAtPage), ("visible", .pageVisibleAtPage)]
            for (key, mark) in marks {
                if let ms = (ages[key] as? NSNumber)?.doubleValue { ChatOpenTrace.shared.mark(mark, secondsAgo: ms / 1000) }
            }
        }
    }

    /// The page was told hidden: it listens (once per document) for its next `visibilitychange` to visible and keeps
    /// that time, which ``traceFramesAtPage()`` reads after the show.
    func traceToldHidden() {
        guard ChatOpenTrace.shared.isArmed, descriptor.id == ChatOpenTrace.agentPageID else { return }
        let script = """
            globalThis.__cmuxVisibleAt = null;
            if (!globalThis.__cmuxVisibilityWatch) {
                globalThis.__cmuxVisibilityWatch = true;
                document.addEventListener("visibilitychange", () => {
                    if (document.visibilityState === "visible" && globalThis.__cmuxVisibleAt == null) globalThis.__cmuxVisibleAt = performance.now();
                });
            }
            return true;
            """
        // task-owner: one debug install of the page's visibility listener; ends with the page's answer
        // main-hop-allow: debug and bench traces only, armed: it awaits the page's answer and does no main-actor work after it
        Task { @MainActor [weak self] in _ = await self?.callPageFunction(script) }
        placeElementProbe()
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
