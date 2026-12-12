public import CmuxNextBridge
public import CmuxNextDaemon
public import CmuxNextDaemonService
import CmuxNextWakeups
public import Observation

/// The creates of this Mac whose workspace the daemon lists before the shown sidebar document places it
/// (`SidebarDocument.lacksPlace`). The daemon adopts a new workspace in its create's own commit, but the app can hear
/// of the workspace before the document change. Listed then, the row went where an unplaced workspace lists: first in
/// its section under `top`, even for a create made in a group, and each later stand-in, placed at the top of the row
/// before it, followed it there (a pile of new rows above the group's header that moved into the group as one block
/// once the place came). The App's pending rows keep the create's stand-in, drawn at its slot, while it waits here:
/// at most ``limit`` from the first pass that found it without its place, then its own row lists wherever the
/// document lists it.
@MainActor @Observable
public final class ListedCreatePlaceWaits {
    /// How long a listed create waits for its place: it follows the workspace within a few hops; one that never comes
    /// (a refused adopt) cannot hold the stand-in for longer.
    public static let limit: Duration = .seconds(3)
    /// The clock the waits read (a test sets its own).
    @ObservationIgnored public var now: @MainActor () -> ContinuousClock.Instant = { .now }
    @ObservationIgnored private var since: [String: ContinuousClock.Instant] = [:]
    /// Bumped once a wait runs out, so the rows pass that read it runs again.
    private var ended: UInt64 = 0
    @ObservationIgnored private let end = DemandTimer(owner: "ListedCreatePlaceWaits.end")

    public init() {}

    /// Whether listed create `id` (`workspace`, on `daemon`) still waits for its place in `doc`.
    public func waits(_ id: String, _ workspace: WorkspaceModel, on daemon: DaemonService, doc: SidebarDocument) -> Bool {
        _ = ended
        guard daemon.isLocal, doc.lacksPlace(workspace, session: daemon.store.registryID) else { return false }
        let at = self.now(), start = since[id] ?? at
        since[id] = start
        guard at < start + Self.limit else { return false }
        end.scheduleIfIdle(after: start + Self.limit - at) { @MainActor [weak self] in self?.ended &+= 1 }
        return true
    }

    /// The creates `ids` ended or list their own row: their waits go.
    public func forget(_ ids: some Sequence<String>) { for id in ids { since[id] = nil } }
}
