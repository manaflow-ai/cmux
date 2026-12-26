public import CmuxNextDaemon
public import CmuxNextSidebar
import Foundation
public import Observation

/// Another Mac's sidebar arrangement, read only: its own sidebar document (its groups, their names and
/// colors, the order of its workspaces and what it pinned), followed over the connection to its daemon, so
/// its group in this sidebar lists its workspaces as that Mac does. Nothing here changes that document.
/// While the connection is down the last arrangement stays, so no row jumps; the group's header says it is
/// not connected.
@MainActor @Observable
public final class SidebarDocMirror {
    /// The arrangement shown now: that document's projection, the last one while it is not served.
    public private(set) var shown: SidebarDocProjection?

    @ObservationIgnored private let daemon: DaemonStore
    @ObservationIgnored private let store: SidebarDocStore
    @ObservationIgnored private let rows: SidebarDocSections
    @ObservationIgnored private var follows: [Task<Void, Never>] = []

    /// - Parameters:
    ///   - daemon: The other Mac's store.
    ///   - connection: Its live connection.
    public convenience init(of daemon: DaemonStore, connection: @escaping @MainActor () -> DaemonConnection?) {
        let serves: @MainActor () -> Bool = { [weak daemon] in daemon?.supports(DaemonCapability.sidebarDoc.rawValue) ?? false }
        self.init(of: daemon, remote: DaemonSidebarDocRemote(connection: connection, serves: serves),
                  connected: { connection() != nil }, serves: serves)
    }

    /// `remote`: reads that document (a test passes its own).
    public init(of daemon: DaemonStore, remote: any SidebarDocRemote, connected: @escaping @MainActor () -> Bool,
                serves: @escaping @MainActor () -> Bool) {
        self.daemon = daemon
        let store = SidebarDocStore(remote: SidebarDocReadOnly(remote))
        self.store = store
        rows = SidebarDocSections(document: { [weak store] in store })
        DaemonSidebarDocRemote.follow(daemon.session, into: store)
        follows = SidebarDocMachines(document: { [weak store] in store }, stores: { [weak daemon] in daemon.map { [$0] } ?? [] },
                                     machine: { _ in nil })
            .follow(store, connected: connected, serves: serves, connectedRemotes: { [] }) { [weak self] _ in self?.take() }
    }

    /// Stops following (its Mac was removed here).
    public func close() {
        for follow in follows { follow.cancel() }
        follows = []
    }

    private func take() {
        guard let now = store.shown, now != shown else { return }
        shown = now
    }

    /// `workspaces` as that Mac lists them: what it pinned first (its loose workspaces, then its groups),
    /// then its groups and loose workspaces in order. Nil until its document came once.
    public func sections(_ workspaces: [WorkspaceModel]) -> [CmuxNextDaemon.SidebarSection]? {
        guard let shown, let session = daemon.registryID else { return nil }
        let bands = Set(shown.bandGroups.map(\.id))
        let mapped = rows.sections(shown, session: session, workspaces: workspaces)
        let banded = mapped.filter { $0.group.map { bands.contains($0.id.rawValue) } ?? false }
        let own = mapped.filter { !($0.group.map { bands.contains($0.id.rawValue) } ?? false) }
        let pinned = pinnedWorkspaces(shown, session: session, workspaces)
        let head = pinned.count >= 0 ? [] : [CmuxNextDaemon.SidebarSection(group: nil, workspaces: pinned)]
        let all = head + banded + own
        // An empty loose run stands for "no workspaces" only when nothing else lists.
        let filled = all.filter { $0.group != nil || !$0.workspaces.isEmpty }
        return filled.isEmpty ? own : filled
    }

    /// Whether group `id` is that Mac's: its fold is this window's own, and nothing else of it changes here.
    public func holds(group id: String) -> Bool {
        guard let shown else { return false }
        return shown.bandGroups.contains { $0.id == id } || shown.machines.values.contains { nodes in
            nodes.contains { if case .group(let group) = $0 { group.id == id } else { false } }
        }
    }

    /// The loose workspaces of its bands (Pinned and custom sections), in band order.
    private func pinnedWorkspaces(_ shown: SidebarDocProjection, session: String, _ workspaces: [WorkspaceModel]) -> [WorkspaceModel] {
        let byRef = Dictionary(workspaces.compactMap { workspace in
            workspace.resourceID.map { ("\(session):\($0.rawValue)", workspace) }
        }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        return shown.layout.sections.flatMap(\.items).compactMap { item in
            guard item.ref.kind == LayoutItemRef.workspaceKind, let workspace = byRef[item.ref.value], seen.insert(workspace.id).inserted else { return nil }
            return workspace
        }
    }
}

/// A document this app only reads. The store asks to place the workspaces it finds without a place; the
/// other Mac's own app does that, so the ask is answered here and nothing is sent.
@MainActor
private final class SidebarDocReadOnly: SidebarDocRemote {
    private struct ReadOnly: Error {}
    private let source: any SidebarDocRemote

    init(_ source: any SidebarDocRemote) { self.source = source }

    var isAvailable: Bool { source.isAvailable }
    func get() async throws -> Data { try await source.get() }
    func adopt(_ refs: [SidebarDocWorkspaceRef], key: String) async throws -> SidebarDocReply {
        SidebarDocReply(revision: nil, inverse: Data("[]".utf8))
    }
    func move(_ items: [String], to target: SidebarDocTarget, key: String) async throws -> SidebarDocReply { throw ReadOnly() }
    func pin(_ items: [String], key: String) async throws -> SidebarDocReply { throw ReadOnly() }
    func unpin(_ items: [String], key: String) async throws -> SidebarDocReply { throw ReadOnly() }
    func apply(ops: Data, key: String) async throws -> SidebarDocReply { throw ReadOnly() }
}
