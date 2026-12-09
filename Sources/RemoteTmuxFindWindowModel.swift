import CmuxRemoteSession
import Foundation
import Observation

/// The find-window panel's state: the query, the pane texts read so far, and the results.
///
/// Opening the panel takes a snapshot of every mirrored pane and starts reading
/// their full tmux histories (see ``RemoteTmuxPaneTextReader``). Each host is asked
/// once for every pane's ``RemoteTmuxPaneActivity``. A pane whose activity matches
/// text an earlier opening kept (``RemoteTmuxFindWindowTextCache``) is searched from
/// that text without a read. The rest are read up to ``maximumReadsPerHost`` at a
/// time, the focused workspace's first and then the most recently active, so text a
/// pane just printed is found first. Kept text is taken in that order too, so it spends
/// the text budget no earlier than a read in its place would. Window names and titles match as soon as the
/// panel opens; content matches fill in as each pane's text arrives. Matching runs
/// off the main actor and a new keystroke cancels the previous run.
@MainActor
@Observable
final class RemoteTmuxFindWindowModel {
    /// What the model needs from the app, injected so tests can drive it.
    struct Environment {
        /// Every searchable pane, focused workspace first.
        var candidates: @MainActor () -> [RemoteTmuxFindWindowCandidate]
        /// Reads one pane's history and screen; nil when it can't be read.
        /// Takes the text's bytes from the shared budget as they arrive.
        var readText: @MainActor (RemoteTmuxFindWindowCandidate, RemoteTmuxFindWindowTextBudget) async -> RemoteTmuxPaneText?
        /// Goes to a result's tab and pane.
        var jump: @MainActor (RemoteTmuxFindWindowResult) -> Void
        /// Every pane's activity on one host, by pane id, from one command; nil when the
        /// host could not be asked. Without it panes are read in tab order and none is kept.
        var paneActivity: @MainActor (_ hostKey: String) async -> [Int: RemoteTmuxPaneActivity]? = { _ in nil }
        /// Text kept from earlier openings, shared by every opening.
        var textCache: RemoteTmuxFindWindowTextCache?
    }

    /// Panes read at once on one host. Each read has at most two commands in flight, its
    /// screen and history size, then one history chunk at a time, so find-window queues at
    /// most twice this many commands on a host's control stream ahead of a keystroke.
    nonisolated static let maximumReadsPerHost = 16
    /// How long after a host's activity snapshot a read must start for its text to be
    /// kept. `window_activity` counts whole seconds, so output in the snapshot's own second
    /// but after a read could leave the activity unchanged; a read that starts a second
    /// later sees everything up to then, and anything after it moves the activity on.
    nonisolated static let cacheableReadDelay: Duration = .seconds(1)

    /// Pane text kept across all panes; panes past it are not read.
    nonisolated static let maximumTextBytes = 64 * 1_024 * 1_024

    var query = "" {
        didSet { if query != oldValue { runSearch() } }
    }
    var options = RemoteTmuxFindWindowOptions() {
        didSet { if options != oldValue { runSearch() } }
    }
    private(set) var results: [RemoteTmuxFindWindowResult] = []
    /// Between ``open()`` and ``close()``.
    private(set) var isOpen = false
    private(set) var selectedIndex = 0
    /// Why the query can't run (a regex that does not compile).
    private(set) var queryError: String?
    private(set) var paneCount = 0
    /// Panes whose text has been read, or given up on.
    private(set) var settledPaneCount = 0
    /// Panes that could not be read or did not fit the memory budget.
    private(set) var unreadPaneCount = 0
    /// Panes read with their oldest history left out (``RemoteTmuxPaneText/isTruncated``),
    /// so content matches there may be missing.
    private(set) var truncatedPaneCount = 0
    /// Whether the panes come from more than one tmux server, so each row names its host.
    private(set) var showsHostLabels = false
    var isReadingHistory: Bool { settledPaneCount < paneCount }

    var selectedResult: RemoteTmuxFindWindowResult? {
        results.indices.contains(selectedIndex) ? results[selectedIndex] : nil
    }

    @ObservationIgnored private let environment: Environment
    /// The panes ``open()`` found, in tab order.
    @ObservationIgnored private var candidates: [RemoteTmuxFindWindowCandidate] = []
    @ObservationIgnored private var candidateIndexByID: [RemoteTmuxFindWindowCandidate.ID: Int] = [:]
    @ObservationIgnored private var texts: [RemoteTmuxFindWindowCandidate.ID: RemoteTmuxPaneText] = [:]
    @ObservationIgnored private let textBudgetBytes: Int
    @ObservationIgnored private let maximumReadsPerHost: Int
    @ObservationIgnored private let cacheableReadDelay: Duration
    @ObservationIgnored private let now: @MainActor () -> ContinuousClock.Instant
    @ObservationIgnored private var textBudget: RemoteTmuxFindWindowTextBudget
    @ObservationIgnored private var search: RemoteTmuxFindWindowSearch?
    @ObservationIgnored private var nameResults: [RemoteTmuxFindWindowResult] = []
    /// Each pane's content hits, by its index in ``candidates``.
    @ObservationIgnored private var contentResults: [Int: [RemoteTmuxFindWindowResult]] = [:]
    /// Indexes of the panes with content hits, ascending, so publishing walks only those.
    @ObservationIgnored private var contentPaneIndexes: [Int] = []
    /// The last pane whose hits made the published list, once the list reached
    /// ``RemoteTmuxFindWindowSearch/maximumContentHits``; hits from panes after it change nothing.
    @ObservationIgnored private var lastListedContentPaneIndex: Int?
    /// The result that was selected when the list was cleared for names and titles still
    /// being matched, so the selection can return to it when they arrive.
    @ObservationIgnored private var heldSelectionID: RemoteTmuxFindWindowResult.ID?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var paneSearchTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var readTasks: [Task<Void, Never>] = []

    init(
        environment: Environment,
        maximumTextBytes: Int = RemoteTmuxFindWindowModel.maximumTextBytes,
        maximumReadsPerHost: Int = RemoteTmuxFindWindowModel.maximumReadsPerHost,
        cacheableReadDelay: Duration = RemoteTmuxFindWindowModel.cacheableReadDelay,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { .now }
    ) {
        self.environment = environment
        self.textBudgetBytes = maximumTextBytes
        self.maximumReadsPerHost = max(1, maximumReadsPerHost)
        self.cacheableReadDelay = cacheableReadDelay
        self.now = now
        self.textBudget = RemoteTmuxFindWindowTextBudget(bytes: maximumTextBytes)
    }

    /// Snapshots the panes, starts reading their text and runs the current query.
    func open() {
        close()
        isOpen = true
        candidates = environment.candidates().sorted { $0.order < $1.order }
        candidateIndexByID = Dictionary(
            candidates.enumerated().map { ($1.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        // A window linked into several mirrored sessions lists its panes once per session;
        // texts and hits are kept by pane, so each pane is read once.
        var seen = Set<RemoteTmuxFindWindowCandidate.ID>()
        let distinct = candidates.filter { seen.insert($0.id).inserted }
        paneCount = distinct.count
        showsHostLabels = Set(candidates.map(\.id.hostKey)).count > 1
        settledPaneCount = 0
        unreadPaneCount = 0
        truncatedPaneCount = 0
        texts = [:]
        textBudget = RemoteTmuxFindWindowTextBudget(bytes: textBudgetBytes)
        runSearch()
        var hostOrder: [String] = []
        var panesByHost: [String: [RemoteTmuxFindWindowCandidate]] = [:]
        for candidate in distinct {
            if panesByHost[candidate.id.hostKey] == nil { hostOrder.append(candidate.id.hostKey) }
            panesByHost[candidate.id.hostKey, default: []].append(candidate)
        }
        environment.textCache?.keepOnly(Set(candidates.map(\.id)))
        readTasks = hostOrder.compactMap { host in panesByHost[host].map { (host, $0) } }.map { host, panes in
            Task { @MainActor [weak self] in
                await self?.readHost(host, panes: panes)
            }
        }
    }

    /// Reads one host's panes in ``readOrder(_:activity:)``, up to ``maximumReadsPerHost`` at
    /// once, taking a pane's kept text instead of reading it when the pane is unchanged.
    private func readHost(_ hostKey: String, panes: [RemoteTmuxFindWindowCandidate]) async {
        let activity = await environment.paneActivity(hostKey)
        guard !Task.isCancelled else { return }
        // Taken after the reply, so a read that starts a full delay later also runs on the
        // tmux server at least that long after it filled in the snapshot.
        let snapshotAt = now()
        let queue = PaneQueue()
        queue.panes = Self.readOrder(panes, activity: activity)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<min(maximumReadsPerHost, queue.panes.count) {
                group.addTask { @MainActor [weak self] in
                    while let pane = queue.next() {
                        guard let self, !Task.isCancelled else { return }
                        await self.read(pane, activity: activity?[pane.paneId], snapshotAt: snapshotAt)
                    }
                }
            }
        }
    }

    /// The focused workspace's panes first, then the most recently active, then tab order.
    static func readOrder(
        _ panes: [RemoteTmuxFindWindowCandidate],
        activity: [Int: RemoteTmuxPaneActivity]?
    ) -> [RemoteTmuxFindWindowCandidate] {
        panes.enumerated().sorted { lhs, rhs in
            if lhs.element.isInFocusedWorkspace != rhs.element.isInFocusedWorkspace {
                return lhs.element.isInFocusedWorkspace
            }
            let left = activity?[lhs.element.paneId]?.windowActivity ?? .min
            let right = activity?[rhs.element.paneId]?.windowActivity ?? .min
            if left != right { return left > right }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// The panes one host still has to read, handed out one at a time to its readers.
    @MainActor
    private final class PaneQueue {
        var panes: [RemoteTmuxFindWindowCandidate] = []
        private var nextIndex = 0

        func next() -> RemoteTmuxFindWindowCandidate? {
            guard nextIndex < panes.count else { return nil }
            defer { nextIndex += 1 }
            return panes[nextIndex]
        }
    }

    /// Stops reading and matching.
    func close() {
        isOpen = false
        readTasks.forEach { $0.cancel() }
        readTasks = []
        searchTask?.cancel()
        searchTask = nil
        paneSearchTasks.forEach { $0.cancel() }
        paneSearchTasks = []
        heldSelectionID = nil
    }

    func moveSelection(by delta: Int) {
        guard !results.isEmpty else { return }
        heldSelectionID = nil
        selectedIndex = min(max(0, selectedIndex + delta), results.count - 1)
    }

    func select(_ result: RemoteTmuxFindWindowResult) {
        if let index = results.firstIndex(where: { $0.id == result.id }) {
            heldSelectionID = nil
            selectedIndex = index
        }
    }

    /// Jumps to the selected result. Returns false when nothing is selected.
    @discardableResult
    func activateSelection() -> Bool {
        guard let result = selectedResult else { return false }
        close()
        environment.jump(result)
        return true
    }

    /// Settles one pane from its kept text when the pane is unchanged and the text fits the
    /// budget, and otherwise reads it, which keeps the newest rows that fit.
    private func read(
        _ candidate: RemoteTmuxFindWindowCandidate,
        activity: RemoteTmuxPaneActivity?,
        snapshotAt: ContinuousClock.Instant
    ) async {
        if let activity,
           let kept = environment.textCache?.text(for: candidate.id, activity: activity),
           textBudget.take(RemoteTmuxFindWindowTextCache.byteCount(of: kept)) {
            settle(candidate, text: kept)
            return
        }
        guard textBudget.remaining > 0 else {
            settle(candidate, text: nil)
            return
        }
        let startedAt = now()
        let text = await environment.readText(candidate, textBudget)
        guard !Task.isCancelled else { return }
        // Text cut short depends on what else this opening read, so it is not kept. A pane
        // read again without keeping its text loses the old text, which can't match again.
        if let text, !text.isTruncated, let activity, startedAt - snapshotAt >= cacheableReadDelay {
            environment.textCache?.store(text, for: candidate.id, activity: activity)
        } else {
            environment.textCache?.remove(candidate.id)
        }
        settle(candidate, text: text)
    }

    /// Counts a pane as done and searches its text; nil when it could not be read or kept.
    private func settle(_ candidate: RemoteTmuxFindWindowCandidate, text: RemoteTmuxPaneText?) {
        settledPaneCount += 1
        guard let text else {
            unreadPaneCount += 1
            return
        }
        if text.isTruncated { truncatedPaneCount += 1 }
        texts[candidate.id] = text
        searchContents(of: candidate, text: text)
    }

    private func runSearch() {
        generation &+= 1
        searchTask?.cancel()
        paneSearchTasks.forEach { $0.cancel() }
        paneSearchTasks = []
        contentResults = [:]
        contentPaneIndexes = []
        do {
            search = try RemoteTmuxFindWindowSearch(query: query, options: options)
            queryError = nil
        } catch {
            search = nil
            queryError = String(describing: error)
        }
        guard let search else {
            nameResults = []
            publish()
            return
        }
        // A glob or regex runs as long as its pattern makes it, and a regex that backtracks
        // on a long title stops only when its task is cancelled, so those match names and
        // titles in the search task below, which the next keystroke cancels. Fuzzy matching
        // costs at most a title's length times the query's, so it answers right away.
        let matchesNamesInTask = !search.isEmpty && options.syntax != .text
        if matchesNamesInTask {
            if heldSelectionID == nil { heldSelectionID = selectedResult?.id }
            nameResults = []
        } else {
            nameResults = search.nameAndTitleResults(in: candidates)
        }
        publish()
        if !matchesNamesInTask { heldSelectionID = nil }
        let searchesContents = !search.isEmpty && options.matchesContents && !texts.isEmpty
        guard matchesNamesInTask || searchesContents else { return }
        let generation = generation
        let candidates = candidates
        let panes = searchesContents
            ? candidates.compactMap { candidate in texts[candidate.id].map { (candidate, $0) } }
            : []
        searchTask = Task.detached(priority: .userInitiated) { [weak self] in
            if matchesNamesInTask {
                let names = search.nameAndTitleResults(in: candidates)
                guard !Task.isCancelled else { return }
                await self?.setNameResults(names, generation: generation)
            }
            guard !panes.isEmpty else { return }
            var found: [RemoteTmuxFindWindowCandidate.ID: [RemoteTmuxFindWindowResult]] = [:]
            for (candidate, text) in panes {
                guard !Task.isCancelled else { return }
                found[candidate.id] = search.contentResults(for: candidate, text: text)
            }
            await self?.mergeContentResults(found, generation: generation)
        }
    }

    private func setNameResults(_ names: [RemoteTmuxFindWindowResult], generation: Int) {
        guard generation == self.generation else { return }
        nameResults = names
        publish()
        heldSelectionID = nil
    }

    private func searchContents(of candidate: RemoteTmuxFindWindowCandidate, text: RemoteTmuxPaneText) {
        guard let search, !search.isEmpty, options.matchesContents else { return }
        let generation = generation
        paneSearchTasks.append(Task.detached(priority: .userInitiated) { [weak self] in
            let found = search.contentResults(for: candidate, text: text)
            guard !Task.isCancelled else { return }
            await self?.mergeContentResults([candidate.id: found], generation: generation)
        })
    }

    private func mergeContentResults(
        _ found: [RemoteTmuxFindWindowCandidate.ID: [RemoteTmuxFindWindowResult]],
        generation: Int
    ) {
        guard generation == self.generation else { return }
        var changesList = false
        for (id, hits) in found {
            guard let index = candidateIndexByID[id] else { continue }
            let hadHits = contentResults[index] != nil
            contentResults[index] = hits.isEmpty ? nil : hits
            // A full list already ends at an earlier pane, so this pane's hits would not show.
            if lastListedContentPaneIndex.map({ index <= $0 }) ?? true { changesList = true }
            switch (hadHits, hits.isEmpty) {
            case (false, false): contentPaneIndexes.insert(index, at: insertionPoint(of: index))
            case (true, true): contentPaneIndexes.removeAll { $0 == index }
            default: break
            }
        }
        if changesList { publish() }
    }

    /// Where `index` goes in ``contentPaneIndexes`` to keep it ascending.
    private func insertionPoint(of index: Int) -> Int {
        var low = 0
        var high = contentPaneIndexes.count
        while low < high {
            let middle = (low + high) / 2
            if contentPaneIndexes[middle] < index { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// Names and titles first, then content hits in tab order, keeping the
    /// selection on the same result when it is still there. Walks only panes with hits,
    /// and stops once the list holds ``RemoteTmuxFindWindowSearch/maximumContentHits``.
    private func publish() {
        let selectedID = heldSelectionID ?? selectedResult?.id
        var merged = nameResults
        var contentCount = 0
        lastListedContentPaneIndex = nil
        for index in contentPaneIndexes {
            guard let hits = contentResults[index] else { continue }
            let kept = hits.prefix(RemoteTmuxFindWindowSearch.maximumContentHits - contentCount)
            contentCount += kept.count
            merged.append(contentsOf: kept)
            if contentCount >= RemoteTmuxFindWindowSearch.maximumContentHits {
                lastListedContentPaneIndex = index
                break
            }
        }
        results = merged
        selectedIndex = selectedID.flatMap { id in merged.firstIndex { $0.id == id } } ?? 0
    }
}
