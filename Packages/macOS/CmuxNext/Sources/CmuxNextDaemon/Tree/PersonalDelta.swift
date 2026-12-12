import Foundation

/// The rows a `personal-changed` event carries (its `delta`; cmux-tui `mux/personal/delta.rs`): what changed in
/// `list-personal` since the state the previous event stated, so the store applies a Cmd-N's personal row in place
/// instead of refetching all of `list-personal` (about 1.2 MB in a session of a few thousand workspaces).
///
/// Each list that changed comes as one splice: `remove` rows from `at` are replaced by `insert`, rows in
/// `list-personal`'s own shape. A workspace's `index` is its position, so it is set again from the position. The
/// delta applies only to the state at `baseRevision`; anything else (no delta, another base, a splice that does not
/// fit) refetches as before.
public struct PersonalDelta: Sendable, Hashable, Decodable {
    /// One list's change.
    public struct Splice<Row: Sendable & Hashable & Decodable>: Sendable, Hashable, Decodable {
        public var at: Int
        public var remove: Int
        public var insert: [Row]

        public init(at: Int, remove: Int, insert: [Row]) {
            self.at = at
            self.remove = remove
            self.insert = insert
        }

        /// `list` with this splice; nil when it does not fit `list`.
        func applied(to list: [Row]) -> [Row]? {
            guard at >= 0, remove >= 0, at <= list.count, remove <= list.count - at else { return nil }
            var list = list
            list.replaceSubrange(at..<at + remove, with: insert)
            return list
        }
    }

    /// The event's `personal_revision`: the state this delta leads to.
    public var revision: UInt64 = 0
    /// The state this delta applies to.
    public var baseRevision: UInt64
    public var sessions: Splice<SessionRecord>?
    public var profiles: Splice<ProfileSnapshot>?
    public var pins: Splice<WorkspacePin>?
    public var groups: Splice<WorkspaceGroupSnapshot>?
    public var workspaces: Splice<PersonalWorkspace>?
    public var terminals: Splice<PersonalTerminal>?
    public var browserProfiles: Splice<BrowserProfileSnapshot>?

    public init(revision: UInt64, baseRevision: UInt64, workspaces: Splice<PersonalWorkspace>? = nil,
                groups: Splice<WorkspaceGroupSnapshot>? = nil, pins: Splice<WorkspacePin>? = nil) {
        self.revision = revision
        self.baseRevision = baseRevision
        self.workspaces = workspaces
        self.groups = groups
        self.pins = pins
    }

    enum CodingKeys: String, CodingKey {
        case sessions, profiles, pins, groups, workspaces, terminals
        case baseRevision = "base_revision"
        case browserProfiles = "browser_profiles"
    }

    /// The `delta` of one `personal-changed` line; nil when it has none or it does not decode (the store refetches).
    static func decode(line: Data, decoder: JSONDecoder) -> PersonalDelta? {
        struct Payload: Decodable {
            var personalRevision: UInt64
            var delta: PersonalDelta?
            enum CodingKeys: String, CodingKey {
                case delta
                case personalRevision = "personal_revision"
            }
        }
        guard let payload = try? decoder.decode(Payload.self, from: line), var delta = payload.delta else { return nil }
        delta.revision = payload.personalRevision
        return delta
    }

    /// The change touched `list-personal` rows and so is a row change (a created workspace's row, a pin, a group
    /// edit). A delta with no rows is a personal change outside `list-personal` (the sidebar layout's own write).
    public var rowsOnly: Bool {
        sessions != nil || profiles != nil || pins != nil || groups != nil || workspaces != nil || terminals != nil
            || browserProfiles != nil
    }

    /// `base` with this delta: nil when `base` is not its base or a splice does not fit.
    public func applied(to base: PersonalState) -> PersonalState? {
        guard base.revision == baseRevision else { return nil }
        var next = base
        func splice<Row>(_ list: inout [Row], _ change: Splice<Row>?) -> Bool {
            guard let change else { return true }
            guard let spliced = change.applied(to: list) else { return false }
            list = spliced
            return true
        }
        guard splice(&next.sessions, sessions), splice(&next.profiles, profiles), splice(&next.pins, pins),
              splice(&next.groups, groups), splice(&next.workspaces, workspaces), splice(&next.terminals, terminals),
              splice(&next.browserProfiles, browserProfiles) else { return nil }
        if workspaces != nil {
            // A row placed or removed moves every later row's index (`index` is the position).
            next.workspaces = next.workspaces.enumerated().map { position, row in
                var row = row
                row.index = position
                return row
            }
        }
        next.revision = revision
        return next
    }
}
