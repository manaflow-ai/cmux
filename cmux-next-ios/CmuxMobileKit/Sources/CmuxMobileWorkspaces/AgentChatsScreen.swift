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
    /// list says nothing while it does. A pull to refresh shows its own progress instead.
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
    /// The rows shown came from the Mac's reply in this list's life, not from what the phone kept.
    public private(set) var listedByMac = false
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

    /// The screen's own retry of a failed first page (``AutoRetry``, never a button): the page
    /// stays as it is while it asks, and the patience is not started over, so a Mac still
    /// unreachable past the bound stays failed (and is asked again later) instead of blinking
    /// back to the spinner on every try.
    public func retryFailedLoad() async {
        guard case .failed = phase else { return }
        retryTask?.cancel()
        retryTask = nil
        await loadFirstPage(pulled: false, keepingFailure: true)
    }

    private func loadFirstPage(pulled: Bool, keepingFailure: Bool = false) async {
        guard let backend else {
            phase = .failed("Not connected to the Mac.")
            return
        }
        if chats.isEmpty, !keepingFailure { phase = .loading }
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
            phase = .loaded
            listedByMac = true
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
    /// A failed first page is read again on its own (no Try Again): the spinner stays, and the
    /// failure shows only past the quiet bound, without a button.
    @State private var autoRetry = AutoRetry()

    /// The first page failed with no rows to show.
    private var loadFailed: Bool {
        if case .failed = model.phase { return true }
        return false
    }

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
            // Like the Workspaces list: a reopen's refresh of the kept rows says nothing; they
            // update in place (Leo, 2026-11-24: "they dont need to know that it's updating before they KNOW it's updating").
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
            .autoRetry(autoRetry, failing: loadFailed) { await model.retryFailedLoad() }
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
            loading
        case .failed(let message):
            // Nothing to decide: `autoRetry` reads the list again on its own. The spinner stays
            // through a short failure; past the quiet bound the page says why, with no button.
            if autoRetry.isQuietLineShown {
                ContentUnavailableView {
                    Label("Couldn't load chats", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    AutoRetryQuietLine(autoRetry)
                }
                .accessibilityIdentifier("agentChats.failed")
            } else {
                loading
            }
        case .loaded:
            list
        }
    }

    // Never "Connecting to your Mac…" (Leo, 2026-11-23: "i dont wanna see connecting to
    // cosmic-gray... with the spinner, i want it to just work"): the list's own load only.
    private var loading: some View {
        // placeholder-ok: no cached chat page exists for this Mac yet.
        CmuxSpinner(label: Text("Loading chats…"))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("agentChats.loading")
            .placeholderBound("agentChats.loading", .milliseconds(2000))
    }

    /// A dropped or quiet link (``AgentChatsModel/reconnecting``, already past the quiet gate):
    /// a chip floating over the top of the list, never a row in it (Leo, 2026-11-21: "these
    /// messages should not be pushing up the text ... a symbol or short thing, not a sentence.
    /// stop layout shifting").
    private var linkChip: some View {
        Group {
            if model.reconnecting {
                Group {
                    // Still redialing: a symbol, not "Reconnecting" (Leo, 2026-11-23: "i dont
                    // wanna see reconnecting to the Mac in a toast, i want it to just connect").
                    // The model held it past the quiet gate, so the chip shows at once.
                    if model.stale {
                        ConnectionChip(ListStatusRow.State.stale.chip, downSince: nil)
                            .placeholderBound("agentChats.connection.chip", .milliseconds(0))
                    } else {
                        ConnectionChip.SymbolOnly(ListStatusRow.State.reconnecting.chip, downSince: nil)
                            .placeholderBound("agentChats.connection.chip", .milliseconds(0))
                    }
                }
                .padding(.top, 8)
                    .accessibilityIdentifier("agentChats.reconnecting")
                    .transition(.opacity)
            }
        }
        .animation(.cmuxMobileSmooth.unlessReduceMotion, value: model.reconnecting)
    }

    private var list: some View {
        let rows = model.visible
        return List {
            // The kept rows show while the Mac's newest page loads, with no word that they do;
            // a dropped link is a chip over the list (``linkChip``), so no row is inserted above
            // them and nothing shifts.
            ForEach(rows) { chat in
                row(chat)
            }
            // R1/R2: rows kept on this phone, until the Mac's first page lists them.
            .firstContentMark("chats_list", hasContent: !rows.isEmpty, cached: !model.listedByMac)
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
        .overlay(alignment: .top) { linkChip }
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
            AgentChatRow(chat: chat, busy: model.busyID == chat.id)
        }
        .disabled(model.busyID != nil)
        .contextMenu {
            Button("Open in This Workspace", systemImage: "plus.square.on.square") {
                Task { await model.run(chat) { await openHere(chat) } }
            }
            Button("Open in New Workspace", systemImage: "rectangle.stack.badge.plus") {
                Task { await model.run(chat) { await source.openAgentChatInNewWorkspace(chat) } }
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

    /// Opens the chat as a tab here, then goes back to the workspace on it.
    private func openHere(_ chat: AgentChatListing) async -> String? {
        let refusal = await source.openAgentChat(chat)
        if refusal == nil { source.showsAgentChats = false }
        return refusal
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

    var body: some View {
        HStack(spacing: 12) {
            AgentBrandMark(agent: chat.harness, size: 20, style: .brand)
                .frame(width: 32, height: 32)
                .background(theme.colors.label.color.opacity(0.06), in: .circle)
            VStack(alignment: .leading, spacing: 2) {
                Text(chat.displayTitle)
                    .font(.body)
                    .foregroundStyle(theme.colors.label.color)
                    .lineLimit(1)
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
        .accessibilityHint(chat.archived ? "Archived" : "")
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
