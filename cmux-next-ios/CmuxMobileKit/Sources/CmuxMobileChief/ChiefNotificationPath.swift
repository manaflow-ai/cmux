#if os(iOS)
import SwiftUI

extension NavigationPath {
    /// What the Chief tab shows for a Chief notification or link: the main Chief's conversation is
    /// the tab's root, so its own conversation (or one that is gone, or none named) is the empty
    /// path; another conversation goes over it: the other Chief (the Mac Chief while the Cloud
    /// Chief is the main one, or the Cloud Chief's), or another conversation of the focused Mac's
    /// Home list (one of its Chiefs).
    @MainActor
    public init(chiefConversation conversationID: String?, sources: ChiefSources = .shared, feed: MacHomeFeed = .shared) {
        self.init()
        let main = sources.primary
        guard let conversationID, conversationID != main.conversationID else { return }
        if conversationID == sources.mac.conversationID, sources.mac !== main {
            append(ChiefRoute(place: .mac))
        } else if conversationID == sources.cloud.conversationID, sources.cloud !== main {
            append(ChiefRoute(place: .cloud))
        } else if let row = feed.rows?.first(where: { $0.id == conversationID }) {
            if row.id != feed.macChiefID {
                append(MacConversationRoute(conversationID: row.id, chief: row.chief, title: row.title))
            } else if sources.mac !== main {
                append(ChiefRoute(place: .mac))
            }
        }
    }
}
#endif
