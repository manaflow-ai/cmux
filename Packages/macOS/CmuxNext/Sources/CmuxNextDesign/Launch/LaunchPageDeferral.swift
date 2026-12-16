import CmuxNextWakeups

/// No page view (WebKit or Chromium) is made before the first window frame commits (startup-tti).
/// A warm relaunch made one for a restored chat, browser tab or page while the window was built:
/// its init ran inside `WindowController.init` (~25 ms) and laying it out ran engine setup inside
/// the first commit (~67 ms). The first frame needs only native views; a pane whose page waits
/// draws its last frame (the app's `AgentTabContent.drawLastPage`) or its empty ground, and shows the page
/// once the frame committed, from `FirstFrameGate`.
///
/// The app's is ``LaunchReveal/pages``. Unbound (tests, a launch with no app delegate) it defers nothing.
/// The predicate for which tab makes a page lives at its call sites (`PaneController.content(for:)`, `AgentTabContent`).
@MainActor
public final class LaunchPageDeferral {
    private struct Entry {
        let key: String
        var priority: Bool
        let show: @MainActor () -> Void
    }

    private var gate: FirstFrameGate?
    /// Writes a launch mark (the app's `DebugTimings.markLaunch`).
    private var mark: @MainActor (String) -> Void = { _ in }
    /// The pages waiting for the frame, by tab key, in the order they asked.
    private var waiting: [Entry] = []
    /// Secondary pages queued to materialize one per main-queue turn after the first (focused) page.
    private var staggeredQueue: [Entry] = []
    private let stagger: Bool
    private let deliverLater: (@escaping @MainActor @Sendable () -> Void) -> Void

    /// - Parameters:
    ///   - stagger: When true, only the highest-priority (focused) page runs synchronously inside
    ///     `FirstFrameGate.open()`; remaining secondary pages run one per subsequent main-queue turn
    ///     so they do not block the active pane's load, daemon handshake, or user input.
    ///   - deliverLater: Schedules the next staggered turn (tests inject a manual queue).
    public init(stagger: Bool = false,
                deliverLater: ((@escaping @MainActor @Sendable () -> Void) -> Void)? = nil) {
        self.stagger = stagger
        self.deliverLater = deliverLater ?? { MainDelivery().later($0) }
    }

    /// Pages wait for `gate`'s first frame from now on; `mark` gets `pages.deferred_until_frame` and `pages.created`.
    public func bind(_ gate: FirstFrameGate, mark: @escaping @MainActor (String) -> Void) { self.gate = gate; self.mark = mark }

    /// Pages wait now (the gate is bound and not open yet).
    public var holds: Bool { gate.map { !$0.isOpen } ?? false }

    /// True when `key`'s page must wait for the first frame: `show` runs once it committed (once per key).
    /// Pass `priority: true` for the active focused pane so it always materializes ahead of secondary panes.
    public func defers(_ key: String, priority: Bool = false, show: @escaping @MainActor () -> Void) -> Bool {
        guard let gate, !gate.isOpen else { return false }
        if let existing = waiting.firstIndex(where: { $0.key == key }) {
            if priority { waiting[existing].priority = true }
            return true
        }
        if waiting.isEmpty {
            mark("pages.deferred_until_frame")
            gate.whenOpen { [weak self] in self?.showWaiting() }
        }
        waiting.append(Entry(key: key, priority: priority, show: show))
        return true
    }

    private func showWaiting() {
        // Stable partition: focused/priority pane(s) always run ahead of secondary panes.
        let ordered = waiting.filter(\.priority) + waiting.filter { !$0.priority }
        waiting.removeAll()
        guard stagger, ordered.count > 1 else {
            for entry in ordered { entry.show() }
            mark("pages.created")
            return
        }
        // Materialize the first (focused) page immediately in this turn; stagger remaining secondary
        // pages one per main-queue turn so they do not hold `firstFrame.open()` for seconds.
        ordered[0].show()
        staggeredQueue = Array(ordered.dropFirst())
        scheduleNextStaggered()
    }

    private func scheduleNextStaggered() {
        deliverLater { [weak self] in
            self?.drainOneStaggered()
        }
    }

    private func drainOneStaggered() {
        guard !staggeredQueue.isEmpty else { return }
        let next = staggeredQueue.removeFirst()
        next.show()
        if staggeredQueue.isEmpty {
            mark("pages.created")
        } else {
            scheduleNextStaggered()
        }
    }
}
