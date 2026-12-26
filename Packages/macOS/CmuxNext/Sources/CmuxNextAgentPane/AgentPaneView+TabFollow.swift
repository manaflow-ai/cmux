import CmuxNextCompat
import Foundation

/// The chat the store records for a page's tab (``AgentPaneModel/tabRecord``).
public struct AgentPaneTabRecord: Equatable, Sendable {
    /// The tab's key.
    public let tab: String
    /// nil: no chat yet, or the tree does not list the tab now.
    public let session: String?

    public init(tab: String, session: String?) {
        self.tab = tab
        self.session = session
    }
}

/// An open chat tab whose chat another device changed: the phone's switch to another agent's model
/// forks the chat and moves the tab to the fork (`bind-conversation-tab-session`). The page here
/// shows the fork too, so both devices show and send to one chat.
extension AgentPaneModel {
    /// Whether the page's tab is recorded on another chat than `session`: a harness reply for the
    /// chat it left must not take the tab back.
    func tabMoved(from session: String) -> Bool {
        guard let recorded = tabRecord?()?.session else { return false }
        return recorded != session
    }

    /// The chat the page goes to now that its tab's record reads `next`, after `last`: a change from
    /// the chat it shows, or one made while the page slept (`last` nil or another tab's). nil for the
    /// page's own switch, which already shows it, and for a record put back because the store refused
    /// that switch (``refusedBind``): the page stays where the person took it.
    func followed(_ next: AgentPaneTabRecord, after last: AgentPaneTabRecord?) -> String? {
        guard let session = next.session, let shown = sessionId, shown != session, refusedBind != shown,
              last?.tab != next.tab || last?.session == shown else { return nil }
        return session
    }
}

extension AgentPaneView {
    /// Follows the record of the page's tab for as long as the page lives.
    func followTab() {
        // task-owner: stored in tabFollow; cancelled with the view
        tabFollow = Task { [weak self, weak model] in
            var last: AgentPaneTabRecord?
            for await record in ObservationStream({ [weak model] in model?.tabRecord?() }) {
                guard !Task.isCancelled, let self, let model else { return }
                // No session: the tree is away, or does not list the tab yet.
                guard let record, record.session != nil else { continue }
                let session = model.followed(record, after: last)
                last = record
                if let session { showTabsChat(session, tab: record.tab) }
            }
        }
    }

    /// Switches the page to `session` in place, as ``adoptSession(_:tab:revealTurn:place:moved:)`` has a
    /// New Tab page do, but in sight. The chat left keeps its draft (acpmux keeps one per chat). A page
    /// with no handshake yet gets `session` with it.
    private func showTabsChat(_ session: String, tab: String) {
        model.transport.sessions.add(session)
        model.adoptSession(session)
        guard model.hasHandshake else { return }
        let json = Self.adoptEventDetail(session: session, revealTurn: nil, tail: AgentPaneTailCache.shared.tail(for: session),
                                         place: Self.adoptedPlace(session: session, tab: tab))
        evaluateScript("window.dispatchEvent(new CustomEvent('acpmux-session-adopt', {detail: \(json)}))")
    }
}
