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
            chats = page.chats
            nextCursor = page.nextCursor
            moves.settle(chats, at: now())
            phase = .loaded
            reconnecting = false
            stale = false
            interruptedSince = nil
            retryAttempt = 0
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
            chats += page.chats.filter { !known.contains($0.id) }
            nextCursor = page.nextCursor
            moves.settle(chats, at: now())
            remember()
        } catch is ConnectionInterrupted {
            // The connection is coming back: Show Older Chats can be tapped again, no alert.
        } catch {
            guard generation == listGeneration else { return }
            failure = Self.message(error)
        }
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
            .refreshable { await model.load(pulled: true) }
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
            list
        }
    }

    private var list: some View {
        let rows = model.visible
        return List {
            // The kept rows show while the Mac's newest page loads (a pull to refresh has its own).
            if model.refreshing || model.reconnecting {
                ListStatusRow(model.stale ? .stale : model.reconnecting ? .reconnecting : .updating)
                    .accessibilityIdentifier(model.reconnecting ? "agentChats.reconnecting" : "agentChats.updating")
            }
            ForEach(rows) { chat in
                row(chat)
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
            if rows.isEmpty, model.nextCursor == nil {
                emptyState
            }
        }
        .accessibilityIdentifier("agentChats.list")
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
                                   description: Text("Chats you start on \(source.macName) show here."))
        }
    }

    private func row(_ chat: AgentChatListing) -> some View {
        Button {
            Task { await model.run(chat) { await openHere(chat) } }
        } label: {
            AgentChatRow(chat: chat, busy: model.busyID == chat.id, moving: model.moving(chat.id))
        }
        .disabled(model.busyID != nil)
        .contextMenu {
            Button("Open in This Workspace", systemImage: "plus.square.on.square") {
                Task { await model.run(chat) { await openHere(chat) } }
            }
            Button("Open in New Workspace", systemImage: "rectangle.stack.badge.plus") {
                Task { await model.run(chat) { await source.openAgentChatInNewWorkspace(chat) } }
            }
            // The Mac's agentChat right-click Move to Cloud / Bring Back Local.
            if model.canMove {
                Divider()
                moveButton(chat)
            }
            Divider()
            archiveButton(chat)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            archiveButton(chat).tint(chat.archived ? .blue : .indigo)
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

    /// Opens the chat as a tab here, then goes back to the workspace on it.
    private func openHere(_ chat: AgentChatListing) async -> String? {
        let refusal = await source.openAgentChat(chat)
        if refusal == nil { source.showsAgentChats = false }
        return refusal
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

    var body: some View {
        HStack(spacing: 12) {
            AgentBrandMark(agent: chat.harness, size: 20, style: .brand)
                .frame(width: 32, height: 32)
                .background(theme.colors.label.color.opacity(0.06), in: .circle)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(chat.displayTitle)
                        .font(.body)
                        .foregroundStyle(theme.colors.label.color)
                        .lineLimit(1)
                    // Where it runs: a chat moved to the Cloud says so beside its title.
                    if chat.isOnCloud { AgentChatCloudMarker() }
                }
                // Where the chat stands and its next action (the Mac's acpmux rolling summary).
                if let line = chat.summaryLine {
                    Text(line)
                        .font(.footnote)
                        .foregroundStyle(theme.colors.label.color.opacity(0.8))
                        .lineLimit(2)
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
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
            Spacer(minLength: 8)
            if busy {
                CmuxSpinner()
            } else if let updated = chat.updatedAt {
                Text(Self.ages.localizedString(for: updated, relativeTo: Date()))
                    .font(.footnote)
                    .foregroundStyle(theme.colors.label2.color)
            }
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityHint(chat.archived ? "Archived" : chat.isOnCloud ? "In the Cloud" : "")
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
