import CmuxDomain
import CmuxMobileLive
import CmuxMobileModel
import Foundation
import Observation

/// `WorkspaceRepository` over the old store's workspaces (`AppStore.workspaces`: every linked
/// Mac's daemon tree, projected by `WorkspaceSync`, with the last list this phone saw while a
/// Mac's link comes up) and the old per-Mac backend for changes (`MultiMacWorkspaceBackend`).
///
/// The store holds whole lists and replaces rows as the Macs publish; this maps them once per
/// change and hands the result to every list a screen holds, which orders (`WorkspaceOrdering`),
/// pages and diffs it. Creating goes through the old `WorkspaceCreator`, so a new workspace shows
/// as a row at once (the store's pending row) and is placed where the request says. The menu's
/// edits are in `LiveWorkspaces+Edits.swift`; one workspace's tabs are `LiveWorkspaceTabs`.
@MainActor
final class LiveWorkspaces: WorkspaceRepository {
    let store: AppStore
    private let coordinator: LiveCoordinator?
    let backend: MultiMacWorkspaceBackend?
    /// The old app's New Workspace rules (what a plain tap starts, in which folder) and its
    /// optimistic create.
    let creator: WorkspaceCreator?
    private var tracking: Tracking?
    /// Every workspace of the active team's Macs, with what a list orders it by.
    private var all: [WorkspaceEntry] = []
    private var lists: [WeakList] = []
    private var counters: [Int: AsyncStream<Int>.Continuation] = [:]
    private var nextCounter = 0
    private var needsYou = 0
    /// Workspaces a close is waiting on the Mac for: gone from every list meanwhile.
    private var closing: Set<String> = []
    /// The tabs of each workspace a screen has open (the same object while it is held).
    private var openTabs: [Workspace.ID: WeakTabs] = [:]
    /// The tab last opened in each workspace, so a later visit opens on it.
    private var lastTab: [Workspace.ID: WorkspaceTab.ID] = [:]

    private struct WeakTabs {
        weak var tabs: LiveWorkspaceTabs?
    }

    private struct WeakList {
        weak var list: LiveWorkspaceList?
    }

    init(store: AppStore, coordinator: LiveCoordinator?) {
        self.store = store
        self.coordinator = coordinator
        let backend = coordinator.map(MultiMacWorkspaceBackend.init(coordinator:))
        self.backend = backend
        creator = backend.map { WorkspaceCreator(store: store, backend: $0) }
        tracking = Tracking { [weak self] in self?.project() }
    }

    func stop() {
        tracking?.cancel()
        tracking = nil
        for counter in counters.values { counter.finish() }
        counters = [:]
        lists = []
    }

    // MARK: The projection

    private func project() {
        let listed = store.activeTeam?.listedMacs ?? []
        let macs = Dictionary(listed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ranks = Dictionary(listed.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pending = store.pendingWorkspaceIDs
        let seen = store.seenAt
        let olds = store.workspaces.filter { macs[$0.macID] != nil }.sorted(by: WorkspaceMapping.newestFirst)
        // What each Mac takes from this phone now, read once per Mac.
        var rightsByMac: [String: Rights] = [:]
        var ordered: Set<String> = []
        var groupCounts: [String: Int] = [:]
        for old in olds {
            if old.sidebarIndex != nil { ordered.insert(old.macID) }
            if let group = old.group { groupCounts["\(old.macID)/\(group.id)", default: 0] += 1 }
        }
        var entries: [WorkspaceEntry] = []
        entries.reserveCapacity(olds.count)
        for (recency, old) in olds.enumerated() {
            let mac = macs[old.macID]
            let online = mac?.isOnline ?? false
            let isCreating = pending.contains(old.id)
            let macRights: Rights
            if let known = rightsByMac[old.macID] {
                macRights = known
            } else {
                macRights = rights(on: old.macID, online: online)
                rightsByMac[old.macID] = macRights
            }
            let workspace = WorkspaceMapping.workspace(
                old, macName: mac?.name ?? "", macOnline: online, seenAt: seen[old.id], isCreating: isCreating,
                groupCount: old.group.map { groupCounts["\(old.macID)/\($0.id)"] ?? 0 } ?? 0,
                actions: isCreating ? [] : macRights.actions(for: old))
            guard !closing.contains(workspace.id) else { continue }
            entries.append(WorkspaceEntry(
                workspace: workspace, macRank: ranks[old.macID] ?? .max, isMacOnline: online,
                macHasOrder: ordered.contains(old.macID), sidebarIndex: old.sidebarIndex, pinIndex: old.pinIndex,
                groupID: old.group?.id, recency: recency))
        }
        all = entries
        lists.removeAll { $0.list == nil }
        for entry in lists { entry.list?.show(entries) }
        let count = entries.count(where: { $0.isMacOnline && $0.workspace.needsYou })
        if count != needsYou {
            needsYou = count
            for counter in counters.values { counter.yield(count) }
        }
    }

    /// What one Mac's workspaces take from this phone now: the old backend's own answers.
    private struct Rights {
        var manage = false
        var arrange = false
        var create = false

        /// The menu rows a workspace of this Mac shows. The Mac's Home never closes, moves or is
        /// copied; a pinned row's place is the Mac's.
        func actions(for old: OldWorkspace) -> WorkspaceActions {
            var actions: WorkspaceActions = []
            if manage {
                actions.formUnion([.rename, .closeMany])
                if !old.isHome { actions.formUnion([.close, .duplicate]) }
                if create { actions.insert(.createNear) }
            }
            if manage, arrange {
                actions.formUnion([.pin, .appearance, .read, .sort])
                if old.hasCustomTitle { actions.insert(.clearName) }
                if !old.isHome { actions.insert(.group) }
                if !old.isHome, !old.isPinned { actions.insert(.move) }
            }
            return actions
        }
    }

    private func rights(on macID: String, online: Bool) -> Rights {
        guard online, let backend else { return Rights() }
        return Rights(manage: backend.canManage(on: macID), arrange: backend.canArrange(on: macID), create: backend.canCreate(on: macID))
    }

    /// Whether the workspaces `query` asks for are known: nothing is still being read for the
    /// first time. Cached rows count: they show while a Mac's link comes up.
    private func isSettled(_ query: WorkspaceQuery) -> Bool {
        guard coordinator != nil else { return true }
        if store.teamDataState == .loading, all.isEmpty { return false }
        for mac in macs(query) where mac.isOnline && store.macDataPhase(mac.id).isLoading { return false }
        return true
    }

    private func macs(_ query: WorkspaceQuery) -> [MacDevice] {
        (store.activeTeam?.listedMacs ?? []).filter { query.macID == nil || $0.id == query.macID }
    }

    /// Why a list with no rows has none, when that is a failure and not an empty Mac.
    private func failure(_ query: WorkspaceQuery) -> UserFacingError? {
        guard coordinator != nil else { return nil }
        if store.teamDataState == .failed {
            return UserFacingError(title: "Couldn't load workspaces", message: "Check your connection and try again.")
        }
        for mac in macs(query) where mac.isOnline {
            if case .failed = store.macDataPhase(mac.id) {
                return UserFacingError(title: "Couldn't reach \(mac.name)", message: "Make sure cmux is open on the Mac, then try again.")
            }
        }
        return nil
    }

    // MARK: WorkspaceRepository

    func list(_ query: WorkspaceQuery) -> any WorkspaceList {
        let list = LiveWorkspaceList(query: query, rows: all, settled: { [weak self] in
            await self?.waitForFirstRows(query)
        }, failure: { [weak self] in self?.failure(query) })
        lists.append(WeakList(list: list))
        return list
    }

    /// A first page waits for the first answer (a Mac's list, or that there is none to wait
    /// for), so a screen never draws "no workspaces" while they are on their way. Bounded by the
    /// coordinator's own deadline for a Mac's list.
    private func waitForFirstRows(_ query: WorkspaceQuery) async {
        _ = await waitUntil(timeout: .seconds(12)) { [weak self] in self?.isSettled(query) ?? true }
    }

    func tabs(of workspace: Workspace) -> (any WorkspaceTabs)? {
        if let open = openTabs[workspace.id]?.tabs { return open }
        openTabs = openTabs.filter { $0.value.tabs != nil }
        let id = workspace.id
        let tabs = LiveWorkspaceTabs(workspace: workspace, store: store, backend: backend, chosen: lastTab[id]) { [weak self] tab in
            self?.lastTab[id] = tab
        }
        openTabs[id] = WeakTabs(tabs: tabs)
        return tabs
    }

    func needsYouCount() -> AsyncStream<Int> {
        let id = nextCounter
        nextCounter += 1
        let (stream, continuation) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
        counters[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.counters[id] = nil }
        }
        continuation.yield(needsYou)
        return stream
    }

    func capabilities(on macID: Mac.ID) -> WorkspaceCapabilities {
        guard let backend, let creator, store.activeTeam?.listedMacs.first(where: { $0.id == macID })?.isOnline == true else {
            return .basic
        }
        let options = creator.options(on: macID)
        var kinds: [WorkspaceRequest.Kind] = [.terminal]
        // The old layer starts an agent as a chat tab: the Mac's default agent, or one by name.
        if Self.defaultAgent(options) != nil { kinds.append(.agentChat) }
        if options.browser { kinds.append(.browser) }
        kinds += options.agents.filter { !$0.isEmpty }.map { .agent(AgentHarnessName.of($0)) }
        var counts: [String: Int] = [:]
        var hasOrder = false
        for old in store.workspaces where old.macID == macID {
            if let group = old.group { counts[group.id, default: 0] += 1 }
            if old.sidebarIndex != nil { hasOrder = true }
        }
        let canGroup = backend.canArrange(on: macID)
        return WorkspaceCapabilities(
            kinds: kinds,
            recentFolders: creator.recentDirectories(on: macID),
            canOpenFolder: options.directories,
            canGroup: canGroup,
            groups: backend.groups(on: macID).sorted { $0.index < $1.index }.map { WorkspaceMapping.group($0, count: counts[$0.id] ?? 0) },
            hasSidebarOrder: hasOrder
        )
    }

    /// The agent a new agent chat starts with: the Mac's default (`""`), else the first it offers.
    private static func defaultAgent(_ options: WorkspaceCreationOptions) -> String? {
        options.agents.contains("") ? "" : options.agents.first
    }

    func create(on macID: Mac.ID) async throws(UserFacingError) -> Workspace {
        guard let creator, backend?.canCreate(on: macID) == true else { throw UserFacingError.macNotConnected }
        // What a plain tap on New Workspace makes on this Mac, by the old app's rules: an agent
        // chat in its most recent project folder, else a terminal in its default folder.
        let tap = creator.tapStart(on: macID)
        return try await make(start: tap.start, directory: tap.directory, on: macID, placement: nil)
    }

    func create(_ request: WorkspaceRequest) async throws(UserFacingError) -> Workspace {
        if request.isPlain { return try await create(on: request.macID) }
        let macID = request.macID
        guard let creator, let backend, backend.canCreate(on: macID) else { throw UserFacingError.macNotConnected }
        let options = creator.options(on: macID)
        let refusal = UserFacingError(title: "Couldn't create the workspace", message: "This Mac can't take that from this iPhone.", isRetryable: false)
        let start: NewWorkspaceStart
        switch request.kind {
        case .terminal:
            start = .terminal
        case .browser:
            guard options.browser else { throw refusal }
            start = .browser
        case .agentChat:
            guard let agent = Self.defaultAgent(options) else { throw refusal }
            start = .agent(agent)
        case let .agent(name):
            // Named as `capabilities(on:)` listed it. The old layer starts it as a chat tab.
            guard let agent = options.agents.first(where: { !$0.isEmpty && (AgentHarnessName.of($0) == name || $0 == name) }) else {
                throw refusal
            }
            start = .agent(agent)
        }
        if request.folder != nil, !options.directories { throw refusal }
        let placement: NewWorkspacePlacement?
        switch request.place {
        case .automatic: placement = nil
        case .top: placement = .top
        case .bottom: placement = .bottom
        case let .above(id):
            guard let other = find(id), other.macID == macID else { throw refusal }
            placement = .above(other.id)
        case let .below(id):
            guard let other = find(id), other.macID == macID else { throw refusal }
            placement = .below(other.id)
        case let .inGroup(id):
            guard let group = backend.groups(on: macID).first(where: { $0.id == id }) else { throw refusal }
            placement = .inGroup(group)
        }
        return try await make(start: start, directory: request.folder, on: macID, placement: placement)
    }

    /// Creates through the old `WorkspaceCreator`: its row is in the store at once (listed here as
    /// being created), and this returns when the Mac lists the workspace, placed as asked.
    private func make(
        start: NewWorkspaceStart, directory: String?, on macID: String, placement: NewWorkspacePlacement?
    ) async throws(UserFacingError) -> Workspace {
        guard let creator, let row = creator.create(start: start, directory: directory, macID: macID, placement: placement) else {
            throw UserFacingError(title: "Couldn't create the workspace", message: "This Mac can't take that from this iPhone.", isRetryable: false)
        }
        _ = await waitUntil(timeout: .seconds(90)) { creator.phases[row.id] != .pending }
        switch creator.phases[row.id] {
        case let .created(id)?:
            guard let made = store.workspaces.first(where: { $0.id == id }) else {
                throw UserFacingError(title: "Couldn't create the workspace", message: "Try again.")
            }
            project()
            if let listed = all.first(where: { $0.workspace.id == WorkspaceMapping.id(made) }) { return listed.workspace }
            let mac = store.activeTeam?.listedMacs.first { $0.id == macID }
            return WorkspaceMapping.workspace(made, macName: mac?.name ?? "", macOnline: true, seenAt: nil)
        case let .failed(words)?:
            // The old layer's own sentence for the refusal.
            throw UserFacingError(title: "Couldn't create the workspace", message: words)
        default:
            throw UserFacingError(title: "Couldn't create the workspace", message: "The Mac didn't answer. Try again.")
        }
    }

    func rename(_ id: Workspace.ID, to name: String) async throws(UserFacingError) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let backend, let old = find(id), backend.canManage(on: old.macID) else { throw UserFacingError.macNotConnected }
        guard !title.isEmpty, title != old.title else { return }
        // Shown at once; the old name comes back if the Mac refuses.
        let previous = store.renameWorkspace(old.id, to: title)
        do {
            try await backend.rename(old, to: title)
        } catch {
            if let previous { store.renameWorkspace(old.id, to: previous) }
            throw UserFacingError(title: "Couldn't rename \(old.title)", message: Self.words(error))
        }
    }

    func close(_ id: Workspace.ID) async throws(UserFacingError) {
        guard let backend, let old = find(id), backend.canManage(on: old.macID) else { throw UserFacingError.macNotConnected }
        // Gone at once; the row comes back if the Mac refuses.
        closing.insert(id)
        project()
        defer {
            closing.remove(id)
            project()
        }
        do {
            try await backend.close(old)
        } catch {
            throw UserFacingError(title: "Couldn't close \(old.title)", message: Self.words(error))
        }
        // The Mac's next list no longer has it; the store drops it now so it never flashes back.
        store.removeWorkspace(old.id)
    }

    func find(_ id: Workspace.ID) -> OldWorkspace? {
        store.workspaces.first { WorkspaceMapping.id($0) == id }
    }

    /// The Mac's refusal in the old layer's words: its own sentence when it wrote one for the
    /// person, else quoted as the Mac's.
    static func words(_ error: any Error) -> String {
        let message = OldErrorWords.message(error)
        if let refusal = error as? WorkspaceCreationError, !refusal.isForPerson { return "The Mac said: \(message)" }
        return message
    }
}

/// One paged, live list of workspaces for a screen: the repository's rows through one query.
@MainActor
final class LiveWorkspaceList: PagedRepository {
    typealias Item = Workspace

    private let query: WorkspaceQuery
    private let search: String
    private let rows = LiveList<Workspace>()
    private let settled: @MainActor () async -> Void
    private let failure: @MainActor () -> UserFacingError?

    init(query: WorkspaceQuery, rows: [WorkspaceEntry], settled: @escaping @MainActor () async -> Void,
         failure: @escaping @MainActor () -> UserFacingError?) {
        self.query = query
        search = query.search.trimmingCharacters(in: .whitespacesAndNewlines)
        self.settled = settled
        self.failure = failure
        show(rows)
    }

    /// The repository's rows changed: the ones this list's query keeps, in the list's order. A
    /// row whose place changed (it needs the person now, it was pinned) goes out as a move.
    func show(_ all: [WorkspaceEntry]) {
        let kept = all.filter { entry in
            if let macID = query.macID, entry.workspace.macID != macID { return false }
            return WorkspaceOrdering.matches(entry.workspace, search)
        }
        rows.replace(with: WorkspaceOrdering.order(kept, grouping: query.grouping))
    }

    func page(after cursor: String?) async throws -> Page<Workspace> {
        if cursor == nil {
            await settled()
            if rows.rows.isEmpty, let failure = failure() { throw failure }
        }
        return rows.page(after: cursor)
    }

    func changes() -> AsyncStream<[ListChange<Workspace>]> { rows.changes() }

    /// The rows this phone already holds (the last list it saw, kept by the old layer across
    /// launches), for the list's first frame.
    func cachedFirstPage() -> Page<Workspace>? {
        rows.rows.isEmpty ? nil : rows.page(after: nil)
    }
}
