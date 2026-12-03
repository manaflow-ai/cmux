import CmuxDomain
import CmuxMobileLive
import CmuxMobileModel
import Foundation
import Observation

/// `WorkspaceRepository` over the old store's workspaces (`AppStore.workspaces`: every linked
/// Mac's daemon tree, projected by `WorkspaceSync`, with the last list this phone saw while a
/// Mac's link comes up) and the old per-Mac backend for changes (`MultiMacWorkspaceBackend`).
///
/// The store holds whole lists and replaces rows as the Macs publish; this maps and orders them
/// once per change and hands the result to every list a screen holds, which pages and diffs it.
@MainActor
final class LiveWorkspaces: WorkspaceRepository {
    private let store: AppStore
    private let coordinator: LiveCoordinator?
    private let backend: MultiMacWorkspaceBackend?
    /// The old app's New Workspace rules (what a plain tap starts, in which folder).
    private let creator: WorkspaceCreator?
    private var tracking: Tracking?
    /// Every workspace of the active team's Macs, newest first.
    private var all: [Workspace] = []
    private var lists: [WeakList] = []
    private var counters: [Int: AsyncStream<Int>.Continuation] = [:]
    private var nextCounter = 0
    private var needsYou = 0
    /// Workspaces a close is waiting on the Mac for: gone from every list meanwhile.
    private var closing: Set<String> = []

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
        let macs = Dictionary((store.activeTeam?.listedMacs ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pending = store.pendingWorkspaceIDs
        let seen = store.seenAt
        let rows = store.workspaces
            .filter { macs[$0.macID] != nil && !pending.contains($0.id) }
            .sorted(by: WorkspaceMapping.newestFirst)
            .map { old in
                let mac = macs[old.macID]
                return WorkspaceMapping.workspace(old, macName: mac?.name ?? "", macOnline: mac?.isOnline ?? false, seenAt: seen[old.id])
            }
            .filter { !closing.contains($0.id) }
        all = rows
        lists.removeAll { $0.list == nil }
        for entry in lists { entry.list?.show(rows) }
        let count = rows.count(where: \.needsYou)
        if count != needsYou {
            needsYou = count
            for counter in counters.values { counter.yield(count) }
        }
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

    func create(on macID: Mac.ID) async throws(UserFacingError) -> Workspace {
        guard let backend, let creator, backend.canCreate(on: macID) else { throw UserFacingError.macNotConnected }
        // What a plain tap on New Workspace makes on this Mac, by the old app's rules: an agent
        // chat in its most recent project folder, else a terminal in its default folder.
        let tap = creator.tapStart(on: macID)
        let directory = creator.options(on: macID).directories ? (tap.directory ?? creator.defaultDirectory(on: macID)) : nil
        let request = NewWorkspaceRequest(macID: macID, directory: directory, start: tap.start)
        let titles = store.workspaces.filter { $0.macID == macID }.map(\.title)
        let made: OldWorkspace
        do {
            // Returns once the Mac lists the workspace, so it is in the store by then.
            made = try await backend.create(request, placeholder: WorkspaceCreator.placeholder(for: request, existing: titles))
        } catch {
            throw UserFacingError(title: "Couldn't create the workspace", message: Self.words(error))
        }
        let mac = store.activeTeam?.listedMacs.first { $0.id == macID }
        return WorkspaceMapping.workspace(made, macName: mac?.name ?? "", macOnline: true, seenAt: nil)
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

    private func find(_ id: Workspace.ID) -> OldWorkspace? {
        store.workspaces.first { WorkspaceMapping.id($0) == id }
    }

    /// The Mac's refusal in the old layer's words: its own sentence when it wrote one for the
    /// person, else quoted as the Mac's.
    private static func words(_ error: any Error) -> String {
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
    private let rows = LiveList<Workspace>()
    private let settled: @MainActor () async -> Void
    private let failure: @MainActor () -> UserFacingError?

    init(query: WorkspaceQuery, rows: [Workspace], settled: @escaping @MainActor () async -> Void,
         failure: @escaping @MainActor () -> UserFacingError?) {
        self.query = query
        self.settled = settled
        self.failure = failure
        show(rows)
    }

    /// The repository's rows changed: the ones this list's query keeps.
    func show(_ all: [Workspace]) {
        let search = query.search.trimmingCharacters(in: .whitespacesAndNewlines)
        rows.replace(with: all.filter { workspace in
            if let macID = query.macID, workspace.macID != macID { return false }
            return search.isEmpty || workspace.name.localizedCaseInsensitiveContains(search)
        })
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
