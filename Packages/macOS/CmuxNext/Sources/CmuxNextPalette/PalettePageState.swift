/// Per-page state kept on the navigation stack.
final class PageState {
    enum Kind {
        case list(PalettePageSpec)
        case textInput(PaletteTextInputSpec)
    }

    let kind: Kind
    /// The navigation level that shows this page (`PaletteNavLevel.id`).
    var levelID = 0
    /// The level's generation this page last searched for.
    var generation = 0

    // A palette reset (Tab Search, Cmd-Shift-P reopen) releases this inside an
    // action's task-local scope; teardown must not need a main-actor hop (cx-t7hu).
    nonisolated deinit {}

    /// Created while another level was on top: load its providers when it
    /// is first shown.
    var needsLoad = true
    var query = ""
    var providerItems: [String: [PaletteItem]] = [:]
    var pendingProviders = Set<String>()
    /// The search whose `queryResults` stream answers this page's query and has not ended.
    var answeringSearch: Int?
    var answersQuery: Bool { answeringSearch != nil }
    var tasks: [Task<Void, Never>] = []
    /// How many of the provider reads in `tasks` have not ended. A list that reads again by itself
    /// (`AsyncPaletteProvider.rereading`) can run for minutes: a hidden palette ends it (`PaletteModel.didHide`).
    var liveReads = 0
    /// The query the page's contributed answers last asked for (`PaletteContributedAnswers`).
    var answeredQuery: String?
    /// Each contributed answer's last rows, by section id, and the query they answer: `answeredQuery`'s, or an
    /// older query's, shown only as a stand-in (never selectable, never final) until the new answer replaces it.
    var answerSections: [String: PaletteResultSection] = [:]
    var answerQueries: [String: String] = [:]
    /// The answers that lead the page (its main content, `PaletteContributedAnswers.leads`).
    var leadingAnswers = Set<String>()
    /// The answers `answeredQuery` still waits for: each request ends with rows, with none, or when the query moves on.
    var awaitedAnswers = Set<String>()
    /// What the answers looked like at the last delivery (`PaletteModel.answerFingerprint`): a redelivery that
    /// would show the same is skipped.
    var deliveredAnswerFingerprint: [String]?
    /// A redelivery is scheduled for this main-thread turn (`PaletteModel.scheduleRedelivery`).
    var redeliveryScheduled = false
    var answerTasks: [Task<Void, Never>] = []
    /// The page's source-change subscriptions (`PalettePageSpec.onSourceChange`), held while it is open.
    var sourceTokens: [AnyObject] = []
    /// The providers' change follows (``PaletteProvider/followChanges(_:)``), made at each load and held while
    /// the page is open: a change reads that provider's rows again.
    var providerTokens: [AnyObject] = []
    /// The ranked rows last delivered, before the answers join them, and that delivery's generation
    /// and marks: an answer shows again with them only when they are the current query's.
    var rankedSections: [PaletteResultSection]?
    var rankedGeneration: Int?
    var rankedProvisional = false
    var rankedComplete = true
    /// Rows last shown on this page, restored instantly when the page comes
    /// back into view (popping) while a fresh search runs.
    var lastSections: [PaletteResultSection]?
    /// The rows on screen stand in for a rank still running off the main
    /// actor (provider order or a cached rank): an empty stand-in is not
    /// "No results" yet.
    var awaitsRank = false
    /// Item last reported to the page's `onHighlight`.
    /// False until the page reported its first highlight: the row selected
    /// when the page opens is not a choice yet, so it previews nothing.
    var hasInitialHighlight = false
    var highlightedItemID: String?
    /// A closing command of this page ran: leaving it is not a cancel.
    var committed = false
    /// The page was left (``PaletteModel/leave(_:)``): its owner heard the cancel or the commit. A hide leaves every
    /// page it hid over and the next open closes their levels, so without this the owner heard a second cancel for
    /// one close (PaletteStepAsideTests). Showing the page again (``PaletteModel/didShowAgain()``) clears it.
    var wasLeft = false

    /// Merged provider items, their section table, and the Sendable search
    /// entries handed to the searcher. `version` bumps on every rebuild so
    /// the searcher rebuilds its index only when items change.
    private(set) var items: [PaletteItem] = []
    private(set) var sections: [PaletteSection] = []
    private(set) var entries: [PaletteSearchEntry] = []
    private(set) var version = 0
    /// Versions are unique across pages: the searcher keeps one index and
    /// must never mistake another page's snapshot for this one.
    private static var versionCounter = 0

    init(kind: Kind) {
        self.kind = kind
    }

    var title: String {
        switch kind {
        case .list(let page): page.title
        case .textInput(let spec): spec.title
        }
    }

    var symbol: String {
        switch kind {
        case .list(let page): page.symbol
        case .textInput(let spec): spec.symbol
        }
    }

    /// The page's empty-query row (Search Tabs: the previous tab).
    var emptyQuerySelection: Int? {
        guard case .list(let page) = kind else { return nil }
        if let id = page.emptyQuerySelectionID,
           let index = lastSections?.flatMap(\.rows).firstIndex(where: { $0.id == id }) { return index }
        return page.emptyQuerySelection > 0 ? page.emptyQuerySelection : nil
    }

    var sectionOrders: [Int] { sections.map(\.order) }

    /// The names a search filter (`in:tabs`) reads, one list per section index: its title and
    /// its id; then the contributed answers' sections (agent chats), which hold no ranked rows.
    func filterSectionNames(_ page: PalettePageSpec) -> [[String]] {
        let ranked = sections.map { [$0.title, $0.id] }
        let known = Set(sections.map(\.id))
        let answered = page.contributedAnswers.map(\.section).filter { !known.contains($0.id) }.map { [$0.title, $0.id] }
        return ranked + answered
    }

    /// Merges provider items in provider order, dropping duplicate IDs.
    func rebuild() {
        guard case .list(let page) = kind else { return }
        var items: [PaletteItem] = []
        var entries: [PaletteSearchEntry] = []
        var sections: [PaletteSection] = []
        var sectionIndexByID: [String: Int] = [:]
        var seen = Set<String>()
        for provider in page.providers {
            for item in providerItems[provider.id] ?? [] where seen.insert(item.id).inserted {
                let sectionIndex: Int
                if let existing = sectionIndexByID[item.section.id] {
                    sectionIndex = existing
                } else {
                    sectionIndex = sections.count
                    sectionIndexByID[item.section.id] = sectionIndex
                    sections.append(item.section)
                }
                items.append(item)
                let visible = provider.showsItemsForEmptyQuery && item.queryPrefix == nil && !item.hidesWhenQueryEmpty
                entries.append(PaletteSearchEntry(item, visible: visible, sectionIndex: sectionIndex))
            }
        }
        // The empty query's Pinned section (the user's pins, `PaletteRankSettings`): the searcher
        // finds it by its order, since the pins can change while the rows stay.
        if page.showsRecent { sections.append(.pinned) }
        // The empty query's Suggested section (rows with a suggestion rank);
        // appended after the item sections, like the typing section.
        if page.showsRecent, entries.contains(where: { $0.suggestedRank != nil }) {
            let suggestedIndex = sections.count
            sections.append(.suggested)
            for position in entries.indices where entries[position].suggestedRank != nil {
                entries[position].suggestedSectionIndex = suggestedIndex
            }
        }
        // One ranked list while typing (`mergesSectionsWhenTyping`); appended
        // last, so a row's own section index never moves.
        if page.mergesSectionsWhenTyping, !entries.isEmpty {
            let merged: Int
            if let existing = sectionIndexByID[PaletteSection.results.id] {
                merged = existing
            } else {
                merged = sections.count
                sections.append(.results)
            }
            for position in entries.indices { entries[position].typingSectionIndex = merged }
        }
        self.items = items
        self.entries = entries
        self.sections = sections
        Self.versionCounter += 1
        version = Self.versionCounter
    }

    /// Maps ranked indices back to items for display.
    func resolve(_ ranked: [PaletteRankedSection]) -> [PaletteResultSection] {
        ranked.map { section in
            PaletteResultSection(
                section: section.sectionIndex.map { sections[$0] } ?? .recent,
                rows: section.rows.map { PaletteRow(item: items[$0.index], highlights: $0.highlights, score: $0.score) }
            )
        }
    }

    func cancel() {
        cancelReads()
        cancelAnswers()
        sourceTokens = []
        providerTokens = []
    }

    /// Ends the provider reads that still run; the rows they gave stay.
    func cancelReads() {
        for task in tasks { task.cancel() }
        tasks = []
    }

    /// Ends the contributed answers' streams and drops their rows (the page is left).
    func cancelAnswers() {
        cancelAnswerTasks()
        answerSections = [:]
        answerQueries = [:]
    }

    /// Ends the contributed answers' streams; their rows stay as stand-ins until the next answers replace them.
    func cancelAnswerTasks() {
        for task in answerTasks { task.cancel() }
        answerTasks = []
        awaitedAnswers = []
    }

    /// The answer sections for the current query, and the stand-ins (an older query's answers still on screen).
    var currentAnswers: [PaletteResultSection] { answerSections.filter { answerQueries[$0.key] == query }.map(\.value) }
    var standInAnswers: [PaletteResultSection] { answerSections.filter { answerQueries[$0.key] != query }.map(\.value) }
    /// Each contributed page's more row for `query` (`PalettePageSpec.moreRow`), by answer section id.
    func moreRows(forQuery query: String) -> [String: (_ notShown: Int) -> PaletteItem] {
        guard case .list(let page) = kind else { return [:] }
        var rows: [String: (_ notShown: Int) -> PaletteItem] = [:]
        for answer in page.contributedAnswers {
            guard let more = answer.moreRow else { continue }
            rows[answer.section.id] = { more($0, query) }
        }
        return rows
    }

    /// Whether the current query waits for a leading answer (its main content).
    var awaitsLead: Bool { !awaitedAnswers.isDisjoint(with: leadingAnswers) }
}
