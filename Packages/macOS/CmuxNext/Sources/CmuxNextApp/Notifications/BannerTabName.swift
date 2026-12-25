import CmuxNextDaemon

/// The name a notification banner's title gives its tab (`workspace › tab`).
@MainActor
enum BannerTabName {
    /// A conversation-kind tab's name as its tab strip shows it (`TabTitleResolver`): an agent chat its chat's, a Home
    /// conversation its conversation's (a Chief's own name), a page or helper app tab its page's (a store page tab is
    /// conversation-kind too, so asking Home alone named a helper's tab "Chief"); any other tab its record's.
    static func of(_ tab: TabModel, titles: TabTitleResolver?) -> String {
        guard tab.kind == .conversation, let titles else { return tab.displayTitle }
        return titles.title(tab)
    }
}
