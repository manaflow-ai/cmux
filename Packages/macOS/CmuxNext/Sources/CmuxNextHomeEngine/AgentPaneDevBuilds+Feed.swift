public import CmuxNextAgentPane
import MessagesLabHome // through CmuxNextHome, as the App imports it (Package.swift is unchanged)

extension AgentPaneAttentionTabs {
    /// The agent chats' dev build cards follow the dev build opener (``AgentPaneDevBuilds/follow(_:)``): the App's
    /// one hub, made with it.
    public func followingDevBuilds() -> AgentPaneAttentionTabs {
        devBuilds.follow(HomeDevBuildFeed())
        return self
    }
}

extension AgentPaneDevBuilds {
    /// The builds the agent chats' cards show are watched through `feed` (Home's card words, one event stream per
    /// build); each change sets ``builds``. The hub holds the feed through its watch.
    func follow(_ feed: HomeDevBuildFeed) {
        onWatch = { feed.watch($0) }
        feed.onChange = { [weak self] faces in
            self?.builds = faces.mapValues(Build.init)
        }
    }
}

extension AgentPaneDevBuilds.Build {
    init(_ face: HomeDevBuildFeed.Face) {
        self.init(status: face.status, button: face.button, progress: face.progress, busy: face.busy,
                  dot: face.dot.flatMap { Dot(rawValue: $0.rawValue) })
    }
}
