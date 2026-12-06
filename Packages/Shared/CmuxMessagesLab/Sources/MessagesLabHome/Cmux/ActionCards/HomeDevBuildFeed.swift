import Foundation

/// The dev build cards of the agent chats (CmuxNextAgentPane `AgentPaneDevBuilds`, webviews `DevBuildCard.tsx`): the
/// builds their cards show, watched through the dev build opener as Home's own cards are (``HomeDevBuildClient``, one
/// event stream per build, no polling), each state put in the words of Home's card (``face(tag:state:)``), so both
/// cards say the same. The App makes one feed and joins it to the agent panes' hub.
@MainActor
public final class HomeDevBuildFeed {
    private let client: HomeDevBuildClient
    /// Each watched build's card now, by tag, after any change (a build no longer watched drops out).
    public var onChange: (([String: Face]) -> Void)?

    public convenience init() {
        self.init(client: HomeDevBuildClient())
    }

    init(client: HomeDevBuildClient) {
        self.client = client
        client.onChange = { [weak self] in self?.changed() }
    }

    /// What a card shows for one build: the words come from Home's card (``HomeActionCardRowProvider``).
    public struct Face: Equatable, Sendable {
        public enum Dot: String, Sendable { case ready, failed }
        /// The line under the title: quiet, "tag · state"; working or failed, the state alone (the percent, the reason).
        public var status: String
        /// The button's word: Open, the percent, "…" or Show.
        public var button: String
        /// 0 to 1 while it downloads or prepares.
        public var progress: Double?
        public var busy: Bool
        public var dot: Dot?

        public init(status: String, button: String, progress: Double? = nil, busy: Bool, dot: Dot? = nil) {
            (self.status, self.button, self.progress, self.busy, self.dot) = (status, button, progress, busy, dot)
        }
    }

    /// The builds watched now: their streams start; the others end.
    private var tags: [String] = []

    /// Keeps one stream per build in `tags` (newest first, at most ``HomeDevBuildClient/maxWatches``).
    public func watch(_ tags: [String]) {
        self.tags = Array(tags.prefix(HomeDevBuildClient.maxWatches))
        client.watch(self.tags)
        changed()
    }

    private func changed() {
        var faces: [String: Face] = [:]
        for tag in tags { faces[tag] = Self.face(tag: tag, state: client.states[tag]) }
        onChange?(faces)
    }

    /// One build's card, as Home's card draws it (``HomeActionCardRowProvider/draw``); nil before its first state.
    static func face(tag: String, state: HomeActionCardState?) -> Face? {
        guard let state else { return nil }
        let quiet = !state.isBusy && state.phase != .failed
        let status = quiet ? [tag, HomeActionCardRowProvider.status(state)].compactMap { $0 }.joined(separator: " \u{00B7} ")
            : HomeActionCardRowProvider.status(state) ?? ""
        let dot: Face.Dot? = switch state.phase {
        case .ready: .ready
        case .failed: .failed
        default: nil
        }
        return Face(status: status, button: HomeActionCardRowProvider.buttonTitle(state),
                    progress: HomeActionCardRowProvider.progress(state).map(Double.init), busy: state.isBusy, dot: dot)
    }
}
