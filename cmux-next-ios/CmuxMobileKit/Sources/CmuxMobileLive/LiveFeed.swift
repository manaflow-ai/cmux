import CmuxMobileFeed
import Foundation

/// One Mac's part of the Feed. The Mac's agent chats (acpmux) are gone from this app, so the
/// Feed's items from a Mac are its terminal agents' events (`TerminalFeed`) and the Mac app's own
/// requests (`MacNeedsYouFeed`); this keeps where a tab lives and reads the terminal events again
/// on pull to refresh.
@MainActor
public final class LiveFeed {
    /// Where a session lives in the app (workspace and tab), when a tab is bound to it.
    public struct Place: Sendable {
        public var workspaceID: String
        public var tabID: String
        public var workspaceTitle: String
        public var tabTitle: String

        public init(workspaceID: String, tabID: String, workspaceTitle: String, tabTitle: String = "") {
            self.workspaceID = workspaceID
            self.tabID = tabID
            self.workspaceTitle = workspaceTitle
            self.tabTitle = tabTitle
        }
    }

    let store: FeedStore
    /// Terminal agents' events (the daemon's notifications), read again on pull to refresh.
    weak var terminal: TerminalFeed?
    var place: @MainActor (String) -> Place?
    /// The Mac this feed reads (`MacSession`).
    var macID: String?

    public init(store: FeedStore, place: @escaping @MainActor (String) -> Place?) {
        self.store = store
        self.place = place
    }

    /// Pull to refresh: the Mac's terminal agents' events.
    public func refresh() async {
        await terminal?.refresh()
    }
}
