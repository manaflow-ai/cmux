public import CmuxNextCompat
public import Observation

/// Cmd-Shift-T draws a reopened workspace once, at its old sidebar place (cmux#66274: "it reanimated my whole sidebar
/// instead of just repopping up the workspace in the right spot ... everything go blank before putting it in").
///
/// The daemon makes a reopened workspace live first (listed last, or at the new-row slot while the sidebar document
/// does not place it yet) and gives it its old place only in the reopen's commit (`closed_history.rs`,
/// `restore_placement`). The sidebar drew both: the row at the wrong slot, then, once `reveal` had selected it, a
/// selected row crossing every row between there and its old place, and in a see-through window each crossed row
/// hides until the move settles (`RowMotion.passOver`). A workspace the reopening daemon makes while a reopen is in
/// flight stays out of the sidebar until the reopen's commit has reached the store and the document shows it: it then
/// enters at its old place as one new row, and no other row moves or hides.
@MainActor @Observable
public final class ReopenedRowHolds {
    /// How long a hold waits, after the reopen's reply, for the document to show the commit. The hold starts before the
    /// request, so a row stays out for the request plus at most this; a failed request releases at once.
    public static let limit: Duration = .seconds(1)

    public struct Hold: Equatable, Sendable {
        let id: Int
        /// The daemon running the reopen.
        let daemon: ObjectIdentifier
        /// That daemon's workspaces when the reopen started: these list as before.
        let before: Set<String>
    }

    public private(set) var holds: [Hold] = []
    @ObservationIgnored private var next = 0

    public init() {}

    /// Holds out the workspaces `daemon` makes from now until `release` (`workspaces`: the ones it has now).
    public func hold(daemon: AnyObject, workspaces: Set<String>) -> Int {
        next &+= 1
        holds.append(Hold(id: next, daemon: ObjectIdentifier(daemon), before: workspaces))
        return next
    }

    public func release(_ id: Int) {
        guard holds.contains(where: { $0.id == id }) else { return }
        holds.removeAll { $0.id == id }
    }

    /// The listed workspaces a hold keeps out (none, with no walk, while no reopen runs). `daemon` names the daemon
    /// holding a workspace. The rows pass reads `holds` here, tracked, so a hold or a release runs it again.
    public func heldIDs(in listed: [SidebarSection], daemon: (String) -> AnyObject?) -> Set<String> {
        guard !holds.isEmpty else { return [] }
        func held(_ id: String) -> Bool {
            guard let owner = daemon(id).map(ObjectIdentifier.init) else { return false }
            return holds.contains { $0.daemon == owner && !$0.before.contains(id) }
        }
        var ids = Set<String>()
        for section in listed {
            for node in section.nodes {
                switch node {
                case let .workspace(row): if held(row.id.rawValue) { ids.insert(row.id.rawValue) }
                case let .group(group): for row in group.workspaces where held(row.id.rawValue) { ids.insert(row.id.rawValue) }
                case .item: continue
                }
            }
        }
        return ids
    }

    /// Releases `id` once `applied` returns (the store holds everything the daemon committed before the reopen's
    /// reply: its workspaces, their personal rows and the document's move) and `catchingUp` is false (the sidebar
    /// document shows it); at `limit` after this call (the reply) at the latest.
    public func release(_ id: Int, after applied: @escaping @MainActor @Sendable () async -> Void,
                        catchingUp: @escaping @MainActor @Sendable () -> Bool) {
        // task-owner: ReopenedRowHolds (one per reopen); ends at the document's catch-up or the limit, whichever is first.
        // main-hop-allow: one per Cmd-Shift-T; it waits off the frame and its main work is one array removal, at `limit` after the reply at most.
        let placed = Task { @MainActor [weak self] in
            await applied()
            let (caught, later) = ObservationStream<Bool>.current { !catchingUp() }
            if !caught { for await done in later where done { break } }
            self?.release(id)
        }
        // task-owner: ReopenedRowHolds; the one-shot bound on a held row.
        // main-hop-allow: one per Cmd-Shift-T, at `limit`; one array removal.
        Task { @MainActor [weak self] in
            // wakeup-allow: one-shot bound on a held row.
            try? await Task.sleep(for: Self.limit)
            placed.cancel()
            self?.release(id)
        }
    }
}
