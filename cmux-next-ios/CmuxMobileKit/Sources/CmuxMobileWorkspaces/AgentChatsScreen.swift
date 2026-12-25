#if os(iOS)
import CmuxAgentBrands
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileSupport
import CmuxSpinner
import Observation
import CmuxTelemetryUplink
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
    /// ``AgentChatsMemory/generation`` when this list opened: after a sign-out nothing it reads
    /// (a page landing late, an archive) is kept for the next account.
    @ObservationIgnored private let memoryGeneration: Int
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

    /// The rows shown came from what the phone holds with no cursor of the rest (``adoptHeld()``):
    /// the list's own first page brings it, and takes the rows' place.
    @ObservationIgnored private var cursorUnknown = false

    /// Starts from the chats `memory` kept for the Mac (shown at once, then read again by
    /// ``load()``), brought to what the phone already holds of the Mac's list (``adoptHeld()``);
    /// else from what it holds; else from the loading state.
    public init(macID: String, backend: (any AgentChatsBackend)?, memory: AgentChatsMemory? = .shared) {
        self.macID = macID
        self.backend = backend
        self.memory = memory
        memoryGeneration = memory?.generation ?? 0
        if !macID.isEmpty, let kept = memory?.page(for: macID) {
            chats = kept.chats
            nextCursor = kept.nextCursor
            phase = .loaded
        }
        adoptHeld()
    }

    /// One source of truth (verifier V7.2, 2026-12-13; Aziz: never show incorrect data). The phone
    /// follows the Mac's chat list for the Feed and the workspace rows; the rows this list starts
    /// from (an earlier open's) are brought to that list before they are shown, and the live
    /// follow patches them from there, so the list never shows a chat the phone already knows is
    /// gone, renamed or new while its own read is out. Nothing when the phone holds no current
    /// list (a list read under way): the rows stand, or the loading page.
    private func adoptHeld() {
        guard liveSeen == nil, !macID.isEmpty, let backend, let held = backend.heldAgentChats(on: macID) else { return }
        // Changes told from here on are laid over these rows (``liveChanged()``).
        let revision = backend.agentChatsRevision(on: macID)
        let laid = held.laid(over: chats) { [macID] in backend.liveAgentChat($0, on: macID) }
        // Nothing to show and no word that the Mac has no chats: the loading page stays.
        guard phase == .loaded || !laid.chats.isEmpty || held.complete else { return }
        if laid.chats != chats {
            chats = laid.chats
            positionsValid = false
        }
        if !laid.keepsCursor {
            nextCursor = nil
            cursorUnknown = true
        }
        phase = .loaded
        liveSeen = revision
    }

    /// The chats listed now are what a list opened again starts from.
    private func remember() {
        // Rows with no cursor of the rest are not what a reopen starts from: it adopts them again.
        guard !macID.isEmpty, phase == .loaded, !cursorUnknown else { return }
        memory?.keep(AgentChatPage(chats: chats, nextCursor: nextCursor), for: macID, readIn: memoryGeneration)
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
            if cursorUnknown {
                // The rows came from what the phone holds: the page is the list, with its cursor.
                chats = page.chats.uniqueChats()
                nextCursor = page.nextCursor
                cursorUnknown = false
            } else if let merged = chats.mergingFirstChatsPage(page.chats, hasMore: page.nextCursor != nil) {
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
        // The phone's list became current while this one's read is out: its rows first.
        if liveSeen == nil { adoptHeld() }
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
        if !cursorUnknown, let merged = chats.mergingFirstChatsPage(page.chats, hasMore: page.nextCursor != nil) {
            chats = merged
        } else {
            cursorUnknown = false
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
    /// How many chats worked when Stop All Agents was chosen (its question's count): read at the
    /// tap, so this body never reads the chats, which the Mac's live changes rewrite.
    @State private var stopAllCount = 0
    /// The Filter menu's Stop All Agents, kept for the screen's life (`AgentChatsFilterBar`).
    @State private var stopAllAction = MenuActions<Void>()

    private var stopAllTitle: String {
        let count = stopAllCount
        return count == 1 ? "Stop 1 agent on \(source.macName)?" : "Stop \(count) agents on \(source.macName)?"
    }

    init(source: WorkspaceTabsSource) {
        self.source = source
        _model = State(initialValue: AgentChatsModel(macID: source.workspace?.macID ?? "", backend: source.chatsBackend))
    }

    /// On a model made elsewhere (tests: a Mac whose chats change live).
    init(source: WorkspaceTabsSource, model: AgentChatsModel) {
        self.source = source
        _model = State(initialValue: model)
    }

    var body: some View {
        @Bindable var model = model
        let chats = self.model
        stopAllAction.run = { _ in
            stopAllCount = chats.activeChats.count
            confirmingStopAll = true
        }
        return content
            .navigationTitle(model.scope == .archived ? "Archived Chats" : "Agent Chats")
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarOwned(.visible)
            .searchable(text: $model.query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search chats")
            // The Filter menu from a snapshot of what it shows (`AgentChatsFilterBar`): the chats it
            // was worked out from change with every live update while agents work, and SwiftUI
            // re-hosts a bar's items on each run of the view that declares them.
            .background { AgentChatsFilterBar(model: model, stopAll: stopAllAction) }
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

/// What the Chats list's Filter menu shows: the list it picks, and whether Stop All Agents may run.
struct AgentChatsFilterModel: Equatable {
    var scope: AgentChatScope
    var canStopAll: Bool

    @MainActor init(_ model: AgentChatsModel) {
        scope = model.scope
        canStopAll = !model.activeChats.isEmpty && !model.stoppingAll
    }
}

/// The Chats list's Filter menu (Chats or Archived, Stop All Agents), declared in a view of its own
/// from a `MenuSnapshot` of what it shows: agents at work rewrite the chats it is worked out from
/// several times a second, and the menu built from them was built again while it was open.
struct AgentChatsFilterBar: View {
    let model: AgentChatsModel
    /// Stop All Agents chosen (the screen asks first).
    let stopAll: MenuActions<Void>

    var body: some View {
        let model = model
        let stopAll = stopAll
        MenuSnapshotHost(read: { AgentChatsFilterModel(model) }) { menu, _ in
            Color.clear
                .accessibilityHidden(true)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            #if DEBUG
                            let _ = MenuBuildProbe.built("agentChats.filter")
                            #endif
                            Picker("Show", selection: Binding(get: { menu.scope }, set: { model.scope = $0 })) {
                                ForEach(AgentChatScope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                            }
                            .pickerStyle(.inline)
                            Section {
                                // The Mac's Stop All Agents: every chat working now on this Mac.
                                Button("Stop All Agents", systemImage: "stop.circle", role: .destructive) { stopAll() }
                                    .disabled(!menu.canStopAll)
                                    .accessibilityIdentifier("agentChats.stopAll")
                            }
                        } label: {
                            Label("Filter", systemImage: menu.scope == .archived ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                        }
                        .accessibilityLabel("Filter")
                        .accessibilityIdentifier("agentChats.filter")
                    }
                }
        }
    }
}

/// The Chats list, a SwiftUI `List` as shipped (inset grouped, Show Older Chats at its end), apart
/// from the screen so its DEBUG gallery (``AgentChatsGallery``) draws the same view on fixed chats.
struct AgentChatsList: View {
    let model: AgentChatsModel
    let macName: String
    let openHere: (AgentChatListing) async -> String?
    let openNew: (AgentChatListing) async -> String?
    /// Holds "Updating…" until the newest page has been read for ``QuietStatusGate/threshold``: it
    /// has nothing to tap, so a quick read says nothing.
    @State private var updatingGate = QuietStatusGate()
    /// The rows' taps and menu choices, kept for the list's life (``AgentChatsListRow``).
    @State private var rowActions = MenuActions<AgentChatsRowAction>()

    /// The list's one status line, in the same top toast as every connection line (Aziz,
    /// 2026-12-05: "we already have a toast in the app that's also used in chief and says
    /// "Reconnecting", so we should use that same toast as well when updating is happening"; it
    /// was the rows' section header). Showing chats from earlier wins over Reconnecting, which wins
    /// over Updating. Reconnecting and the rows from earlier wait their own bounds in the model
    /// (``ConnectionPatience``); a pull to refresh shows only its wheel (it sets no `refreshing`).
    private var statusToast: ConnectionBannerState? {
        guard model.refreshing || model.reconnecting else { return nil }
        if model.stale {
            return .page(String(localized: "Can't reach your Mac. Showing chats from earlier."),
                         symbol: ToastSymbol.warning, id: "agentChats.stale")
        }
        if model.reconnecting {
            return .page(String(localized: "Reconnecting to your Mac…"), spinner: true, id: "agentChats.reconnecting")
        }
        return updatingGate.isShown ? .updating(id: "agentChats.updating") : nil
    }

    /// ``statusToast`` as the session timeline's word (its text names nothing, but a word is what is recorded).
    private var statusToastWord: TimelineWord? {
        guard statusToast != nil else { return nil }
        return model.stale ? "stale_rows" : model.reconnecting ? "reconnecting" : "updating"
    }

    var body: some View {
        setRowActions()
        // The list from its rows' keys (id, archived) and whether a chat is busy, not from the
        // chats: a working chat's status and age change several times a second, and each run of the
        // view holding the list reconfigured every row and built its hold menu again, open or not
        // (each row's label reads its live chat itself, ``AgentChatsRowLabel``).
        let model = model
        return MenuSnapshotHost(read: {
            AgentChatsListRows(keys: model.visible.map(AgentChatsRowKey.init), disabled: model.busyID != nil)
        }) { rows, _ in
            list(rows)
        }
    }

    private func list(_ rows: AgentChatsListRows) -> some View {
        List {
            // The kept rows show while the Mac's newest page loads, with no line over them: the top
            // toast says it (``statusToast``). Their explicit section keeps the rounded group.
            Section {
                ForEach(rows.keys) { key in
                    AgentChatsListRow(model: model, id: key.id, archived: key.archived,
                                      disabled: rows.disabled, actions: rowActions)
                        .equatable()
                }
            }
            if model.nextCursor != nil {
                Section {
                    Button {
                        Task { await model.loadMore() }
                    } label: {
                        HStack {
                            Text("Show Older Chats")
                            Spacer()
                            if model.loadingMore { CmuxSpinner() }
                        }
                    }
                    .disabled(model.loadingMore)
                    .accessibilityIdentifier("agentChats.more")
                } footer: {
                    if !model.query.isEmpty { Text("Search covers the chats shown so far.") }
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay {
            if rows.keys.isEmpty, model.nextCursor == nil {
                // Touches go through to the list under it, so a pull on the empty state refreshes.
                emptyState.allowsHitTesting(false)
            }
        }
        .cmuxRefreshable { await model.load(pulled: true) }
        .accessibilityIdentifier("agentChats.list")
        .cmuxMobileBanner(statusToast)
        // The session timeline: which toast this screen showed, why (the link's phase) and for how long.
        .onChange(of: statusToastWord?.value, initial: true) { _, _ in SessionTimeline.shared.setShown("chat_banner", state: statusToastWord) }
        .onDisappear { SessionTimeline.shared.setShown("chat_banner", state: nil) }
        .onChange(of: model.refreshing, initial: true) { _, on in updatingGate.update(down: on) }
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

    /// Runs a row's choice on the chat as it is now (the rows' views hold only its id).
    private func setRowActions() {
        let model = model
        let openHere = openHere
        let openNew = openNew
        rowActions.run = { action in
            guard let chat = model.chats.first(where: { $0.id == action.id }) else { return }
            Task {
                switch action.kind {
                case .openHere: await model.run(chat) { await openHere(chat) }
                case .openNew: await model.run(chat) { await openNew(chat) }
                case .toggleArchived: await model.setArchived(chat, !chat.archived)
                }
            }
        }
    }
}

/// What the Chats list draws its rows from: their keys, in order, and whether a chat is busy.
struct AgentChatsListRows: Equatable {
    let keys: [AgentChatsRowKey]
    let disabled: Bool
}

/// A Chats row as the list knows it: what its menu shows.
struct AgentChatsRowKey: Identifiable, Hashable {
    let id: String
    let archived: Bool

    init(_ chat: AgentChatListing) {
        id = chat.id
        archived = chat.archived
    }
}

/// A choice on one row of the Chats list (its tap, its hold menu, its swipe).
struct AgentChatsRowAction {
    enum Kind { case openHere, openNew, toggleArchived }
    let id: String
    let kind: Kind
}

/// One row of the Chats list with its hold menu and swipe. Its fields are what the menu shows
/// (the chat's id and whether it is archived) and kept objects, so the list's runs for live
/// updates (a working chat's status and age, several times a second) skip it and its menu holds
/// still; the row's label reads the live chat itself (``AgentChatsRowLabel``).
struct AgentChatsListRow: View, Equatable {
    let model: AgentChatsModel
    let id: String
    let archived: Bool
    /// Another chat is opening or archiving: rows take no tap.
    let disabled: Bool
    let actions: MenuActions<AgentChatsRowAction>

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.id == rhs.id && lhs.archived == rhs.archived
            && lhs.disabled == rhs.disabled && lhs.actions === rhs.actions
    }

    var body: some View {
        let id = id
        let actions = actions
        Button {
            actions(AgentChatsRowAction(id: id, kind: .openHere))
        } label: {
            AgentChatsRowLabel(model: model, id: id)
        }
        .disabled(disabled)
        .contextMenu {
            #if DEBUG
            let _ = MenuBuildProbe.built("agentChats.row")
            let _ = MenuBuildProbe.built("agentChats.row.\(id)")
            #endif
            Button("Open in This Workspace", systemImage: "plus.square.on.square") {
                actions(AgentChatsRowAction(id: id, kind: .openHere))
            }
            Button("Open in New Workspace", systemImage: "rectangle.stack.badge.plus") {
                actions(AgentChatsRowAction(id: id, kind: .openNew))
            }
            Divider()
            archiveButton
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            archiveButton.tint(archived ? .blue : .indigo)
        }
        .accessibilityIdentifier("agentChats.row.\(id)")
    }

    private var archiveButton: some View {
        let id = id
        let actions = actions
        return Button(archived ? "Unarchive" : "Archive", systemImage: archived ? "tray.and.arrow.up" : "archivebox") {
            actions(AgentChatsRowAction(id: id, kind: .toggleArchived))
        }
    }
}

/// A Chats row's label from the live chat: only this view re-runs when the Mac updates it.
struct AgentChatsRowLabel: View {
    let model: AgentChatsModel
    let id: String

    var body: some View {
        if let chat = model.chats.first(where: { $0.id == id }) {
            AgentChatRow(chat: chat, busy: model.busyID == id)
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
