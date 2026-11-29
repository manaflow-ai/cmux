import CmuxNextBridge
import CmuxNextBrowser
import Observation

extension AppServices {
    /// Feeds ``AgentTurnStateStore/hasWorkingSession`` to the browser's own chat renderer
    /// (`CEFOwnChatRenderer`): the focused chat leaves the shared chat renderer only while a chat streams.
    func followChatStreaming(turns: AgentTurnStateStore = .shared) {
        chatStreamingWatch.start(turns: turns, cef: cache.cef)
    }
}

/// One observation of ``AgentTurnStateStore/hasWorkingSession`` for the app's life (``AppServices/followChatStreaming(turns:)``).
@MainActor
final class ChatStreamingWatch {
    private weak var turns: AgentTurnStateStore?
    private weak var cef: CEFEngine?

    func start(turns: AgentTurnStateStore, cef: CEFEngine) {
        self.turns = turns
        self.cef = cef
        arm()
    }

    private func arm() {
        guard let turns else { return }
        let streaming = withObservationTracking { turns.hasWorkingSession } onChange: { [weak self] in
            // task-owner: one hop per observed change, re-arms itself; ends with the watch
            Task { @MainActor [weak self] in self?.arm() }
        }
        cef?.setChatStreaming(streaming)
    }
}
