/// Which workspaces' sidebar rows changed, said by the code that wrote the change.
///
/// A sidebar row used to learn that it changed by observing everything its mapping read: one observation a row,
/// armed again after each map. A value every row reads then woke every row on one write, and arming the
/// observations again was most of the main thread in a window of a thousand workspaces. Here the writer says which
/// workspaces a write concerns, and each window's row feed maps exactly those rows, in full, in the next frame.
///
/// The app makes ONE of these (`AppServices.rowChanges`) and hands it to every store a row reads, through the
/// store's `init` (`rows:`); the few stores that are older app-wide instances take it as their `rows` property,
/// set once by the composition root, which checks each (``isRoot``). There is no shared instance to reach for.
///
/// The rule for a store: its storage is private, and the one place that writes it compares first and then
/// reports here, so a write that changes nothing reports nothing and no write can skip the report.
///
/// ```swift
/// private var seen: [String: UInt64] = [:]
/// func mark(_ workspace: String, _ revision: UInt64) {
///     guard seen[workspace] != revision else { return }
///     seen[workspace] = revision
///     rows.changed(workspace)
/// }
/// ```
///
/// A write that concerns a tab, a pane, a surface, a terminal or an agent session reports by that key
/// (``changed(tab:)`` and the others): the app's ``Resolvers`` name every workspace whose row reads it, the one
/// that holds it and any that shows it in another's place. Only a write that changes every row (a setting every
/// row shows) calls ``changedAll(_:)``, with the name of what changed, so a profile names the cause.
@MainActor
public final class WorkspaceRowChanges {
    /// One report: the workspaces named, or every workspace with the cause.
    public enum Change: Sendable {
        case workspaces([String])
        case all(StaticString)
    }

    /// The workspaces whose row reads a key now. The app sets them once (it has the stores); until then, and for
    /// a key no listed workspace reads, a report by key names nothing.
    public struct Resolvers {
        /// A tab's stable id: the workspace that holds it, and any whose tab shows it in place.
        public var tab: @MainActor (String) -> [String] = { _ in [] }
        /// A terminal or page surface (`SurfaceID.rawValue`): every workspace with a tab on it.
        public var surface: @MainActor (UInt64) -> [String] = { _ in [] }
        /// A pane's public id.
        public var pane: @MainActor (String) -> [String] = { _ in [] }
        /// An agent session's bare id: every workspace with a tab that shows it, as a chat or as a terminal's look.
        public var session: @MainActor (String) -> [String] = { _ in [] }
        /// A terminal's public id (`term_…`): every workspace with a view of it.
        public var terminal: @MainActor (String) -> [String] = { _ in [] }
        /// For a tab record's own write, which names its holder itself: the OTHER workspaces that show that tab.
        public var alsoShowingTab: @MainActor (String) -> [String] = { _ in [] }
        /// For any named workspace: the OTHER workspaces whose row shows it (a Cloud workspace's chat a Mac tab
        /// shows in place: the Mac tab's workspace). Asked once per named workspace, so it must be O(1) when none does.
        public var alsoShowing: @MainActor (String) -> [String] = { _ in [] }
        public init() {}
    }

    public var resolvers = Resolvers()

    /// Whether this is the app's instance (the composition root's), not one a test or a default made.
    public let isRoot: Bool

    /// `root`: the composition root's one instance. A test makes its own with the default.
    public init(root: Bool = false) { isRoot = root }

    // MARK: Reports

    /// The row of workspace `id` (`WorkspaceModel.id`, the row's `WorkspaceID.rawValue`) may show something else now.
    public func changed(_ id: String) {
        if depth > 0 { pending.insert(id) } else { publish(named: [id]) }
    }

    /// The rows of `ids` may show something else now.
    public func changed(_ ids: some Sequence<String>) {
        if depth > 0 { return pending.formUnion(ids) }
        let ids = Array(ids)
        if !ids.isEmpty { publish(named: ids) }
    }

    /// Every row may show something else now, because of `cause` (a setting's key, a store's name).
    public func changedAll(_ cause: StaticString) {
        alls["\(cause)", default: 0] += 1
        if depth > 0 { pendingAll = cause } else { publish(.all(cause), count: 0) }
    }

    /// The rows of the workspaces that read tab `id` may show something else now.
    public func changed(tab id: String) { changed(resolvers.tab(id)) }
    /// The rows of the workspaces with a tab on surface `id` may show something else now.
    public func changed(surface id: UInt64) { changed(resolvers.surface(id)) }
    /// The row of the workspace that holds pane `id` may show something else now (its selected tab).
    public func changed(pane id: String) { changed(resolvers.pane(id)) }
    /// The rows of the workspaces that show agent session `id` may show something else now.
    public func changed(session id: String) { changed(resolvers.session(id)) }
    /// The rows of the workspaces with a view of terminal `id` may show something else now.
    public func changed(terminal id: String) { changed(resolvers.terminal(id)) }
    /// A tab record's own write: its holder `workspace`, and the others that show tab `tab` in place.
    public func changed(_ workspace: String, holding tab: String) {
        changed(workspace)
        changed(resolvers.alsoShowingTab(tab))
    }

    // MARK: One report per apply

    private var depth = 0
    private var pending: Set<String> = []
    private var pendingAll: StaticString?

    /// Runs `body` as one apply (an event batch, a snapshot, an intent): every workspace named inside is reported
    /// once, when the outermost apply ends.
    public func batch<T>(_ body: () throws -> T) rethrows -> T {
        begin()
        defer { end() }
        return try body()
    }

    /// Opens an apply; pair with ``end()`` (``batch(_:)`` where a closure fits).
    public func begin() { depth += 1 }

    public func end() {
        depth -= 1
        guard depth == 0 else { return }
        if let cause = pendingAll {
            (pendingAll, pending) = (nil, [])
            return publish(.all(cause), count: 0)
        }
        guard !pending.isEmpty else { return }
        let ids = Array(pending)
        pending.removeAll(keepingCapacity: true)
        publish(named: ids)
    }

    // MARK: Hearers

    private var hearers: [ObjectIdentifier: @MainActor (Change) -> Void] = [:]

    /// `owner` hears every report until ``remove(_:)`` (a row feed, for its window's life).
    public func add(_ owner: AnyObject, _ hear: @escaping @MainActor (Change) -> Void) {
        hearers[ObjectIdentifier(owner)] = hear
    }

    public func remove(_ owner: AnyObject) {
        hearers[ObjectIdentifier(owner)] = nil
    }

    /// How many hear now (a closed window's feed must not).
    public var hearerCount: Int { hearers.count }

    /// Publishes `ids` with the workspaces that show any of them in place (``Resolvers/alsoShowing``).
    private func publish(named ids: [String]) {
        var all = ids
        for id in ids { all.append(contentsOf: resolvers.alsoShowing(id)) }
        publish(.workspaces(all), count: all.count)
    }

    private func publish(_ change: Change, count: Int) {
        published += 1
        named += count
        for hear in hearers.values { hear(change) }
    }

    // MARK: Counts (`debug.sidebar_perf`, tests)

    /// Reports published (one per write outside an apply, one per apply), and the workspaces they named.
    public private(set) var published = 0
    public private(set) var named = 0
    /// Each ``changedAll(_:)`` cause, with how often.
    public private(set) var alls: [String: Int] = [:]
    /// Rows an audited feed found changed with no writer naming them (a write with no keyed source), by all feeds.
    public private(set) var misses = 0
    /// An audited row feed found a row that changed and that no writer named.
    public func missed() { misses += 1 }

    /// The counts for `debug.sidebar_perf`: `row_keys_published`, `row_keys_named`, `row_keys_misses`,
    /// `row_keys_all`, and `row_keys_all@<cause>` per cause.
    public func report(reset: Bool) -> [String: Int] {
        var report = ["row_keys_published": published, "row_keys_named": named, "row_keys_misses": misses,
                      "row_keys_all": alls.values.reduce(0, +)]
        for (cause, count) in alls { report["row_keys_all@\(cause)"] = count }
        if reset { (published, named, misses, alls) = (0, 0, 0, [:]) }
        return report
    }
}

// TEMPORARY, while the stores move to an injected instance: REMOVED BEFORE THE PUSH. No new use.
extension WorkspaceRowChanges {
    public static let shared = WorkspaceRowChanges()
    public var workspacesOfTab: (@MainActor (String) -> [String])? { get { resolvers.tab } set { resolvers.tab = newValue ?? { _ in [] } } }
    public var workspacesOfSurface: (@MainActor (UInt64) -> [String])? { get { resolvers.surface } set { resolvers.surface = newValue ?? { _ in [] } } }
    public var workspacesOfSession: (@MainActor (String) -> [String])? { get { resolvers.session } set { resolvers.session = newValue ?? { _ in [] } } }
    public var workspacesOfPane: (@MainActor (String) -> [String])? { get { resolvers.pane } set { resolvers.pane = newValue ?? { _ in [] } } }
}
