import CmuxNextCompat
import Foundation
import Observation

/// The chat the store records for a page's tab (``AgentPaneTabFollower/record``).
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
@MainActor @Observable
public final class AgentPaneTabFollower {
    /// What the store records for the page's tab; nil for a page in no tab, or a tab whose chat another
    /// machine's daemon binds. Observed: a page wired to another tab follows that one.
    public var record: (@MainActor () -> AgentPaneTabRecord?)?
    /// The chat whose bind to the tab the store refused last: the page stays on it.
    @ObservationIgnored public var refusedBind: String?
    @ObservationIgnored private var following: Task<Void, Never>?

    init() {}

    /// Whether the tab is recorded on another chat than `session`: a harness reply for the chat the
    /// page left must not take the tab back.
    func moved(from session: String) -> Bool {
        guard let recorded = record?()?.session else { return false }
        return recorded != session
    }

    /// The chat a page showing `shown` goes to now that the record reads `next`, after `last`: a change
    /// from the chat it shows, or one made while the page slept (`last` nil or another tab's). nil for
    /// the page's own switch, which already shows it, and for a record put back because the store
    /// refused that switch (``refusedBind``): the page stays where the person took it.
    func followed(_ next: AgentPaneTabRecord, after last: AgentPaneTabRecord?, shown: String?) -> String? {
        guard let session = next.session, let shown, shown != session, refusedBind != shown,
              last?.tab != next.tab || last?.session == shown else { return nil }
        return session
    }

    /// Follows the record of `view`'s tab for as long as the page lives.
    func follow(_ view: AgentPaneView) {
        following?.cancel()
        // task-owner: stored in following; replaced by the model's next view, ends once the view is gone
        following = Task { [weak self, weak view] in
            var last: AgentPaneTabRecord?
            for await record in ObservationStream({ [weak self] in self?.record?() }) {
                guard !Task.isCancelled, let self, let view else { return }
                // No session: the tree is away, or does not list the tab yet.
                guard let record, record.session != nil else { continue }
                let session = followed(record, after: last, shown: view.model.sessionId)
                last = record
                if let session { Self.show(session, in: view, tab: record.tab) }
            }
        }
    }

    /// Switches the page to `session` in place, as ``AgentPaneView/adoptSession(_:tab:revealTurn:place:moved:)``
    /// has a New Tab page do, but in sight. The chat left keeps its draft (acpmux keeps one per chat).
    /// A page with no handshake yet gets `session` with it.
    private static func show(_ session: String, in view: AgentPaneView, tab: String) {
        view.model.transport.sessions.add(session)
        view.model.adoptSession(session)
        guard view.model.hasHandshake else { return }
        let json = AgentPaneView.adoptEventDetail(session: session, revealTurn: nil, tail: AgentPaneTailCache.shared.tail(for: session),
                                                  place: AgentPaneView.adoptedPlace(session: session, tab: tab))
        view.evaluateScript("window.dispatchEvent(new CustomEvent('acpmux-session-adopt', {detail: \(json)}))")
    }
}
