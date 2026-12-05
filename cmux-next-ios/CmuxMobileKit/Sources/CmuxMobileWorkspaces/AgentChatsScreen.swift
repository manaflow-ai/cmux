#if os(iOS)
import CmuxAgentBrands
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileSupport
import CmuxSpinner
import Observation
import os
import SwiftUI

private let theme = CmuxMobileTheme.standard
private let searchLog = Logger(subsystem: "dev.cmux.mobile", category: "agent-chats-search")

#if DEBUG
/// Test-only (compiled out of Release): fleet rigs that cannot tap a simulator open Search Agent
/// Chats with `CMUX_MOBILE_AGENT_CHATS_QUERY` (typed words; `|` between keystroke bursts 120 ms
/// apart, faster than the typing pause, so only the last is asked) and `CMUX_MOBILE_AGENT_CHATS_SCOPE`
/// (`archived`).
enum AgentChatsDebugLaunch {
    static let current: (steps: [String], scope: AgentChatScope)? = {
        let env = ProcessInfo.processInfo.environment
        guard let query = env["CMUX_MOBILE_AGENT_CHATS_QUERY"] else { return nil }
        let scope: AgentChatScope = env["CMUX_MOBILE_AGENT_CHATS_SCOPE"] == "archived" ? .archived : .chats
        return (query.split(separator: "|", omittingEmptySubsequences: false).map(String.init), scope)
    }()
    @MainActor static var opened = false
}
#endif

/// The Chats list's state: the Mac's chats a page at a time, which ones show (Chats or
/// Archived, and the search), and what is being done to one.
@MainActor
@Observable
public final class AgentChatsModel {
    public enum Phase: Equatable {
        case loading
        case loaded
        case failed(String)
    }

    public private(set) var phase: Phase = .loading
    public private(set) var chats: [AgentChatListing] = []
    public private(set) var nextCursor: String?
    public private(set) var loadingMore = false
    /// The first page is being read again over the rows shown (the ones this run kept): the
    /// list shows that it is updating. A pull to refresh shows its own progress instead.
    public private(set) var refreshing = false
    public var scope: AgentChatScope = .chats
    public var query = ""
    /// The Mac's answer to the last search it was asked (CHATS-SEARCH, ``searchOnMac(refresh:)``):
    /// its matches over every chat it has, a page at a time. The list shows them while it shows that
    /// search; nil when no search is shown.
    public private(set) var found: AgentChatsFound?
    /// The search the Mac is being asked now (its first page): the list's edge says it loads, and
    /// "No Results" waits for the answer.
    public private(set) var searchingFor: AgentChatSearch?
    /// Moves on each search asked: an older search's answer, landing after a newer one was asked,
    /// is dropped (the latest query wins).
    @ObservationIgnored private var searchGeneration = 0
    /// The search shown waits for a Mac it can't reach, as the list waits (``ConnectionPatience``):
    /// past ``ConnectionPatience/quietFor`` the list's quiet line says it reconnects, and past
    /// ``ConnectionPatience/giveUpAfter`` that it shows the chats from earlier (the rows this phone
    /// holds, filtered). Never a banner, never "No Results" for a Mac that is only asleep.
    public private(set) var searchReconnecting = false
    public private(set) var searchStale = false
    /// Since when the search shown could not reach the Mac (nil: it could), how many times it asked
    /// again, and its next ask (``searchInterrupted(_:_:)``).
    @ObservationIgnored private var searchInterruptedSince: ContinuousClock.Instant?
    @ObservationIgnored private var searchRetryAttempt = 0
    @ObservationIgnored private var searchRetryTask: Task<Void, Never>?
    /// The chat being opened or archived (its row shows progress; others wait).
    public private(set) var busyID: String?
    /// A refusal to show (an alert).
    public var failure: String?
    /// The connection to the Mac dropped or went quiet (``ConnectionInterrupted``): the list keeps
    /// its rows (or its loading state), says it is reconnecting, and asks again on its own. Past
    /// ``ConnectionPatience/giveUpAfter`` an empty list says what to do; a list with rows keeps
    /// them, says they are from earlier (``stale``), and keeps asking.
    public private(set) var reconnecting = false
    /// The rows shown are the last ones read: the Mac stayed unreachable past the bound.
    public private(set) var stale = false
    @ObservationIgnored private var interruptedSince: ContinuousClock.Instant?
    @ObservationIgnored private var retryAttempt = 0
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    /// The clock the quiet retries read and wait on (tests pass their own).
    @ObservationIgnored var now: @Sendable () -> ContinuousClock.Instant = { .now }
    @ObservationIgnored var pause: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    @ObservationIgnored private let macID: String
    /// Moves on each first-page load: a page asked for before it is dropped (a pull to refresh
    /// while Show Older Chats loads must never append a page after the new first page's cursor).
    @ObservationIgnored private var listGeneration = 0
    /// A first-page load is in flight: Show Older Chats waits for its cursor (the old one would
    /// append a page after the new first page and skip the ones between).
    @ObservationIgnored private var loadingFirstPage = false
    @ObservationIgnored private weak var backend: (any AgentChatsBackend)?
    /// Each Mac's chats as this run last listed them: a list opened again starts from them.
    @ObservationIgnored private let memory: AgentChatsMemory?
    /// The backend's live revision the rows are current to (nil: no page read yet).
    @ObservationIgnored private var liveSeen: Int?
    /// Each chat's row, by id: a live change finds its row without a scan.
    @ObservationIgnored private var positions: [String: Int] = [:]
    @ObservationIgnored private var positionsValid = false
    /// Chats told live that a read of the newest page did not list (a peer's, a subagent's, a side
    /// chat: acpmux leaves them out of the list): never read for again.
    @ObservationIgnored private var unlisted: Set<String> = []
    /// The read of the newest page a chat told live but not listed asks for (one at a time).
    @ObservationIgnored private(set) var headRead: Task<Void, Never>?
    /// Another such chat was told while it ran: it reads once more.
    @ObservationIgnored private var headAgain = false
    /// The chats told but not listed that the next read of the newest page is for.
    @ObservationIgnored private var toldUnlisted: Set<String> = []

    /// Starts from the chats `memory` kept for the Mac (shown at once, then read again by
    /// ``load()``), else from the loading state.
    public init(macID: String, backend: (any AgentChatsBackend)?, memory: AgentChatsMemory? = .shared) {
        self.macID = macID
        self.backend = backend
        self.memory = memory
        if !macID.isEmpty, let kept = memory?.page(for: macID) {
            chats = kept.chats
            nextCursor = kept.nextCursor
            phase = .loaded
        }
    }

    /// The chats listed now are what a list opened again starts from.
    private func remember() {
        guard !macID.isEmpty, phase == .loaded else { return }
        memory?.keep(AgentChatPage(chats: chats, nextCursor: nextCursor), for: macID)
    }

    /// The rows the list shows now: the Mac's matches once it answered the search shown, else the
    /// rows this phone holds, filtered (a plain list, a Mac that can't search, or the search's first
    /// page still on its way). While new words are on their way to the Mac, the last answer's rows
    /// that match them stay too: narrowing a search never empties the list for a round trip (rows
    /// from past the pages held would vanish, then come back), and none that doesn't match shows.
    public var visible: [AgentChatListing] {
        let held = AgentChatListing.filter(chats, scope: scope, query: query)
        guard let search = shownSearch, let found, found.failure == nil, found.search.archived == search.archived else { return held }
        // A chat archived or unarchived since moves to the other scope.
        if found.search == search { return found.chats.filter { $0.archived == search.archived } }
        return AgentChatListing.filter(found.chats, scope: scope, query: query).mergingNewestFirst(held)
    }

    /// The first page (again, for pull to refresh: `pulled`, whose own control shows progress).
    /// A search shown is asked of the Mac again too.
    public func load(pulled: Bool = false) async {
        // Asked for by the person (or the screen opening): the patience starts over.
        retryTask?.cancel()
        retryTask = nil
        interruptedSince = nil
        retryAttempt = 0
        await loadFirstPage(pulled: pulled)
    }

    private func loadFirstPage(pulled: Bool) async {
        guard let backend else {
            phase = .failed("Not connected to the Mac.")
            return
        }
        // A pull keeps the list on screen: its refresh control shows the read, and the list owns the
        // pull's task (the loading page would replace it and cancel the read).
        if chats.isEmpty, !pulled { phase = .loading }
        listGeneration &+= 1
        let generation = listGeneration
        // Changes told while the page is read are laid over it once it lands.
        let revision = backend.agentChatsRevision(on: macID)
        loadingFirstPage = true
        refreshing = !chats.isEmpty && !pulled
        defer {
            if generation == listGeneration {
                loadingFirstPage = false
                refreshing = false
            }
        }
        do {
            let page = try await backend.agentChats(on: macID, cursor: nil)
            guard generation == listGeneration else { return }
            if let merged = chats.mergingFirstChatsPage(page.chats, hasMore: page.nextCursor != nil) {
                // Opened again (or pulled) while older pages were read: they stay, and so does the
                // reader in them; the next cursor still reads after them.
                chats = merged
            } else {
                chats = page.chats.uniqueChats()
                nextCursor = page.nextCursor
            }
            positionsValid = false
            phase = .loaded
            reconnecting = false
            stale = false
            interruptedSince = nil
            retryAttempt = 0
            unlisted = []
            if liveSeen.map({ $0 > revision }) ?? true { liveSeen = revision }
            liveChanged()
            remember()
            // The search shown, once the Mac answers again: asked again for a pull; asked when it has
            // no answer yet (the Mac could not search when it was typed: the link was coming back) or
            // its answer failed; never twice while one is on its way (the screen's own ask).
            if shownSearch != nil, searchingFor == nil { await searchOnMac(refresh: pulled) }
        } catch is CancellationError {
        } catch let error as ConnectionInterrupted {
            guard generation == listGeneration else { return }
            interrupted(error)
        } catch {
            guard generation == listGeneration else { return }
            reconnecting = false
            let message = Self.message(error)
            if chats.isEmpty { phase = .failed(message) } else { failure = message }
        }
    }

    /// The connection is coming back: no alert, no failure page; the list asks again on its
    /// own, quickly at first. Only past the bound does an empty list say so.
    private func interrupted(_ error: ConnectionInterrupted) {
        let at = now()
        let since = interruptedSince ?? at
        interruptedSince = since
        let patient = since.duration(to: at) < ConnectionPatience.giveUpAfter
        if !patient, chats.isEmpty {
            reconnecting = false
            phase = .failed(Self.message(error))
            return
        }
        // Nothing shows for a blip shorter than the shared notice bound; the rows stay as they were.
        reconnecting = since.duration(to: at) >= ConnectionPatience.quietFor
        stale = !patient
        let delay = ConnectionPatience.delay(attempt: retryAttempt)
        retryAttempt += 1
        let pause = self.pause
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            do { try await pause(delay) } catch { return }
            await self?.loadFirstPage(pulled: false)
        }
    }

    /// The next page, after the ones loaded.
    public func loadMore() async {
        // A search the Mac answers pages its own matches; one on its way (or about to be asked)
        // reads no page of the list.
        if let search = shownSearch, found?.search == search || searchingFor == search || macSearches {
            await loadMoreFound(search)
            return
        }
        guard let backend, let cursor = nextCursor, !loadingMore, !loadingFirstPage else { return }
        loadingMore = true
        defer { loadingMore = false }
        let generation = listGeneration
        do {
            let page = try await backend.agentChats(on: macID, cursor: cursor)
            guard generation == listGeneration else { return }
            let known = Set(chats.map(\.id))
            chats += page.chats.uniqueChats().filter { !known.contains($0.id) }
            positionsValid = false
            nextCursor = page.nextCursor
            remember()
        } catch is ConnectionInterrupted {
            // The connection is coming back: Show Older Chats can be tapped again, no alert.
        } catch {
            guard generation == listGeneration else { return }
            failure = Self.message(error)
        }
    }

    // MARK: Live (CHATS-LIVE)

    /// The backend's live revision: the list's live follower reads it under observation, so each
    /// chat the Mac tells this phone about redraws only that follower, once per frame.
    var liveRevision: Int { backend?.agentChatsRevision(on: macID) ?? 0 }

    /// The Mac told this phone chats changed (once per frame at most, from ``AgentChatsLiveFollower``):
    /// each row told changed takes its new state in place (its Working and Needs-you dot, its
    /// title), by id; a chat told but not listed yet (started on the Mac, or an older one working
    /// again) reads the newest page once, merged over the head (``readHead()``). Rows never move
    /// here: what lands above the reader is counted by the list, not shown by moving it (SH-11).
    public func liveChanged() {
        guard let backend, phase == .loaded, let since = liveSeen else { return }
        let changes = backend.agentChatChanges(on: macID, since: since)
        guard changes.revision != since else { return }
        liveSeen = changes.revision
        // The chats told by name; nil: a page or a whole list landed, or the backend's revision
        // went back (another link's hub), so every row shown takes the state held for it.
        let named = changes.revision > since ? changes.ids : nil
        if !positionsValid {
            positions = Dictionary(chats.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
            positionsValid = true
        }
        let ids = named ?? Set(positions.keys)
        var next = chats
        var patched = false
        var removed: Set<String> = []
        var unknown: Set<String> = []
        for id in ids {
            guard let at = positions[id] else {
                // Told but not listed: a new chat at the top, unless a read already left it out.
                if named != nil, !unlisted.contains(id), let live = backend.liveAgentChat(id, on: macID), live.local {
                    unknown.insert(id)
                }
                continue
            }
            guard let live = backend.liveAgentChat(id, on: macID) else {
                // Told gone (purged on the Mac): its row goes. A full pass keeps rows the backend
                // doesn't hold (it may hold only the newest page).
                if named != nil { removed.insert(id) }
                continue
            }
            let chat = next[at]
            // A state older than the row's (a notice that went out before the page was built)
            // never takes a row back.
            if let was = chat.updatedAt, let told = live.updatedAt, told < was { continue }
            let updated = chat.applying(live)
            if updated != chat {
                next[at] = updated
                patched = true
            }
        }
        if !removed.isEmpty {
            next.removeAll { removed.contains($0.id) }
            positionsValid = false
        }
        if patched || !removed.isEmpty { chats = next }
        if found != nil { patchFound(named, backend: backend) }
        // A row that went changes the list a reopen starts from. A state patched in place does not
        // (the reopen reads the first page again at once): no write to the phone per change.
        if !removed.isEmpty { remember() }
        if !unknown.isEmpty {
            toldUnlisted.formUnion(unknown)
            readHead()
        }
    }

    /// The Mac's matches a search shows take what the Mac told, as the list's rows do: a told chat's
    /// state in place (`named`; nil: every match), and a chat told gone leaves. A match never moves.
    private func patchFound(_ named: Set<String>?, backend: any AgentChatsBackend) {
        guard var shown = found else { return }
        var changed = false
        shown.chats = shown.chats.compactMap { chat in
            guard named?.contains(chat.id) ?? true else { return chat }
            guard let live = backend.liveAgentChat(chat.id, on: macID) else {
                // Told gone (purged on the Mac); a full pass keeps a match the backend doesn't hold.
                changed = changed || named != nil
                return named == nil ? chat : nil
            }
            if let was = chat.updatedAt, let told = live.updatedAt, told < was { return chat }
            let updated = chat.applying(live)
            changed = changed || updated != chat
            return updated
        }
        if changed { found = shown }
    }

    /// The newest page, merged over the head: a chat started on the Mac shows at the top. One read
    /// at a time; a chat told while it runs reads once more after it. A failure says nothing (the
    /// next change, a pull or a reopen reads again).
    private func readHead() {
        guard headRead == nil else {
            headAgain = true
            return
        }
        headRead = Task { [weak self] in
            await self?.readHeadOnce()
            guard let self else { return }
            self.headRead = nil
            if self.headAgain {
                self.headAgain = false
                self.readHead()
            }
        }
    }

    private func readHeadOnce() async {
        guard let backend, !loadingFirstPage else { return }
        let generation = listGeneration
        // The chats told before this read: one it does not list is not the list's. One told while
        // it runs may be newer than its page, and is read for again.
        let asked = toldUnlisted
        toldUnlisted = []
        let revision = backend.agentChatsRevision(on: macID)
        guard let page = try? await backend.agentChats(on: macID, cursor: nil),
              generation == listGeneration, phase == .loaded else { return }
        if let merged = chats.mergingFirstChatsPage(page.chats, hasMore: page.nextCursor != nil) {
            chats = merged
        } else {
            // More new chats than a page (or the whole list): the page and its cursor replace the
            // list, as a first page read again does.
            listGeneration &+= 1
            chats = page.chats.uniqueChats()
            nextCursor = page.nextCursor
        }
        positionsValid = false
        unlisted.formUnion(asked.subtracting(page.chats.map(\.id)))
        if unlisted.count > 4096 { unlisted = asked.subtracting(page.chats.map(\.id)) }
        remember()
        if liveSeen.map({ $0 > revision }) ?? true { liveSeen = revision }
        liveChanged()
    }

    /// What the end of the list shows (the native list's Show Older Chats, or the search's state).
    /// A search the Mac answers ends as its matches do; one on its way (or about to be asked, from
    /// the keystroke, so neither "No Results" from the rows held nor a read of the list's own pages
    /// comes first) ends loading; the plain list (or a Mac that can't search) ends as its pages do.
    public var end: AgentChatsListEnd {
        if let search = shownSearch {
            if let found, found.search == search {
                if found.loadingMore { return .loadingMore }
                if let failure = found.failure { return .failed(failure) }
                return found.nextCursor == nil ? .end : .more
            }
            if searchingFor == search || macSearches {
                // Past the bound with no row held that matches: the list's own words for an
                // unreachable Mac in place of the matches (as an empty list says them); it still asks
                // again on its own. With rows, the quiet line above them says it instead.
                if searchStale, visible.isEmpty { return .failed(ConnectionInterrupted.message) }
                return searchReconnecting ? .waiting : .searching
            }
        }
        if loadingMore { return .loadingMore }
        return nextCursor == nil ? .end : .more
    }

    /// The chats working now (Stop All Agents' count): the list's rows and the Mac's matches for
    /// the search shown, once each, so a working match past the pages read is stopped too.
    public var activeChats: [AgentChatListing] {
        var seen = Set<String>()
        return (chats + (found?.chats ?? [])).filter { $0.isActive && !$0.archived && seen.insert($0.id).inserted }
    }

    /// The last Stop All Agents' result (its toast).
    public var stopResult: AgentChatsStopResult?
    public private(set) var stoppingAll = false

    /// Stop All Agents: each working chat stops; the list reads again, so each row says so.
    public func stopAll() async {
        guard let backend, !stoppingAll else { return }
        stoppingAll = true
        defer { stoppingAll = false }
        let result = await backend.stopAll(activeChats, on: macID)
        stopResult = result
        if result.stopped.isEmpty, !result.refused.isEmpty { theme.haptics.error() } else { theme.haptics.success() }
        await load()
    }

    /// Archive or Unarchive on the Mac; the row moves to the other list when the Mac says so.
    public func setArchived(_ chat: AgentChatListing, _ archived: Bool) async {
        guard let backend, busyID == nil else { return }
        busyID = chat.id
        defer { busyID = nil }
        do {
            let now = try await backend.setAgentChatArchived(chat, archived: archived, on: macID)
            if let index = chats.firstIndex(where: { $0.id == chat.id }) { chats[index] = now }
            if let index = found?.chats.firstIndex(where: { $0.id == chat.id }) { found?.chats[index] = now }
            remember()
            theme.haptics.success()
        } catch {
            failure = Self.message(error)
            theme.haptics.error()
        }
    }

    /// Runs `work` for `chat` with its row busy; its refusal is shown.
    func run(_ chat: AgentChatListing, _ work: () async -> String?) async {
        guard busyID == nil else { return }
        busyID = chat.id
        defer { busyID = nil }
        if let refusal = await work() { failure = refusal }
    }

    static func message(_ error: any Error) -> String {
        UserFacingError.message(error)
    }

    // MARK: Search (CHATS-SEARCH)

    /// How long typing pauses before its words are sent to the Mac: a word typed in a burst asks once.
    nonisolated static let typingPause: Duration = .milliseconds(200)

    /// The search the list shows (its words, or the Archived scope); nil for the plain Chats list.
    var shownSearch: AgentChatSearch? { AgentChatSearch(query: query, scope: scope) }

    /// Asks the Mac for the search shown (the screen runs it each time the words or the scope
    /// change): the first page of its matches over every chat it has. The list says "No Results"
    /// once the Mac answered none, one round trip, never after reading every chat; a match far down
    /// the list shows at once. Typing waits for a pause first, and the answer to an older search,
    /// landing after a newer one was asked, is dropped: the latest query wins. A Mac that can't
    /// search (an older acpmux) is asked nothing: the list filters the rows it holds, as before.
    /// `refresh`: asked again (a pull, or Try Again), at once. A Mac that can't be reached is waited
    /// for as the list waits (``ConnectionPatience``): nothing new for a blip, then the list's own
    /// "Reconnecting to your Mac…" line, and past the bound "Showing chats from earlier" over the rows
    /// held, while it asks again on its own until the Mac answers.
    public func searchOnMac(refresh: Bool = false) async {
        // This ask replaces a scheduled one; it is quick to ask again after it, as for new words.
        searchRetryTask?.cancel()
        searchRetryTask = nil
        searchRetryAttempt = 0
        if refresh {
            // Asked again by the person (a pull, Try Again): the patience starts over, as the list's
            // does. New words keep it: a Mac known to be away is still away, so they say so at once.
            searchInterruptedSince = nil
            searchReconnecting = false
            searchStale = false
        }
        await askMac(refresh: refresh)
    }

    private func askMac(refresh: Bool) async {
        guard let search = shownSearch, let backend, backend.searchesAgentChats(on: macID) else {
            // No search shown: its matches are let go, and an answer still on its way with them.
            searchGeneration &+= 1
            found = nil
            searchingFor = nil
            searchInterruptedSince = nil
            searchReconnecting = false
            searchStale = false
            return
        }
        // Back to a search already answered: that answer shows, and one still on its way for another
        // search (typed since) is dropped, never laid over it.
        if !refresh, let found, found.search == search, found.failure == nil {
            searchGeneration &+= 1
            searchingFor = nil
            return
        }
        searchGeneration &+= 1
        let generation = searchGeneration
        searchingFor = search
        // Asked again after a stop: the edge loads again rather than showing the stop.
        if found?.search == search, found?.failure == Self.stoppedMessage { found = nil }
        defer {
            if generation == searchGeneration { searchingFor = nil }
        }
        if !refresh, !search.query.isEmpty {
            do { try await pause(Self.typingPause) } catch {
                stopped(search, generation: generation)
                return
            }
        }
        // Changes told while the page is read are laid over it once it lands (as the list's own).
        let revision = backend.agentChatsRevision(on: macID)
        let asked = ContinuousClock.now
        do {
            let page = try await backend.agentChats(on: macID, matching: search, cursor: nil)
            let took = asked.duration(to: .now).components
            let ms = Double(took.seconds) * 1000 + Double(took.attoseconds) / 1e15
            // The words never go to the log: only their size, the scope and the answer's.
            searchLog.info("agent chats search: \(page.chats.count, privacy: .public) matches\(page.nextCursor == nil ? "" : "+", privacy: .public) in \(Int(ms), privacy: .public) ms (\(search.query.count, privacy: .public) chars, archived \(search.archived, privacy: .public), one round trip)")
            // Only the answer to the search shown now lands (the latest query wins).
            guard generation == searchGeneration, shownSearch == search else { return }
            found = AgentChatsFound(search: search, chats: page.chats, nextCursor: page.nextCursor)
            searchInterruptedSince = nil
            searchRetryAttempt = 0
            searchReconnecting = false
            searchStale = false
            let told = backend.agentChatChanges(on: macID, since: revision)
            if told.revision != revision {
                patchFound(told.revision > revision ? told.ids : nil, backend: backend)
            }
        } catch is CancellationError {
            stopped(search, generation: generation)
        } catch {
            // A cancelled ask may fail as an interrupted link (its wait for the link was cancelled):
            // it is not this search's failure.
            guard !Task.isCancelled else { return stopped(search, generation: generation) }
            guard generation == searchGeneration, shownSearch == search else { return }
            if error is ConnectionInterrupted { return searchInterrupted(search) }
            searchReconnecting = false
            searchStale = false
            found = AgentChatsFound(search: search, chats: [], nextCursor: nil, failure: Self.message(error))
        }
    }

    /// The search's read found the Mac unreachable (asleep, a redial, a channel coming back): the
    /// list's patience, never a failure. The search keeps waiting for its answer (its end loads);
    /// past ``ConnectionPatience/quietFor`` the list's quiet line says it reconnects, and past
    /// ``ConnectionPatience/giveUpAfter`` that it shows the chats from earlier. Either way it asks
    /// again on its own, quickly at first, until the Mac answers or the words change.
    private func searchInterrupted(_ search: AgentChatSearch) {
        let at = now()
        let since = searchInterruptedSince ?? at
        searchInterruptedSince = since
        let waited = since.duration(to: at)
        searchReconnecting = waited >= ConnectionPatience.quietFor
        searchStale = waited >= ConnectionPatience.giveUpAfter
        let delay = ConnectionPatience.delay(attempt: searchRetryAttempt)
        searchRetryAttempt += 1
        let pause = self.pause
        searchRetryTask?.cancel()
        searchRetryTask = Task { [weak self] in
            do { try await pause(delay) } catch { return }
            // New words (or none) since: their own ask replaced this one.
            guard !Task.isCancelled, let self, self.shownSearch == search else { return }
            await self.askMac(refresh: true)
        }
    }

    /// An ask cancelled with nothing newer asked (its task ended, as a pull's does when the list
    /// goes): the search still shown, with no answer, offers Try Again instead of loading for ever.
    /// A newer keystroke or ask moved the generation on, so it never shows for a stale query.
    private func stopped(_ search: AgentChatSearch, generation: Int) {
        guard generation == searchGeneration, shownSearch == search, found?.search != search else { return }
        found = AgentChatsFound(search: search, chats: [], nextCursor: nil, failure: Self.stoppedMessage)
    }

    static let stoppedMessage = String(localized: "The search stopped before the Mac answered.")

    /// The next page of the Mac's matches (Show Older Chats), or the first again after it failed (Try Again).
    private func loadMoreFound(_ search: AgentChatSearch) async {
        // The first page asked again (a pull) holds the next pages until its own cursor lands: a page
        // read from the old cursor would land after the new first page.
        guard let backend, let now = found, now.search == search, searchingFor != search else { return }
        if now.failure != nil {
            await searchOnMac(refresh: true)
            return
        }
        guard let cursor = now.nextCursor, !now.loadingMore else { return }
        found?.loadingMore = true
        let generation = searchGeneration
        defer {
            if found?.search == search { found?.loadingMore = false }
        }
        do {
            let page = try await backend.agentChats(on: macID, matching: search, cursor: cursor)
            guard generation == searchGeneration, let held = found, held.search == search else { return }
            let known = Set(held.chats.map(\.id))
            found?.chats += page.chats.filter { !known.contains($0.id) }
            found?.nextCursor = page.nextCursor
        } catch is ConnectionInterrupted {
            // The connection is coming back: Show Older Chats can be tapped again, no alert (as the list's own).
        } catch {
            guard generation == searchGeneration, found?.search == search else { return }
            failure = Self.message(error)
        }
    }

    /// The Mac searches its chats itself (an older acpmux does not: the list filters its rows; nor
    /// does a link that is coming back, until it is up).
    var macSearches: Bool { backend?.searchesAgentChats(on: macID) == true }

    /// What the screen asks the Mac for again when it changes: the search shown, and whether the Mac
    /// can search now (a search typed while the link came back is asked once it is up).
    var searchAsk: AgentChatsSearchAsk { AgentChatsSearchAsk(search: shownSearch, macSearches: macSearches) }
}

/// What the end of the Chats list shows (``AgentChatsModel/end``), on the native list.
public enum AgentChatsListEnd: Equatable, Sendable {
    /// Nothing after the rows (an empty list shows its empty state, or "No Results").
    case end
    /// Show Older Chats: older chats, or the Mac's older matches, can be read.
    case more
    /// Show Older Chats spins: they are being read.
    case loadingMore
    /// The Mac is asked for the search shown (its first page is on its way): a spinner after the
    /// rows held that match, never "No Results" from them.
    case searching
    /// The search shown waits for a Mac it can't reach (past ``ConnectionPatience/quietFor``): the
    /// list's own quiet line at the top says so (``AgentChatsModel/searchReconnecting``), over the
    /// rows held that match; nothing at the end, and never "No Results" from them. Past
    /// ``ConnectionPatience/giveUpAfter`` with none held, ``failed(_:)`` says so in their place.
    case waiting
    /// The search's first page failed: said in place of the matches, with Try Again.
    case failed(String)

    /// Show Older Chats shows.
    public var hasOlder: Bool { self == .more || self == .loadingMore }
}

/// The screen's search task's identity (``AgentChatsModel/searchAsk``).
struct AgentChatsSearchAsk: Hashable {
    var search: AgentChatSearch?
    var macSearches: Bool
}

/// The Mac's matches for a search of its chats (``AgentChatsModel/found``), a page at a time.
public struct AgentChatsFound: Equatable {
    public var search: AgentChatSearch
    public var chats: [AgentChatListing]
    public var nextCursor: String?
    /// The first page failed (in place of the matches, with Try Again, which asks again).
    public var failure: String?
    /// The next page is being read (Show Older Chats spins).
    public var loadingMore = false

    public init(search: AgentChatSearch, chats: [AgentChatListing], nextCursor: String?, failure: String? = nil) {
        self.search = search
        self.chats = chats
        self.nextCursor = nextCursor
        self.failure = failure
    }
}

/// Search Agent Chats on a phone (the Mac's `agentPane.searchChats` page, "Agent Chats"):
/// every chat the Mac's acpmux knows, newest first, searched by title, folder and agent.
/// A tap opens the chat as a tab of this workspace (Open Agent Session in Tab); its menu also
/// opens it in a new workspace and archives or unarchives it. Pushed over the workspace.
struct AgentChatsScreen: View {
    let source: WorkspaceTabsSource
    @State private var model: AgentChatsModel
    @State private var confirmingStopAll = false

    private var stopAllTitle: String {
        let count = model.activeChats.count
        return count == 1 ? "Stop 1 agent on \(source.macName)?" : "Stop \(count) agents on \(source.macName)?"
    }

    init(source: WorkspaceTabsSource) {
        self.source = source
        _model = State(initialValue: AgentChatsModel(macID: source.workspace?.macID ?? "", backend: source.chatsBackend))
    }

    var body: some View {
        @Bindable var model = model
        content
            .navigationTitle(model.scope == .archived ? "Archived Chats" : "Agent Chats")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.visible, for: .navigationBar)
            .searchable(text: $model.query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search chats")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Show", selection: $model.scope) {
                            ForEach(AgentChatScope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.inline)
                        Section {
                            // The Mac's Stop All Agents: every chat working now on this Mac.
                            Button("Stop All Agents", systemImage: "stop.circle", role: .destructive) { confirmingStopAll = true }
                                .disabled(model.activeChats.isEmpty || model.stoppingAll)
                                .accessibilityIdentifier("agentChats.stopAll")
                        }
                    } label: {
                        Label("Filter", systemImage: model.scope == .archived ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                    }
                    .accessibilityLabel("Filter")
                    .accessibilityIdentifier("agentChats.filter")
                }
            }
            .task {
                #if DEBUG
                if let launch = AgentChatsDebugLaunch.current {
                    model.scope = launch.scope
                    for (index, step) in launch.steps.enumerated() {
                        if index > 0 { try? await Task.sleep(for: .milliseconds(120)) }
                        model.query = step
                    }
                }
                #endif
                await model.load()
            }
            // The Mac searches every chat it has: each change of the words or the scope asks it once
            // (a change cancels the search before it, which the model drops if it lands anyway).
            .task(id: model.searchAsk) { await model.searchOnMac() }
            .confirmationDialog(stopAllTitle, isPresented: $confirmingStopAll, titleVisibility: .visible) {
                Button("Stop All Agents", role: .destructive) { Task { await model.stopAll() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Each agent stops its current turn. Its chat stays.")
            }
            .alert(model.stopResult?.summary ?? "", isPresented: Binding(get: { model.stopResult != nil }, set: { if !$0 { model.stopResult = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                if let detail = model.stopResult?.detail { Text(detail) }
            }
            .alert("Couldn't do that", isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(model.failure ?? "")
            }
            .background(theme.colors.bg.color.ignoresSafeArea())
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .loading:
            CmuxSpinner(label: Text(model.reconnecting ? "Connecting to your Mac…" : "Loading chats…"),
                        role: model.reconnecting ? .connecting : .page)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("agentChats.loading")
        case .failed(let message):
            ContentUnavailableView {
                Label("Couldn't load chats", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                // The load replaces this page at once (phase .loading), which would cancel a
                // task owned by the button: the screen's model runs it unowned.
                RetryButton("Try Again") { Task { await model.load() } }
            }
            .accessibilityIdentifier("agentChats.failed")
        case .loaded:
            AgentChatsList(model: model, macName: source.macName, openHere: openHere,
                           openNew: { await source.openAgentChatInNewWorkspace($0) })
        }
    }

    /// Opens the chat as a tab here, then goes back to the workspace on it.
    private func openHere(_ chat: AgentChatListing) async -> String? {
        let refusal = await source.openAgentChat(chat)
        if refusal == nil { source.showsAgentChats = false }
        return refusal
    }
}

/// The Chats list, a SwiftUI `List` as shipped (inset grouped, Show Older Chats at its end), apart
/// from the screen so its DEBUG gallery (``AgentChatsGallery``) draws the same view on fixed chats.
struct AgentChatsList: View {
    let model: AgentChatsModel
    let macName: String
    let openHere: (AgentChatListing) async -> String?
    let openNew: (AgentChatListing) async -> String?

    var body: some View {
        let rows = model.visible
        // The search shown ends as the Mac answers it (CHATS-SEARCH); the plain list as its pages do.
        let end = model.end
        // The search shown waits for a Mac it can't reach (CHATS-SEARCH): the list's own quiet line,
        // never a banner; past the bound with nothing held to show, its words are in place instead.
        let searchWaits = model.searchReconnecting && end == .waiting
        let reconnecting = model.reconnecting || searchWaits
        let stale = model.stale || (searchWaits && model.searchStale)
        List {
            // The kept rows show while the Mac's newest page loads (a pull to refresh has its own), and
            // while the Mac the search asks can't be reached or refused the search. The line is the rows'
            // section header, not a row: it sits a header's spacing under the search field, and the
            // rows' rounded group starts at the first chat (a row above it, or the search's failure after
            // the rows, made a tall gap and squared the group's top corners, Aziz 2026-12-04).
            Section {
                ForEach(rows) { chat in
                    row(chat)
                }
            } header: {
                if case .failed(let message) = end, !rows.isEmpty {
                    // The rows held that match stay; the Mac's own answer failed (no rows: the overlay).
                    VStack(spacing: 8) {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(theme.colors.label2.color)
                            .multilineTextAlignment(.center)
                        RetryButton("Try Again", style: .inline) { await model.searchOnMac(refresh: true) }
                            .accessibilityIdentifier("agentChats.searchRetry")
                    }
                    .frame(maxWidth: .infinity)
                    .textCase(nil)
                    .accessibilityIdentifier("agentChats.searchFailed")
                } else if model.refreshing || reconnecting {
                    ListStatusRow(stale ? .stale : reconnecting ? .reconnecting : .updating)
                        .accessibilityIdentifier(stale ? "agentChats.stale" : reconnecting ? "agentChats.reconnecting" : "agentChats.updating")
                }
            }
            switch end {
            case .more, .loadingMore:
                // Older chats, or the Mac's older matches for the search shown.
                Section {
                    Button {
                        Task { await model.loadMore() }
                    } label: {
                        HStack {
                            Text("Show Older Chats")
                            Spacer()
                            if end == .loadingMore { CmuxSpinner() }
                        }
                    }
                    .disabled(end == .loadingMore)
                    .accessibilityIdentifier("agentChats.more")
                } footer: {
                    // Only a Mac that can't search leaves the search to the chats read so far.
                    if !model.query.isEmpty, !model.macSearches { Text("Search covers the chats shown so far.") }
                }
            case .searching:
                // The Mac's matches are on their way: after the rows held that match, never "No Results".
                Section {
                    CmuxSpinner()
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                        .accessibilityElement()
                        .accessibilityLabel("Searching")
                        .accessibilityIdentifier("agentChats.searching")
                }
            case .end, .waiting, .failed:
                EmptyView()
            }
        }
        .listStyle(.insetGrouped)
        // On the list itself, before the overlay: set after it, the id named the empty state and the
        // search's failure too, and hid their own ids (agentChats.empty, agentChats.searchFailed).
        .accessibilityIdentifier("agentChats.list")
        .overlay {
            // "No Results" only once the Mac answered none (or for the whole list held, on a Mac that
            // can't search): never from the rows held while the Mac is asked or can't be reached.
            if rows.isEmpty, end == .end {
                // Touches go through to the list under it, so a pull on the empty state refreshes.
                emptyState.allowsHitTesting(false)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("agentChats.empty")
            } else if rows.isEmpty, case .failed(let message) = end {
                // The search's answer failed and no row held matches: said as the list says a page it
                // couldn't read (the Mac away past the bound, in the list's words), with Try Again.
                ContentUnavailableView {
                    Label("Couldn't search chats", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    RetryButton("Try Again") { await model.searchOnMac(refresh: true) }
                        .accessibilityIdentifier("agentChats.searchRetry")
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("agentChats.searchFailed")
            }
        }
        .cmuxRefreshable { await model.load(pulled: true) }
        // CHATS-LIVE: the rows take what the Mac tells this phone while the list is open.
        .background { AgentChatsLiveFollower(model: model) }
    }

    @ViewBuilder
    private var emptyState: some View {
        if !model.query.trimmingCharacters(in: .whitespaces).isEmpty {
            ContentUnavailableView.search(text: model.query)
        } else if model.scope == .archived {
            ContentUnavailableView("No Archived Chats", systemImage: "archivebox",
                                   description: Text("Chats you archive show here."))
        } else {
            ContentUnavailableView("No Agent Chats", systemImage: "bubble.left.and.text.bubble.right",
                                   description: Text("Chats you start on \(macName) show here."))
        }
    }

    private func row(_ chat: AgentChatListing) -> some View {
        Button {
            Task { await model.run(chat) { await openHere(chat) } }
        } label: {
            AgentChatRow(chat: chat, busy: model.busyID == chat.id)
        }
        .disabled(model.busyID != nil)
        .contextMenu {
            Button("Open in This Workspace", systemImage: "plus.square.on.square") {
                Task { await model.run(chat) { await openHere(chat) } }
            }
            Button("Open in New Workspace", systemImage: "rectangle.stack.badge.plus") {
                Task { await model.run(chat) { await openNew(chat) } }
            }
            Divider()
            archiveButton(chat)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            archiveButton(chat).tint(chat.archived ? .blue : .indigo)
        }
        .accessibilityIdentifier("agentChats.row.\(chat.id)")
    }

    private func archiveButton(_ chat: AgentChatListing) -> some View {
        Button(chat.archived ? "Unarchive" : "Archive", systemImage: chat.archived ? "tray.and.arrow.up" : "archivebox") {
            Task { await model.setArchived(chat, !chat.archived) }
        }
    }
}

/// Follows the Mac's live changes for the Chats list (CHATS-LIVE). Only this empty view reads the
/// backend's revision, so a change redraws it alone; SwiftUI draws it at most once a frame, so a
/// burst of changes is one ``AgentChatsModel/liveChanged()``, which patches the rows told by id.
struct AgentChatsLiveFollower: View {
    let model: AgentChatsModel

    var body: some View {
        Color.clear
            .accessibilityHidden(true)
            .onChange(of: model.liveRevision) { model.liveChanged() }
    }
}

/// One chat: its agent's mark, title, folder and age, and whether it works or waits now.
struct AgentChatRow: View {
    let chat: AgentChatListing
    let busy: Bool

    private static let ages: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // At accessibility text sizes the age goes under the title and lines wrap: beside it, the
        // title truncated to a word or two.
        let large = typeSize.isAccessibilitySize
        HStack(alignment: large ? .top : .center, spacing: 12) {
            AgentBrandMark(agent: chat.harness, size: 20, style: .brand)
                .frame(width: 32, height: 32)
                .background(theme.colors.label.color.opacity(0.06), in: .circle)
            VStack(alignment: .leading, spacing: 2) {
                Text(chat.displayTitle)
                    .font(.body)
                    .foregroundStyle(theme.colors.label.color)
                    .lineLimit(large ? 3 : 1)
                // No blank line under the title when there is nothing to say (no status, no folder).
                if chat.isActive || !subtitle.isEmpty {
                    HStack(spacing: 6) {
                        if chat.isActive {
                            Circle().fill(chat.status == "waiting" ? Color.orange : Color.green).frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                        }
                        Text(subtitle)
                            .font(.footnote)
                            .foregroundStyle(theme.colors.label2.color)
                            .lineLimit(large ? 2 : 1)
                            .truncationMode(.middle)
                    }
                }
                if large { trailing }
            }
            Spacer(minLength: 8)
            if !large { trailing }
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityHint(chat.archived ? "Archived" : "")
    }

    @ViewBuilder
    private var trailing: some View {
        if busy {
            // placeholder-ok: the chat the person tapped is opening or archiving; its row shows that work, not a load.
            CmuxSpinner()
        } else if let updated = chat.updatedAt {
            Text(Self.ages.localizedString(for: updated, relativeTo: Date()))
                .font(.footnote)
                .foregroundStyle(theme.colors.label2.color)
        }
    }

    private var subtitle: String {
        var parts: [String] = []
        if chat.status == "waiting" { parts.append("Needs you") } else if chat.status == "running" { parts.append("Working") }
        parts.append(Self.folder(chat.cwd))
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// `~/x` for a folder in a home folder, as the Mac's chats page abbreviates it.
    static func folder(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        if parts.count >= 2, parts[0] == "Users" {
            return (["~"] + parts.dropFirst(2).map(String.init)).joined(separator: "/")
        }
        return path
    }
}

extension Array where Element == AgentChatListing {
    /// This list and `other`, both newest first as the Mac lists chats (acpmux `session_order.rs`:
    /// `updatedAt`, newest first), as one list in that order, each chat once (this list's copy).
    func mergingNewestFirst(_ other: [AgentChatListing]) -> [AgentChatListing] {
        guard !other.isEmpty else { return self }
        var seen = Set(map(\.id))
        let extra = other.filter { seen.insert($0.id).inserted }
        guard !extra.isEmpty else { return self }
        guard !isEmpty else { return extra }
        var merged: [AgentChatListing] = []
        merged.reserveCapacity(count + extra.count)
        var i = startIndex, j = extra.startIndex
        while i < endIndex, j < extra.endIndex {
            let mine = self[i].updatedAt ?? .distantPast, theirs = extra[j].updatedAt ?? .distantPast
            if theirs > mine {
                merged.append(extra[j])
                j += 1
            } else {
                merged.append(self[i])
                i += 1
            }
        }
        merged += self[i...]
        merged += extra[j...]
        return merged
    }

    /// Each chat once, at its first place: a page that sends a chat twice lists it once (a `List`
    /// with a repeated id draws it twice and confuses its updates).
    func uniqueChats() -> [AgentChatListing] {
        var seen = Set<String>()
        return filter { seen.insert($0.id).inserted }
    }

    /// This list (newest first) with `fresh`, a first page read again, in place of its head: the
    /// chats after the page's last chat stay, so a reader in the older pages keeps them. Nil when
    /// the page doesn't reach a chat this list has (more new chats than a page: the rest is
    /// unknown) or is the whole list (`hasMore` false).
    func mergingFirstChatsPage(_ fresh: [AgentChatListing], hasMore: Bool) -> [AgentChatListing]? {
        let fresh = fresh.uniqueChats()
        guard hasMore, let last = fresh.last, let at = firstIndex(where: { $0.id == last.id }), at + 1 < count else { return nil }
        let ids = Set(fresh.map(\.id))
        return fresh + self[(at + 1)...].filter { !ids.contains($0.id) }
    }
}
#endif
