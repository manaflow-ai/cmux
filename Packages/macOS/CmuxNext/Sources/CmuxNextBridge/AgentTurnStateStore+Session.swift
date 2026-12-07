import CmuxNextDaemon
import Foundation
import Observation

extension AgentTurnStateStore {
    /// One session's mirrored facts.
    ///
    /// The facts a sidebar row shows (the turn state, the last message, the titles and names, the identity, the
    /// detail) say so themselves: a write of one that changes it names the record's session to its store
    /// (``AgentTurnStateStore/rowChanged(_:)``), so no write of them can leave a row as it was. The others are read
    /// by no row: the muted mark (the chat's menu), a peer's rows (the pane's ring), who started the session
    /// (a chat page's open request), and what only the store keeps for itself.
    @Observable @MainActor
    final class Session {
        /// The acpmux session id the record is of (its key in the store, after the host for a remote chat's).
        @ObservationIgnored let id: String
        /// The store that holds the record, which names its rows.
        @ObservationIgnored private weak var store: AgentTurnStateStore?

        init(id: String, store: AgentTurnStateStore) {
            (self.id, self.store) = (id, store)
        }

        var state: AgentTurnState? { didSet { if state != oldValue { store?.rowChanged(id) } } }
        /// A remote chat's (``AgentTurnStateStore/noteRemote(_:host:machine:)``) live page wires, by each wire's
        /// token: its ``state`` holds only while one is attached, and goes when the last one detaches.
        @ObservationIgnored var remoteWires: Set<String> = []
        /// Each acpmux peer's row of this session id (chats of other machines), by peer.
        var peers: [String: AgentPeerRow] = [:]
        /// The last message (expanded sidebar rows, cx-13w3.1).
        var lastMessage: String? { didSet { if lastMessage != oldValue { store?.rowChanged(id) } } }
        var muted = false
        /// The chat's title (`AgentTurnStates.title`), for a chat tab the user has not named.
        var title: String? { didSet { if title != oldValue { store?.rowChanged(id) } } }
        /// The chat's real title, excluding its session name and first prompt.
        var generatedTitle: String? { didSet { if generatedTitle != oldValue { store?.rowChanged(id) } } }
        /// The launcher/session name, when it is user-readable rather than harness-generated.
        var sessionName: String? { didSet { if sessionName != oldValue { store?.rowChanged(id) } } }
        /// Who the session is (acpmux `displayName`, `formerNames`, `icon`).
        var identity: AgentSessionIdentity? { didSet { if identity != oldValue { store?.rowChanged(id) } } }
        /// ``identity``'s icon drawn once (``AgentTurnStateStore/iconArt(for:)``); cleared when the identity changes.
        @ObservationIgnored var iconArt: HarnessIconLookup.Art??
        /// The model and running turn (`AgentChatDetail`), for the hover card.
        var detail: AgentChatDetail? { didSet { if detail != oldValue { store?.rowChanged(id) } } }
        /// The session whose agent started this one (acpmux `startedBy`); nil for a root. Not
        /// observed: only a chat page's open request reads it.
        @ObservationIgnored var startedBy: String?
        /// The chat's recent prompts, waits and finished turns (u3320), read when a hover card
        /// opens; not observed (a new moment redraws nothing).
        @ObservationIgnored var timeline = AgentTimeline()
        /// The watch that wrote this record last (``AgentTurnStateStore/localSource``, or a
        /// mirrored acpmux's host): a page of one watch replaces only its own sessions.
        @ObservationIgnored var source = AgentTurnStateStore.localSource
        /// The store's write count when the watch last wrote this record: past
        /// ``AgentTurnStateStore/recordCap`` the idle records written longest ago go first.
        @ObservationIgnored var lastWrite: UInt64 = 0
    }
}
