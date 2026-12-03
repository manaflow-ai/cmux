import CmuxMobileDesign
import CmuxMobileTerminal
import CmuxMobileWorkspaces
import Observation

/// The line that takes the place of a terminal's directory in the toolbar while its connection
/// matters more: "Mac offline" at once, "Reattaching…" only once a reattach has lasted as long as
/// the composer's own quiet line waits (10 s), so a blip changes nothing on screen.
@MainActor
final class TerminalReattachLine {
    private var indicators: [String: ReattachIndicator<ContinuousClock>] = [:]
    private var feeds: [String: Task<Void, Never>] = [:]

    /// The tab's line, or nil to keep its directory. A read: it starts nothing, and the view that
    /// reads it is drawn again when the line changes.
    func text(for tabID: String) -> String? {
        let indicator = indicator(tabID)
        if indicator.isOffline { return "Mac offline" }
        return indicator.isShown ? "Reattaching…" : nil
    }

    /// Follows the connection of the tab's new terminal.
    func watch(_ tabID: String, model: TerminalModel) {
        stop(tabID)
        let indicator = indicator(tabID)
        feeds[tabID] = Task { [weak indicator, model] in
            for await state in Observations({ model.connectionState }) {
                guard let indicator else { return }
                if case .offline = state {
                    indicator.update(offline: true)
                    continue
                }
                indicator.update(offline: false)
                if case .reattaching = state { indicator.update(reattaching: true) } else { indicator.update(reattaching: false) }
            }
        }
    }

    /// The tab's terminal went away (closed or cooled). Its next one feeds the same line.
    func stop(_ tabID: String) {
        feeds.removeValue(forKey: tabID)?.cancel()
        indicators[tabID]?.cancel()
    }

    /// The tab closed.
    func forget(_ tabID: String) {
        stop(tabID)
        indicators[tabID] = nil
    }

    func reset() {
        for tabID in Array(feeds.keys) { stop(tabID) }
        indicators = [:]
    }

    /// Made on first read and kept, so a toolbar that read it observes it before the tab has a
    /// terminal. Not observed state itself: making one during a view update notifies nothing.
    private func indicator(_ tabID: String) -> ReattachIndicator<ContinuousClock> {
        if let indicator = indicators[tabID] { return indicator }
        let indicator = ReattachIndicator(clock: ContinuousClock(), delay: QuietStatusGate.threshold)
        indicators[tabID] = indicator
        return indicator
    }
}
