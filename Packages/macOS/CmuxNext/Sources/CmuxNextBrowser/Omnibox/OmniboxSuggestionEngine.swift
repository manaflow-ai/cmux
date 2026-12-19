public import Foundation

/// One query of one omnibar: its text, its generation, and the gate that
/// says whether the generation is still the newest.
public nonisolated struct OmniboxRequest: Sendable {
    public var text: String
    public var generation: UInt64
    public var gate: OmniboxGenerationGate
    /// The tab that asks (never offered as its own Switch to Tab row).
    public var tabKey: String?
    /// The asking tab is a Chromium tab: its rows may name Chromium's own
    /// pages (`chrome://` completions, OmniboxInternalPages).
    public var allowsChromiumSchemes = false

    public init(text: String, generation: UInt64, gate: OmniboxGenerationGate, tabKey: String? = nil) {
        self.text = text
        self.generation = generation
        self.gate = gate
        self.tabKey = tabKey
    }
}

/// Rows of one query as they become ready.
public nonisolated enum OmniboxDelivery: Equatable, Sendable {
    /// Phase A: what-you-typed and the local rows. Replaces the rows.
    case local([BrowserSuggestion])
    /// Phase B: remote rows, merged by `OmniboxMerge` into a card of at most `capacity` rows.
    case more([BrowserSuggestion], capacity: Int)

    /// A stream that ends with no rows.
    public static var finished: AsyncStream<OmniboxDelivery> {
        let (stream, continuation) = AsyncStream.makeStream(of: OmniboxDelivery.self, bufferingPolicy: .bufferingNewest(1))
        continuation.finish()
        return stream
    }
}

/// Builds the dropdown for every omnibar of one browser profile
/// (plans/cmux-next/omnibar-suggestions.md). Phase A runs on `local`, an
/// actor that owns the quick history index fed by `history`, bookmarks and
/// open tabs; `providers` are other local row sources of the App, merged
/// into the phase A rows.
public final class OmniboxSuggestionEngine {
    public var resolver: OmniboxResolver
    public var providers: [any BrowserSuggestionProvider]
    public var maxResults: Int
    /// Enabled sources in tie-break order (`browser.omnibar.sources`).
    public var sources: [OmniboxSource] = OmniboxSource.defaultOrder + [.calculator]
    /// `browser.omnibar.inlineAutocomplete`.
    public var inlineAutocomplete = true
    /// The last open-tab change sent to the index; each waits for the one before it, so they apply in order.
    private var openTabTask: Task<Void, Never>?
    /// Reveals the tab of a chosen Switch to Tab row (the App's tab search path).
    public var revealTab: (String) -> Void = { _ in }
    /// Handles a deliberate commit in the app, outside browser navigation.
    public var openCmuxLink: (String, Bool) -> Void = { _, _ in }
    /// A local destination's strip title and workspace. Nil for a target the app can't name here.
    public var cmuxLinkPreview: (URL) -> (title: String, workspace: String?)? = { _ in nil }
    /// Phase B: remote search suggestions (off until the App gives a fetcher).
    public var remote = OmniboxRemoteConfiguration()
    /// Checks whether a bare typed word is an intranet host (`wiki`); nil
    /// (the default, and tests) never asks DNS, so a bare word searches.
    public var intranetProbe: IntranetHostProbe?
    /// How this engine's omnibars show addresses, and their menu's settings hooks.
    public let display = OmnibarDisplay()
    public let local: OmniboxLocalIndex
    public private(set) var history: (any OmniboxHistorySource)?
    var now: () -> Date = Date.init
    private var historyToken: Int?
    /// History changes not yet applied to `local`, oldest first.
    private var pendingChanges: [OmniboxHistoryChange] = []
    private var awaitingSnapshot = false
    private var pumpTask: Task<Void, Never>?
    private var snapshotTask: Task<Void, Never>?
    private var bookmarkTask: Task<Void, Never>?
    /// URLs (dedupe keys) Shift-Deleted whose removal the history owner has
    /// not echoed into the index yet: they stay out of every result (a
    /// pending intent), so an owner that answers late (H3) never shows them again.
    private(set) var pendingDeletes: Set<String> = []

    public init(resolver: OmniboxResolver = OmniboxResolver(), providers: [any BrowserSuggestionProvider] = [], maxResults: Int = 6,
                history: (any OmniboxHistorySource)? = nil) {
        self.resolver = resolver
        self.providers = providers
        self.maxResults = maxResults
        local = OmniboxLocalIndex()
        if let history { attach(history) }
    }

    /// Follows `source` from now on: its changes queue at once, its snapshot
    /// goes first, and one apply at a time keeps them in order.
    public func attach(_ source: any OmniboxHistorySource) {
        if let historyToken { history?.stopObserving(historyToken) }
        history = source
        awaitingSnapshot = true
        pendingChanges = []
        historyToken = source.observe { [weak self] change in self?.enqueue(change) }
        snapshotTask = Task { [weak self, weak source] in
            guard let rows = await source?.snapshot(), let self else { return }
            pendingChanges.insert(.reset(rows), at: 0)
            awaitingSnapshot = false
            pump()
        }
    }

    /// Tab `row.key` of the profile is open on `row.url` (Switch to Tab rows). The App calls it when a tab opens,
    /// navigates or is retitled, never per key (Chrome's open-tab provider follows tab events the same way).
    public func setOpenTab(_ row: OmniboxTabRow) {
        let local = self.local, now = self.now(), previous = openTabTask
        openTabTask = Task {
            await previous?.value
            await local.setOpenTab(row, now: now)
        }
    }

    /// Tab `key` closed or no longer shows a page a Switch to Tab row can name.
    public func removeOpenTab(_ key: String) {
        let local = self.local, now = self.now(), previous = openTabTask
        openTabTask = Task {
            await previous?.value
            await local.removeOpenTab(key, now: now)
        }
    }

    /// Returns once every open-tab change sent so far is in the index (tests).
    public func openTabsSettled() async {
        await openTabTask?.value
    }

    /// Every bookmark of the profile (the App's bookmark feed). Each set
    /// waits for the one before it, so the newest wins.
    public func setBookmarks(_ rows: [OmniboxHistoryRow]) {
        let local = self.local, now = self.now(), previous = bookmarkTask
        bookmarkTask = Task {
            await previous?.value
            await local.setBookmarks(rows, now: now)
        }
    }

    /// Retain the full destination, even for open tabs. Selection goes through the same link
    /// handler as Return (including session turn anchors and recovery if the tab closed).
    private func cmuxLinkRow(_ url: URL) -> BrowserSuggestion {
        let preview = remote.isPrivate ? nil : cmuxLinkPreview(url)
        let detail = preview?.workspace.map { "\(Strings.switchToTab) · \($0)" } ?? "cmux"
        var row = BrowserSuggestion(kind: .navigate, title: preview?.title ?? BrowserURLDisplay.displayText(for: url),
                                    detail: detail, url: url, score: 1000)
        row.isWhatYouTyped = true
        row.inlineCompletable = false
        return row
    }

    /// Rows of `request` as they become ready. Cancelling the iteration
    /// (the controller's next query) cancels the work.
    public func deliveries(for request: OmniboxRequest) -> AsyncStream<OmniboxDelivery> {
        let (stream, continuation) = AsyncStream.makeStream(of: OmniboxDelivery.self, bufferingPolicy: .bufferingNewest(8))
        let text = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        // An app link only needs a local description. Never pass the input to providers, DNS or search.
        if BrowserURLResolver.containsCmuxLink(text) {
            if request.gate.isCurrent(request.generation) {
                let rows = BrowserURLResolver.cmuxLinkURL(text).map { [cmuxLinkRow($0)] } ?? []
                continuation.yield(.local(rows))
            }
            continuation.finish()
            return stream
        }
        var resolver = self.resolver
        resolver.urlResolver.allowsChromiumSchemes = request.allowsChromiumSchemes
        let query = OmniboxLocalQuery(
            generation: request.generation, gate: request.gate, text: text, resolver: resolver, maxRows: maxResults,
            sources: sources, inlineAutocomplete: inlineAutocomplete, excludedTab: request.tabKey, now: now()
        )
        let local = self.local, providers = self.providers, maxRows = maxResults
        let remote = sources.contains(.search) && self.remote.enabled && OmniboxRemoteSuggestions.allows(text, resolver: resolver)
            ? self.remote : nil
        let engine = resolver.searchEngine, hidden = pendingDeletes
        let probe = IntranetHostProbe.candidate(text) == nil ? nil : intranetProbe
        // The words the rows answer: a forced search's query without its `?`.
        let input = if case .search(let words, _)? = resolver.destination(for: text) { words } else { text }
        let intranetHosts = resolver.intranetHosts
        let task = Task {
            guard var rows = await local.run(query) else { return continuation.finish() }
            if !hidden.isEmpty { rows.removeAll { $0.kind == .history && hidden.contains(BrowserHistoryRanker.dedupeKey(for: $0.url)) } }
            var extra: [BrowserSuggestion] = []
            if !providers.isEmpty, !text.isEmpty {
                for provider in providers {
                    if Task.isCancelled { return continuation.finish() }
                    extra += await provider.suggestions(for: text)
                }
                rows = OmniboxPhaseA.merging(rows, extra, maxRows: maxRows)
            }
            guard !Task.isCancelled, request.gate.isCurrent(request.generation) else { return continuation.finish() }
            continuation.yield(.local(OmniboxEmphasis.stamped(rows, input: input)))
            // A bare word: ask DNS (bounded by the probe's timeout); when the
            // answer changes what the word is, the rows lead with the new answer.
            if let probe {
                let resolves = await probe.resolves(text)
                if resolves != intranetHosts.isIntranetHost(text) {
                    intranetHosts.record(text, resolves: resolves)
                    guard var fresh = await local.run(query), !Task.isCancelled, request.gate.isCurrent(request.generation) else {
                        return continuation.finish()
                    }
                    if !hidden.isEmpty { fresh.removeAll { $0.kind == .history && hidden.contains(BrowserHistoryRanker.dedupeKey(for: $0.url)) } }
                    rows = extra.isEmpty ? fresh : OmniboxPhaseA.merging(fresh, extra, maxRows: maxRows)
                    continuation.yield(.local(OmniboxEmphasis.stamped(rows, input: input)))
                }
            }
            let answer = rows.first { $0.kind == .answer }?.content
            if let remote, let more = await Self.remoteRows(text, engine: engine, remote: remote, answer: answer),
               !Task.isCancelled, request.gate.isCurrent(request.generation) {
                continuation.yield(.more(OmniboxEmphasis.stamped(more, input: input), capacity: maxRows))
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    /// Every row of one query once all phases finished (tests, one-shot callers).
    public func suggestions(for text: String) async -> [BrowserSuggestion] {
        let gate = OmniboxGenerationGate()
        gate.begin(1)
        var rows: [BrowserSuggestion] = []
        for await delivery in deliveries(for: OmniboxRequest(text: text, generation: 1, gate: gate)) {
            switch delivery {
            case .local(let local): rows = local
            case .more(let more, let capacity): rows = OmniboxMerge.merge(visible: rows, highlight: 0, incoming: more, capacity: capacity)
            }
        }
        return rows
    }

    /// Shift-Delete on a history row: the history source forgets `url`, and
    /// every provider that can forget it does (Chromium `AutocompleteController::DeleteMatch`).
    public func deleteSuggestion(_ url: URL) {
        if history != nil { pendingDeletes.insert(BrowserHistoryRanker.dedupeKey(for: url)) }
        history?.delete(url)
        for case let provider as any BrowserSuggestionDeleting in providers {
            provider.deleteSuggestion(url)
        }
    }

    /// The App's settings for this engine.
    public func apply(_ configuration: OmniboxConfiguration) {
        resolver.searchEngine = configuration.searchEngine
        remote.enabled = configuration.remoteSuggestions
        inlineAutocomplete = configuration.inlineAutocomplete
        maxResults = configuration.maxRows
        sources = OmniboxSource.defaultOrder + (configuration.calculator ? [.calculator] : [])
        if display.showsFullURLs != configuration.showFullURLs { display.showsFullURLs = configuration.showFullURLs }
        if display.quietIcons != configuration.quietIcons { display.quietIcons = configuration.quietIcons }
    }

    /// Enter loaded typed text as `url`.
    public func noteTyped(_ url: URL) {
        history?.noteTyped(url)
    }

    // MARK: History pump

    private func enqueue(_ change: OmniboxHistoryChange) {
        pendingChanges.append(change)
        pump()
    }

    private func pump() {
        guard pumpTask == nil, !awaitingSnapshot, !pendingChanges.isEmpty else { return }
        let batch = pendingChanges
        pendingChanges = []
        let local = self.local, now = self.now()
        pumpTask = Task { [weak self] in
            await local.apply(batch, now: now)
            self?.applied(batch)
            self?.pumpTask = nil
            self?.pump()
        }
    }

    /// A pending delete ends when the index has applied the owner's removal
    /// (or a snapshot without the URL).
    private func applied(_ batch: [OmniboxHistoryChange]) {
        guard !pendingDeletes.isEmpty else { return }
        for change in batch {
            switch change {
            case .remove(let urls): pendingDeletes.subtract(urls.map(BrowserHistoryRanker.dedupeKey(for:)))
            case .reset(let rows): pendingDeletes.formIntersection(rows.map { BrowserHistoryRanker.dedupeKey(for: $0.url) })
            case .upsert: break
            }
        }
    }
}
