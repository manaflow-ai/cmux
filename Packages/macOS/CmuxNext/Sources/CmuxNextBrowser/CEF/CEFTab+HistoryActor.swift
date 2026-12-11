import Foundation
import os

extension CEFTab {
    /// The fork API whose `cmux_tab_set_history_actor` records a tab's visits as an actor's.
    static let historyActorForkAPI: Int32 = 37

    /// An agent's visits never color the person's links (RFD 0125 D5), as on WebKit (``WebKitTab/markAgentDriven()``):
    /// the fork records every later visit of an agent-driven tab as Chrome's own actor tasks do
    /// (history::SOURCE_ACTOR): in history, never in Most Visited, and no visited link, so a link only the agent opened
    /// keeps its unvisited color. Called when the tab is first marked (``markAgentReading()``) and when its browser
    /// attaches (a new browser starts unmarked); popups the tab opens start marked (the fork copies it). The mark is
    /// the tab's for the rest of its life, as ``isAgentDriven`` is. An engine before API 37 keeps adding them, as before.
    func applyHistoryActor() {
        guard isAgentDriven, !historyActorMarked, let browserID, runtime.state == .ready,
              runtime.forkAPIVersion >= Self.historyActorForkAPI, let shim = runtime.shim else { return }
        historyActorMarked = shim.setHistoryActor(browserID, 1) == 1
        if !historyActorMarked {
            runtime.logger.error("history: fork took no agent mark for browser \(browserID, privacy: .public)")
        }
    }
}
