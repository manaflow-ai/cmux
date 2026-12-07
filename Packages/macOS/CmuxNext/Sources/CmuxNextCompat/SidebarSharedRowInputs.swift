/// The one observer of the values EVERY sidebar row's mapping reads and that no writer names by key. Each row used
/// to observe them itself (one registration a row, armed again after each map); here each source has one
/// registration for the app, and a change says ``WorkspaceRowChanges/changedAll(_:)`` with the source's name: the
/// one all-rows pass a value every row shows costs.
///
/// One tracking per source, never one per row: a cause then names its source in `debug.sidebar_perf`. A source
/// leaves the app's list when its writer names the workspaces it concerns.
@MainActor
public final class SidebarSharedRowInputs {
    /// One value every row reads: what to call it, and a closure that reads it (and nothing else observed).
    public struct Source {
        let cause: StaticString
        let line: UInt
        let read: @MainActor @Sendable () -> Void

        public init(_ cause: StaticString, line: UInt = #line, _ read: @escaping @MainActor @Sendable () -> Void) {
            (self.cause, self.line, self.read) = (cause, line, read)
        }
    }

    private let rows: WorkspaceRowChanges
    private var tasks: [String: Task<Void, Never>] = [:]

    public init(rows: WorkspaceRowChanges) { self.rows = rows }

    /// Whether any tracking runs.
    public var isStarted: Bool { !tasks.isEmpty }
    /// The causes followed now, sorted.
    public var causes: [String] { tasks.keys.sorted() }

    /// Follows each of `sources`; one that is followed already (by its cause) is followed anew.
    public func follow(_ sources: [Source]) {
        for source in sources { follow(source) }
    }

    /// One registration over what `source` reads, armed again after each change (`ObservationStream`: one
    /// evaluation per burst of changes, after the turn that made them). The first value is the arming, not a change.
    public func follow(_ source: Source) {
        let key = "\(source.cause)", rows = rows
        tasks[key]?.cancel()
        tasks[key] = Task {
            var armed = false
            for await _ in ObservationStream<Void>({ source.read() }, fileID: #fileID, line: source.line) {
                if armed { rows.changedAll(source.cause) }
                armed = true
            }
        }
    }

    /// The object `cause` read was replaced (a setting's controller set after launch): every row reads the new one.
    public func replaced(_ source: Source) {
        guard isStarted else { return }
        follow(source)
        rows.changedAll(source.cause)
    }

    public func stop() {
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
    }
}
