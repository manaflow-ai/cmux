import CmuxNextActions
import CmuxNextDaemon
import CmuxNextPalette

/// Search All Windows as a palette page that searches as you type: one row
/// per matching tab or chat, titled with its newest matching line (or its title
/// when only that matched) and subtitled with where it is.
@MainActor
enum GlobalSearchPage {
    struct Tab {
        let source: GlobalSearchCorpus.Source
        let title: String
        let located: LocatedTab
        var acpmuxSessionID: String?
        var harnessSessionID: String?
        var place: String {
            let workspace = located.workspace.displayName
            return title == workspace ? workspace : "\(workspace) › \(title)"
        }
    }

    typealias Reveal = @MainActor (LocatedTab, _ needle: String?) -> Void
    typealias RevealChat = @MainActor (LocatedTab, _ revealTurn: String?) -> Void

    static let pageID = "globalSearch.results"

    static func page(query: String, tabs: [Tab], chats: GlobalSearchChatSource = .empty,
                     reveal: @escaping Reveal, revealChat: RevealChat? = nil) -> PalettePageSpec {
        let byTab = Dictionary(tabs.map { ($0.source.tabID, $0) }, uniquingKeysWith: { first, _ in first })
        return chats.page(id: pageID, title: GlobalSearchStrings.title, placeholder: GlobalSearchStrings.placeholder,
                          query: query, sources: tabs.map(\.source),
                          byTab: openTabs(byTab, reveal: reveal, revealChat: revealChat), labels: GlobalSearchStrings.labels)
    }

    static func answers(_ query: String, corpus: GlobalSearchReader, byTab: [String: Tab],
                        chats: GlobalSearchChatSource = .empty,
                        reveal: @escaping Reveal, revealChat: RevealChat? = nil,
                        openOrder: [String] = []) -> AsyncStream<[PaletteItem]> {
        chats.answers(query, corpus: corpus, byTab: openTabs(byTab, reveal: reveal, revealChat: revealChat),
                      labels: GlobalSearchStrings.labels, openOrder: openOrder)
    }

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

    private static func openTabs(_ byTab: [String: Tab], reveal: @escaping Reveal,
                                 revealChat: RevealChat?) -> [String: GlobalSearchChatSource.OpenTab] {
        let showChat: RevealChat = revealChat ?? { located, _ in reveal(located, nil) }
        return byTab.mapValues { tab in
            let located = tab.located
            let symbol = switch located.tab.kind {
            case .browser: "globe"
            case .conversation: "bubble.left"
            case .pty, .remoteTerminal: "terminal"
            case .other: tab.source.texts.contains { $0.origin == .file } ? "doc.text" : "square.grid.2x2"
            }
            return GlobalSearchChatSource.OpenTab(
                tabID: tab.source.tabID, title: tab.title, place: tab.place,
                acpmuxSessionID: tab.acpmuxSessionID, harnessSessionID: tab.harnessSessionID,
                symbol: symbol, reveal: { reveal(located, $0) }, revealChat: { showChat(located, $0) }
            )
        }
    }
}

enum GlobalSearchStrings {
    private static func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, table: "GlobalSearch", bundle: .module.inAppLanguage)
    }

    static var title: String { text("globalSearch.title", "Search All Windows") }
    static var placeholder: String { text("globalSearch.searchPlaceholder", "Search terminals, agent sessions and tabs") }
    static var prompt: String { text("globalSearch.prompt", "Type to search every terminal, agent session and tab") }
    static var show: String { text("globalSearch.show", "Show") }
    static var copyLine: String { text("globalSearch.copyLine", "Copy Line") }
    static var noMatches: String { text("globalSearch.noMatchesAnywhere", "No matches") }
    static var pageText: String { text("globalSearch.origin.page", "Page") }
    static var fileText: String { text("globalSearch.origin.file", "File") }
    static var noTabs: String { text("globalSearch.noTabs", "No tabs to search") }
    static func limited(_ count: Int) -> String { String(format: text("globalSearch.limited", "First %lld matches"), count) }
    static func unreadable(_ count: Int) -> String { String(format: text("globalSearch.unreadable", "Terminals not read: %lld"), count) }
    static func matches(_ count: Int) -> String { String(format: text("globalSearch.matchCount", "%lld matches"), count) }
    static func agentName(_ harness: String) -> String { GlobalSearchChatSource.agentName(harness) }
    static var labels: GlobalSearchChatSource.Labels {
        GlobalSearchChatSource.Labels(prompt: prompt, show: show, copyLine: copyLine, noMatches: noMatches,
                                      pageText: pageText, fileText: fileText, limited: limited, unreadable: unreadable, matches: matches)
    }
}
