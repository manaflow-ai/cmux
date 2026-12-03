#if os(iOS)
import CmuxAgentBrands
import CmuxMobileDesign
import CmuxMobileModel
import CmuxSpinner
import Observation
import SwiftUI

private let theme = CmuxMobileTheme.standard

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
    /// The last older page failed (the list's edge offers Try Again).
    public private(set) var moreFailure: String?
    /// The first page is being read again over the rows shown (the ones this run kept): the
    /// list shows that it is updating. A pull to refresh shows its own progress instead.
    public private(set) var refreshing = false
    public var scope: AgentChatScope = .chats
    public var query = ""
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

    /// The rows the list shows now.
    public var visible: [AgentChatListing] { AgentChatListing.filter(chats, scope: scope, query: query) }

    /// The first page (again, for pull to refresh: `pulled`, whose own control shows progress).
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
        if chats.isEmpty { phase = .loading }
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
            if let merged = chats.mergingFirstPage(page.chats, hasMore: page.nextCursor != nil) {
                // Opened again (or pulled) while older pages were read: they stay, and so does the
                // reader in them; the next cursor still reads after them.
                chats = merged
            } else {
                chats = page.chats
                nextCursor = page.nextCursor
            }
            positionsValid = false
            moreFailure = nil
            moves.settle(chats, at: now())
            phase = .loaded
            reconnecting = false
            stale = false
            interruptedSince = nil
            retryAttempt = 0
            unlisted = []
            if liveSeen.map({ $0 > revision }) ?? true { liveSeen = revision }
            liveChanged()
            remember()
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
        guard let backend, let cursor = nextCursor, !loadingMore, !loadingFirstPage else { return }
        loadingMore = true
        moreFailure = nil
        defer { loadingMore = false }
        let generation = listGeneration
        do {
            let page = try await backend.agentChats(on: macID, cursor: cursor)
            guard generation == listGeneration else { return }
            let known = Set(chats.map(\.id))
            chats += page.chats.filter { !known.contains($0.id) }
            positionsValid = false
            nextCursor = page.nextCursor
            moves.settle(chats, at: now())
            remember()
        } catch let error as ConnectionInterrupted {
            // The connection is coming back: no alert. The edge offers its Try Again; an edge
            // left at `.more` would be asked again by the list at once, in a loop while the link is down.
            guard generation == listGeneration else { return }
            moreFailure = Self.message(error)
        } catch {
            guard generation == listGeneration else { return }
            moreFailure = Self.message(error)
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
        // A row that went changes the list a reopen starts from. A state patched in place does not
        // (the reopen reads the first page again at once): no write to the phone per change.
        if !removed.isEmpty { remember() }
        if !unknown.isEmpty {
            toldUnlisted.formUnion(unknown)
            readHead()
        }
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
        if let merged = chats.mergingFirstPage(page.chats, hasMore: page.nextCursor != nil) {
            chats = merged
        } else {
            // More new chats than a page (or the whole list): the page and its cursor replace the
            // list, as a first page read again does.
            listGeneration &+= 1
            chats = page.chats
            nextCursor = page.nextCursor
        }
        positionsValid = false
        unlisted.formUnion(asked.subtracting(page.chats.map(\.id)))
        if unlisted.count > 4096 { unlisted = asked.subtracting(page.chats.map(\.id)) }
        remember()
        if liveSeen.map({ $0 > revision }) ?? true { liveSeen = revision }
        liveChanged()
    }

    /// The list's paging edge: older chats are read as the reader scrolls near the end.
    public var edge: PagedListEdge {
        if loadingMore { return .loading }
        if let moreFailure { return .failed(moreFailure) }
        return nextCursor == nil ? .end : .more
    }

    /// The chats working now (Stop All Agents' count).
    public var activeChats: [AgentChatListing] { chats.filter { $0.isActive && !$0.archived } }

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
            remember()
            theme.haptics.success()
        } catch {
            failure = Self.message(error)
            theme.haptics.error()
        }
    }

    // MARK: Move to Cloud / Bring Back Local

    /// The moves asked for here that no list shows landed yet: each row says so.
    public private(set) var moves = AgentChatMoves()
    @ObservationIgnored private var moveWatch: Task<Void, Never>?
    /// How often the list is read again while a started move has not shown up in it.
    @ObservationIgnored var moveRecheck: Duration = .seconds(5)

    /// The move a chat's row shows running (nil: none).
    public func moving(_ id: String) -> AgentChatMove? { moves[id] }

    /// Whether the Mac moves chats for the phone (its hostd says `chat-move-v1`): the rows'
    /// Move to Cloud and Bring Back Local show only then.
    public var canMove: Bool { backend?.canMoveAgentChats(on: macID) ?? false }

    /// Move to Cloud for a chat on this Mac, Bring Back Local for one in the Cloud. The row says
    /// so at once (set before anything is sent); a refusal clears it and is shown; a started
    /// move stays shown until a list read shows it landed (a higher `moveEpoch`, or a changed
    /// place), at most ``AgentChatMove/ceiling``. Returns the request's task (nil: nothing sent).
    @discardableResult
    public func move(_ chat: AgentChatListing) -> Task<Void, Never>? {
        guard let backend, canMove else { return nil }
        let move = AgentChatMove.offered(for: chat)
        guard moves.begin(chat, move, at: now()) else { return nil }
        theme.haptics.selection()
        let macID = self.macID
        return Task { [weak self] in
            do {
                try await backend.moveAgentChat(chat, toCloud: move.toCloud, on: macID)
            } catch {
                guard let self else { return }
                self.moves.clear(chat.id)
                self.failure = Self.message(error)
                theme.haptics.error()
                return
            }
            guard let self else { return }
            await self.load()
            self.watchMoves()
        }
    }

    /// Reads the list again while a started move has not shown up in it (bounded by the ceiling),
    /// then lets the ceiling clear what never did.
    private func watchMoves() {
        guard moveWatch == nil, !moves.isEmpty else { return }
        let pause = self.pause
        let every = moveRecheck
        let rounds = max(1, Int((AgentChatMove.ceiling / every).rounded(.up)))
        moveWatch = Task { [weak self] in
            defer { self?.moveWatch = nil }
            for _ in 0..<rounds {
                do { try await pause(every) } catch { return }
                guard let self, !self.moves.isEmpty else { return }
                await self.loadFirstPage(pulled: false)
                self.moves.settle(self.chats, at: self.now())
            }
            self?.moves.settle([], at: self?.now() ?? .now)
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
            .task { await model.load() }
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
            CmuxSpinner(label: Text(model.reconnecting ? "Connecting to your Mac…" : "Loading chats…"))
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

/// The Chats list on the shared infinite-scroll list (``PagedList``), apart from the screen so
/// its DEBUG gallery (``AgentChatsGallery``) draws the same view on fixed chats.
struct AgentChatsList: View {
    let model: AgentChatsModel
    let macName: String
    let openHere: (AgentChatListing) async -> String?
    let openNew: (AgentChatListing) async -> String?

    /// The chats, with a status row above them while the kept rows refresh or the Mac is reached again.
    var body: some View {
        VStack(spacing: 0) {
            // The kept rows show while the Mac's newest page loads (a pull to refresh has its own),
            // with "Updating…" (or Reconnecting) in a row above them: the row takes its room from the
            // list's top edge, and the rows being read stay where they are on screen (the list keeps
            // them through a change of its frame).
            if model.refreshing || model.reconnecting {
                ListStatusRow(model.stale ? .stale : model.reconnecting ? .reconnecting : .updating)
                    .padding(.vertical, 10)
                    .accessibilityIdentifier(model.reconnecting ? "agentChats.reconnecting" : "agentChats.updating")
            }
            list
        }
    }

    /// The chats on the shared infinite-scroll list (``PagedList``): older chats are read as the
    /// reader nears the end (no Show Older Chats button), and a page that lands never moves the row
    /// being read.
    private var list: some View {
        // Each row's value changes only for its own work (`busy`): another row's work locks every row
        // through the model (`AgentChatsRowLock`), so a tap does not change every row's value, which
        // reconfigured every visible row and dropped every cached height, twice per action.
        let rows = Self.items(model.visible, busyID: model.busyID, moving: { model.moving($0) })
        return PagedList(direction: .down, items: rows, phase: .loaded, edge: model.edge,
                         loadMore: { Task { await model.loadMore() } },
                         retry: { await model.loadMore() }) { item in
            row(item)
        } empty: {
            emptyState
        }
        .pagedSwipeActions { item in
            let chat = item.chat
            return [PagedListAction(chat.archived ? "Unarchive" : "Archive", systemImage: chat.archived ? "tray.and.arrow.up" : "archivebox",
                                    tint: chat.archived ? .blue : .indigo) {
                Task { await model.setArchived(chat, !chat.archived) }
            }]
        }
        .pagedRefresh { await model.load(pulled: true) }
        .pagedIdentifier("agentChats.list")
        .newChatsPill(!rows.isEmpty)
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

    /// The list's rows: a chat's value changes with its own work only, never with another row's.
    static func items(_ chats: [AgentChatListing], busyID: String?,
                      moving: (String) -> AgentChatMove? = { _ in nil }) -> [AgentChatsListItem] {
        chats.map { AgentChatsListItem(chat: $0, busy: busyID == $0.id, moving: moving($0.id)) }
    }

    private func row(_ item: AgentChatsListItem) -> some View {
        let chat = item.chat
        return Button {
            Task { await model.run(chat) { await openHere(chat) } }
        } label: {
            AgentChatRow(chat: chat, busy: item.busy, moving: item.moving)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(Color(uiColor: .separator)).frame(height: 1 / 3).padding(.leading, 60)
                }
        }
        .buttonStyle(.cmuxPressFill)
        .modifier(AgentChatsRowLock(model: model))
        .contextMenu {
            Button("Open in This Workspace", systemImage: "plus.square.on.square") {
                Task { await model.run(chat) { await openHere(chat) } }
            }
            Button("Open in New Workspace", systemImage: "rectangle.stack.badge.plus") {
                Task { await model.run(chat) { await openNew(chat) } }
            }
            // The Mac's agentChat right-click Move to Cloud / Bring Back Local.
            if model.canMove {
                Divider()
                moveButton(chat)
            }
            Divider()
            archiveButton(chat)
        }
        .accessibilityIdentifier("agentChats.row.\(chat.id)")
    }

    private func moveButton(_ chat: AgentChatListing) -> some View {
        let move = AgentChatMove.offered(for: chat)
        return Button(move.title, systemImage: move.systemImage) { model.move(chat) }
            .disabled(model.moving(chat.id) != nil)
            .accessibilityIdentifier("agentChats.move.\(chat.id)")
    }

    private func archiveButton(_ chat: AgentChatListing) -> some View {
        Button(chat.archived ? "Unarchive" : "Archive", systemImage: chat.archived ? "tray.and.arrow.up" : "archivebox") {
            Task { await model.setArchived(chat, !chat.archived) }
        }
    }
}

extension PagedList {
    /// Chats started on the Mac above a reader who scrolled down are counted on the Feed's "N new"
    /// pill, not shown by moving the list (SH-11). Only with rows: an empty list keeps the plain
    /// list's empty state, which a pull refreshes (the pill's host draws the empty state over the rows).
    fileprivate func newChatsPill(_ shown: Bool) -> Self {
        guard shown else { return self }
        return pagedNewestIndicator { newest in
            NewRowsPill(newest, identifier: "agentChats.newPill") { $0 == 1 ? "1 new chat" : "\($0) new chats" }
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

/// One row of the Chats list: the chat and whether a row's work (open, archive) runs now.
struct AgentChatsListItem: Identifiable, Equatable {
    let chat: AgentChatListing
    /// This row's chat is being opened or archived (its row shows progress).
    let busy: Bool
    /// Move to Cloud or Bring Back Local asked for this row's chat and not landed yet.
    var moving: AgentChatMove? = nil
    var id: String { chat.id }
}

/// While any row's work runs, every row waits: read from the model inside the row, so the lock
/// redraws the rows on screen without changing their values (the list's height cache keeps them).
struct AgentChatsRowLock: ViewModifier {
    let model: AgentChatsModel

    func body(content: Content) -> some View {
        content.disabled(model.busyID != nil)
    }
}

/// The small place marker of a chat that runs in the Cloud now.
struct AgentChatCloudMarker: View {
    var body: some View {
        Label("Cloud", systemImage: "icloud")
            .labelStyle(.titleAndIcon)
            .font(.caption2.weight(.medium))
            .foregroundStyle(theme.colors.label2.color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(theme.colors.label.color.opacity(0.06), in: .capsule)
            .fixedSize()
            .accessibilityIdentifier("agentChats.cloud")
    }
}

/// One chat: its agent's mark, title, folder and age, and whether it works or waits now.
struct AgentChatRow: View {
    let chat: AgentChatListing
    let busy: Bool
    /// A move asked for here that has not landed: the row's line says so, with a spinner.
    var moving: AgentChatMove?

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
                HStack(spacing: 6) {
                    Text(chat.displayTitle)
                        .font(.body)
                        .foregroundStyle(theme.colors.label.color)
                        .lineLimit(large ? 3 : 1)
                    // Where it runs: a chat moved to the Cloud says so beside its title.
                    if chat.isOnCloud { AgentChatCloudMarker() }
                }
                if let moving {
                    HStack(spacing: 6) {
                        CmuxSpinner().controlSize(.mini)
                        Text(moving.progressTitle)
                            .font(.footnote)
                            .foregroundStyle(theme.colors.label2.color)
                            .lineLimit(1)
                    }
                    .accessibilityIdentifier("agentChats.moving")
                // No blank line under the title when there is nothing to say (no status, no folder).
                } else if chat.isActive || !subtitle.isEmpty {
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
        .accessibilityHint(chat.archived ? "Archived" : chat.isOnCloud ? "In the Cloud" : "")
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
#endif
