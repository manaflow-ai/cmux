public import CmuxHomeCore
public import CmuxNextHomeModel
import Foundation
import MessagesLabSidebar

extension HomeSidebarView {
    /// The search's sections under the matching conversations, as in Messages: Teammates at once,
    /// then Messages once the conversation owner answers. Choosing a row starts the teammate's DM
    /// or opens the message's conversation at it.
    func wireSearch() {
        list.searchSections = { [weak self] query in self?.teammateSection(query) ?? [] }
        list.laterSearchSections = { [weak self] query in
            guard let self else { return [] }
            return await messageSearch.section(query) { self.model.pinned + self.model.rows }
        }
        list.onSelectSearchResult = { [weak self] id in
            guard let self, !messageSearch.open(id) else { return }
            guard let person = teammates(list.searchQuery).first(where: { $0.id.rawValue == id }) else { return }
            onStartTeammate(person)
        }
    }

    /// The first search section under the matching conversations, at once: teammates with no DM yet.
    private func teammateSection(_ query: String) -> [CmuxSidebarSearchSection] {
        let people = teammates(query)
        guard !people.isEmpty else { return [] }
        return [CmuxSidebarSearchSection(title: HomeConversationStrings.teammatesSection, results: people.map {
            CmuxSidebarSearchResult(id: $0.id.rawValue, title: $0.name, initials: Self.initials($0.name))
        })]
    }
}

/// The Home list's Messages search section: the messages whose text matches the query, after
/// Teammates (Messages' search). The page connects the conversation owner's search and what
/// choosing a message does.
@MainActor
public final class HomeSidebarMessageSearch {
    /// Messages whose text matches a query, newest first. Hits in a conversation the list does not
    /// show are left out.
    public var search: @MainActor (String) async -> [HomeSearchHit] = { _ in [] }
    /// A message from the section was chosen: open its conversation at it.
    public var onOpen: (HomeSearchHit) -> Void = { _ in }
    /// The section's hits for the query shown now, by their list id.
    private var hits: [String: HomeSearchHit] = [:]
    #if DEBUG || CMUX_BENCH_HOOKS
    /// Screenshots (`debug.home.sidebar_fixture` `messages`): the section answers from these (a
    /// message holding every typed word matches) instead of the owner; nil asks the owner.
    public var debugHits: [HomeSearchHit]?
    #endif

    public init() {}

    /// Sets the owner's search and the open action in one call.
    public func connect(search: @escaping @MainActor (String) async -> [HomeSearchHit], open: @escaping (HomeSearchHit) -> Void) {
        self.search = search
        onOpen = open
    }

    /// Opens the message behind a chosen search row; false when the row is no message.
    func open(_ id: String) -> Bool {
        guard let hit = hits[id] else { return false }
        onOpen(hit)
        return true
    }

    /// The section once the owner answers, for the conversations the list shows after the answer.
    func section(_ query: String, items listed: @MainActor () -> [HomeSidebarItem]) async -> [CmuxSidebarSearchSection] {
        let found: [HomeSearchHit]
        #if DEBUG || CMUX_BENCH_HOOKS
        if let fixture = debugHits {
            let words = query.lowercased().split(separator: " ")
            found = fixture.filter { hit in words.allSatisfy { hit.message.plainText.lowercased().contains($0) } }
        } else {
            found = await search(query)
        }
        #else
        found = await search(query)
        #endif
        guard !Task.isCancelled else { return [] }
        let items = Dictionary(listed().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var shown: [String: HomeSearchHit] = [:]
        var results: [CmuxSidebarSearchResult] = []
        for hit in found {
            guard let item = items[hit.conversation] else { continue }
            let id = Self.resultPrefix + hit.message.id.rawValue
            guard shown.updateValue(hit, forKey: id) == nil else { continue }
            results.append(Self.result(hit, in: item, id: id))
        }
        hits = shown
        return results.isEmpty ? [] : [CmuxSidebarSearchSection(title: HomeConversationStrings.messagesSection, results: results)]
    }

    /// A matching message as a search row: its conversation's name and avatar, the matched text
    /// under it, and the message's time (Messages' message results).
    static func result(_ hit: HomeSearchHit, in item: HomeSidebarItem, id: String) -> CmuxSidebarSearchResult {
        let entry = HomeSidebarView.entry(item)
        let snippet = hit.message.plainText.split(whereSeparator: \.isNewline).joined(separator: " ")
        return CmuxSidebarSearchResult(id: id, title: item.title, subtitle: snippet,
                                       initials: entry.people.first?.initials ?? HomeSidebarView.initials(item.title),
                                       avatar: entry.avatar, date: hit.message.createdAt == .distantPast ? nil : hit.message.createdAt)
    }

    /// Message search rows' list ids (never a teammate's id).
    static let resultPrefix = "message:"
}
