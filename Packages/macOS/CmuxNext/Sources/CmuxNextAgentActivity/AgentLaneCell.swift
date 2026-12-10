import Observation

/// One session's slot in ``AgentLaneStore``: its lane and the lane's links, each observed on its
/// own, so a reader of one session is told about that session only.
@Observable @MainActor
final class AgentLaneCell {
    private(set) var lane: AgentActivityLane?
    /// Presence is separate from the lane value so structural readers can observe only
    /// session creation/purge, not every working/input/error transition.
    private(set) var hasLiveSession: Bool
    private(set) var links: AgentLaneLinks?
    /// ``links`` with the state left out (always `.idle`): a turn that starts or ends leaves it alone, so a reader of
    /// what ties a session to its folder, its pull requests and its parent is not told of every turn.
    private(set) var ties: AgentLaneLinks?
    /// The chat key is stable while a turn runs, so history readers can observe it without
    /// subscribing to the lane's working/input transitions.
    private(set) var chat: String?

    init(_ lane: AgentActivityLane?) {
        self.lane = lane
        hasLiveSession = lane != nil
        // From a local, never from `self.links`: a cell is made inside its first reader's tracking, and a read of
        // the stored `links` there would register that reader on the links (state included) for good.
        let made = lane.map(AgentLaneLinks.init)
        links = made
        ties = Self.ties(made)
        chat = lane?.chat
    }

    private static func ties(_ links: AgentLaneLinks?) -> AgentLaneLinks? {
        guard var ties = links else { return nil }
        ties.state = .idle
        return ties
    }

    /// Writes only what changed, so an unchanged lane notifies nobody.
    func update(_ new: AgentActivityLane?) {
        if hasLiveSession != (new != nil) { hasLiveSession = new != nil }
        if lane != new { lane = new }
        let newLinks = new.map(AgentLaneLinks.init)
        if links != newLinks { links = newLinks }
        let newTies = Self.ties(newLinks)
        if ties != newTies { ties = newTies }
        let newChat = new?.chat
        if chat != newChat { chat = newChat }
    }
}
