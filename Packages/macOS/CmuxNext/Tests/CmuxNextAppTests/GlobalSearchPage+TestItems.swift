@testable import CmuxNextApp
import CmuxNextPalette

/// The rows `GlobalSearchChatSource.items` builds for app tabs, as the page's tests read them.
@MainActor
extension GlobalSearchPage {
    static func items(_ hits: [GlobalSearchCorpus.Hit], limited: Bool, unreadable: Int,
                      chatHits: [GlobalSearchChatHit] = [], words: [String],
                      byTab: [String: Tab], reading: Bool = false, reveal: @escaping Reveal,
                      revealChat: RevealChat? = nil,
                      openChat: @escaping @MainActor (GlobalSearchChatHit.Target) -> Void = { _ in },
                      done: @escaping @MainActor () -> Void) -> [PaletteItem] {
        GlobalSearchChatSource.items(hits, limited: limited, unreadable: unreadable, chatHits: chatHits, words: words,
                                     byTab: openTabs(byTab, reveal: reveal, revealChat: revealChat),
                                     labels: GlobalSearchStrings.labels, reading: reading, openChat: openChat, done: done)
    }
}
