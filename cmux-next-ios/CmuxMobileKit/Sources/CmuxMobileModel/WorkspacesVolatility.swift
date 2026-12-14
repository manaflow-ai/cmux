// DEBUG and Demo builds only: the Workspaces volatility bench's replayed Mac (verify/volatility/).
#if DEBUG
import Foundation

/// A busy Mac's workspace list under many coding agents at once, as a deterministic event stream:
/// the same profile, row count and seed give the same events in the same ticks on every run, so a
/// base and a head (today's list and P1b) see the same load.
///
/// The Mac has one sidebar: loose workspaces and 8 groups, in its order (`sidebarIndex`). Each tick
/// (20 a second) applies whole events at the profile's rates (a fractional rate carries over, so a
/// minute holds exactly `rate × 60` of each):
/// - `title`: a running agent's task text changes (the status line; same height).
/// - `start`: a turn starts on an idle or done row: working (an idle row without a branch or folder
///   grows its status line: a height change).
/// - `done`: a turn ends: done, and the Mac moves the row to the top of its group or of the loose
///   rows (`moves_to_top`, the Mac's default for a notification).
/// - `needsYou`: a turn ends asking the person: Needs You (a section change), moved to the top too.
/// - `answer`: a Needs You row is answered: working again, back in its sidebar slot.
/// - `create`: a new workspace at the top of the sidebar (the Mac's default for new workspaces).
/// - `close`: a workspace closes.
/// - `groupMove`: a workspace moves to the top of another group.
/// - `reorder`: the person drags a workspace to another place on the Mac.
///
/// Rates (verify/volatility/README.md says where each comes from): `steady` is 40 running agents,
/// `heavy` 100 with Needs You churn, creates, closes and Mac reorders, `burst` about 200 changes a
/// second in the research prototype's mix.
public struct WorkspacesVolatility {
    public enum Profile: String, CaseIterable, Sendable {
        case steady, heavy, burst
    }

    public enum Kind: String, CaseIterable, Sendable {
        case title, start, done, needsYou, answer, create, close, groupMove, reorder

        /// Whether the event changes the list's structure (rows come, go, move or change section).
        public var isStructure: Bool {
            switch self {
            case .title, .start: false
            default: true
            }
        }
    }

    /// Events a second, by kind, and how many agents run at the start.
    public struct Rates: Equatable, Sendable {
        public var agents: Int
        public var perSecond: [Kind: Double]

        public var total: Double { perSecond.values.reduce(0, +) }

        public static func of(_ profile: Profile) -> Rates {
            switch profile {
            case .steady:
                // 40 agents, each status line changing about once a second; about one turn ending a
                // second (the stress-mock Mac rig's live rate), 15% of them asking the person.
                Rates(agents: 40, perSecond: [.title: 40, .start: 0.85, .done: 0.85, .needsYou: 0.15, .answer: 0.15])
            case .heavy:
                // 100 agents; 2.5 turns ending a second (the rig's seeder default is 2 a second at 80
                // active), 30% asking the person; a workspace opened and one closed every 5 s, a group
                // move every 10 s and a Mac reorder every 5 s.
                Rates(agents: 100, perSecond: [.title: 100, .start: 1.55, .done: 1.75, .needsYou: 0.75, .answer: 0.75,
                                               .create: 0.2, .close: 0.2, .groupMove: 0.1, .reorder: 0.2])
            case .burst:
                // About 200 changes a second: 70% values, 15% moves, 7% creates, 5% closes, 3% group
                // moves, with Needs You coming and going (the research prototype's mix).
                Rates(agents: 160, perSecond: [.title: 126, .start: 8, .done: 20, .needsYou: 4, .answer: 4,
                                               .create: 12, .close: 12, .groupMove: 6, .reorder: 8])
            }
        }
    }

    /// One tick's writes: `rows`, every row this tick gave a new value (created ones too), written in
    /// place (`updateWorkspaces`) unless the structure changed: then `whole`, the Mac's whole list in
    /// sidebar order (`replaceWorkspaces`, as a tree publish lands). `changed`: the ids of `rows`.
    public struct Tick: Sendable {
        public var index: Int
        public var rows: [Workspace]
        public var whole: [Workspace]?
        public var changed: Set<String>
        public var removed: Set<String>
        public var counts: [Kind: Int]
    }

    public static let ticksPerSecond = 20.0
    public static let macID = "mac-studio"
    public static let groupCount = 8
    public static let idPrefix = "vol-"

    public let profile: Profile
    public let rates: Rates
    private var random: SplitMix
    private var carry: [Kind: Double] = [:]
    private var tickIndex = 0
    private var nextID: Int
    private var rows: [String: Workspace] = [:]
    /// Every row's id, in the order it was made (what `pick` draws from).
    private var ids: [String] = []
    /// The sidebar: loose rows and groups, in the Mac's order.
    private var sidebar: [Slot] = []
    private var groups: [MacWorkspaceGroup] = []
    private var titleSerial = 0
    private let start: Date

    private enum Slot: Equatable {
        case loose(String)
        case group(Int, [String])
    }

    /// `count` workspaces on one Mac, `rates.agents` of them working.
    public init(profile: Profile, count: Int, seed: UInt64 = 1, now: Date = Date(timeIntervalSince1970: 1_796_000_000)) {
        self.profile = profile
        self.rates = Rates.of(profile)
        // Each input through the mixer first: a seed times SplitMix's own increment would make seed 2's
        // stream seed 1's, one draw later.
        let salt = UInt64(count) << 8 | UInt64(Profile.allCases.firstIndex(of: profile) ?? 0)
        self.random = SplitMix(seed: SplitMix.mix(seed) ^ SplitMix.mix(salt ^ 0xD1B5_4A32_D192_ED03))
        self.start = now
        self.nextID = count
        let colors = ["red", "orange", "yellow", "green", "blue", "purple", "pink", "brown"]
        groups = (0..<Self.groupCount).map {
            MacWorkspaceGroup(id: "\(Self.idPrefix)grp-\($0)", name: Self.groupNames[$0], color: colors[$0], index: $0)
        }
        // A fifth of the rows loose, spread before each group; the rest in the groups, evenly.
        let loose = count / 5
        var made = 0
        for group in 0..<Self.groupCount {
            let looseHere = loose / Self.groupCount + (group < loose % Self.groupCount ? 1 : 0)
            for _ in 0..<looseHere {
                sidebar.append(.loose(makeRow(made, group: nil)))
                made += 1
            }
            let grouped = (count - loose) / Self.groupCount + (group < (count - loose) % Self.groupCount ? 1 : 0)
            var members: [String] = []
            for _ in 0..<grouped {
                members.append(makeRow(made, group: group))
                made += 1
            }
            sidebar.append(.group(group, members))
        }
        // Spread the running agents, the Needs You rows (15% of them) and some done rows over the list.
        let ids = order()
        if !ids.isEmpty {
            let agents = min(rates.agents, ids.count)
            for index in 0..<agents {
                let id = ids[(index * ids.count) / agents]
                let text = task()
                rows[id] = rows[id].map { Self.working($0, task: text) }
            }
            for index in 0..<max(1, agents * 15 / 100) where ids.count > 7 {
                let id = ids[(index * ids.count / max(1, agents * 15 / 100) + 3) % ids.count]
                if let row = rows[id], !row.isWorking { rows[id] = Self.needsYou(row) }
            }
            for index in stride(from: 5, to: ids.count, by: 7) {
                guard let row = rows[ids[index]], !row.isWorking, !row.needsAttention else { continue }
                let text = task()
                rows[ids[index]] = Self.done(row, task: text)
            }
        }
        renumber()
    }

    /// The Mac's whole list, in sidebar order (the first publish).
    public func workspaces() -> [Workspace] { order().compactMap { rows[$0] } }

    /// The next tick's events, applied.
    public mutating func tick() -> Tick {
        tickIndex += 1
        var counts: [Kind: Int] = [:]
        var changed: Set<String> = []
        var removed: Set<String> = []
        var structure = false
        for kind in Kind.allCases {
            let due = (carry[kind] ?? 0) + (rates.perSecond[kind] ?? 0) / Self.ticksPerSecond
            let whole = Int(due)
            carry[kind] = due - Double(whole)
            for _ in 0..<whole {
                guard let touched = apply(kind) else { continue }
                counts[kind, default: 0] += 1
                if kind == .close { removed.insert(touched); changed.remove(touched) } else { changed.insert(touched) }
                if kind.isStructure { structure = true }
            }
        }
        if structure {
            // Sidebar places moved: every row after a move carries its new index.
            let before = Dictionary(uniqueKeysWithValues: order().compactMap { id in rows[id].map { (id, $0.sidebarIndex) } })
            renumber()
            for (id, index) in before where rows[id]?.sidebarIndex != index { changed.insert(id) }
            return Tick(index: tickIndex, rows: changed.sorted().compactMap { rows[$0] }, whole: workspaces(), changed: changed,
                        removed: removed, counts: counts)
        }
        return Tick(index: tickIndex, rows: changed.sorted().compactMap { rows[$0] }, whole: nil, changed: changed, removed: removed,
                    counts: counts)
    }

    // MARK: Events

    private var now: Date { start.addingTimeInterval(Double(tickIndex) / Self.ticksPerSecond) }

    /// Applies one event; the row it touched, nil when none could take it.
    private mutating func apply(_ kind: Kind) -> String? {
        switch kind {
        case .title:
            guard let id = pick({ $0.isWorking }), let row = rows[id] else { return nil }
            let text = task()
            rows[id] = Self.retitled(row, task: text, now: now)
            return id
        case .start:
            guard let id = pick({ !$0.isWorking && !$0.needsAttention }), let row = rows[id] else { return nil }
            let text = task()
            rows[id] = Self.working(row, task: text, now: now)
            return id
        case .done:
            guard let id = pick({ $0.isWorking }), let row = rows[id] else { return nil }
            let text = task()
            rows[id] = Self.done(row, task: text, now: now)
            moveToTop(id)
            return id
        case .needsYou:
            guard let id = pick({ $0.isWorking }), let row = rows[id] else { return nil }
            rows[id] = Self.needsYou(row, now: now)
            moveToTop(id)
            return id
        case .answer:
            guard let id = pick({ $0.needsAttention }), let row = rows[id] else { return nil }
            let text = task()
            rows[id] = Self.working(row, task: text, now: now)
            return id
        case .create:
            let id = makeRow(nextID, group: nil)
            nextID += 1
            let text = task()
            if let row = rows[id] { rows[id] = Self.working(row, task: text, now: now) }
            sidebar.insert(.loose(id), at: 0)
            return id
        case .close:
            // Not a running agent's workspace: closing one would cut the agents' count.
            guard let id = pick({ !$0.isWorking }) else { return nil }
            remove(id)
            rows[id] = nil
            ids.removeAll { $0 == id }
            return id
        case .groupMove:
            guard let id = pick({ _ in true }) else { return nil }
            let from = groupIndex(of: id)
            var target = Int(random.next() % UInt64(Self.groupCount))
            if target == from { target = (target + 1) % Self.groupCount }
            remove(id)
            insert(id, atTopOfGroup: target)
            return id
        case .reorder:
            guard let id = pick({ _ in true }) else { return nil }
            let group = groupIndex(of: id)
            remove(id)
            if let group, let slot = sidebar.firstIndex(where: { if case .group(group, _) = $0 { true } else { false } }),
               case .group(_, var members) = sidebar[slot] {
                members.insert(id, at: members.isEmpty ? 0 : Int(random.next() % UInt64(members.count + 1)))
                sidebar[slot] = .group(group, members)
            } else {
                sidebar.insert(.loose(id), at: Int(random.next() % UInt64(sidebar.count + 1)))
            }
            return id
        }
    }

    /// A row matching `wanted`, picked at random (draws a few, then scans from a random place).
    private mutating func pick(_ wanted: (Workspace) -> Bool) -> String? {
        guard !ids.isEmpty else { return nil }
        for _ in 0..<512 {
            let id = ids[Int(random.next() % UInt64(ids.count))]
            if let row = rows[id], wanted(row) { return id }
        }
        let from = Int(random.next() % UInt64(ids.count))
        for offset in 0..<ids.count {
            let id = ids[(from + offset) % ids.count]
            if let row = rows[id], wanted(row) { return id }
        }
        return nil
    }

    /// Which of the 8 groups row `id` is in, nil when loose.
    private func groupIndex(of id: String) -> Int? {
        guard let groupID = rows[id]?.group?.id else { return nil }
        return groups.firstIndex { $0.id == groupID }
    }

    /// The Mac's `moves_to_top`: to the top of its group, or of the sidebar when loose.
    private mutating func moveToTop(_ id: String) {
        let group = groupIndex(of: id)
        remove(id)
        if let group { insert(id, atTopOfGroup: group) } else { sidebar.insert(.loose(id), at: 0) }
    }

    private mutating func remove(_ id: String) {
        for (index, slot) in sidebar.enumerated() {
            switch slot {
            case .loose(id):
                sidebar.remove(at: index)
                return
            case .group(let group, var members):
                if let at = members.firstIndex(of: id) {
                    members.remove(at: at)
                    sidebar[index] = .group(group, members)
                    return
                }
            default:
                continue
            }
        }
    }

    private mutating func insert(_ id: String, atTopOfGroup group: Int) {
        guard let slot = sidebar.firstIndex(where: { if case .group(group, _) = $0 { true } else { false } }),
              case .group(_, var members) = sidebar[slot] else { return }
        members.insert(id, at: 0)
        sidebar[slot] = .group(group, members)
        rows[id]?.group = groups[group]
    }

    private func order() -> [String] {
        sidebar.flatMap { slot -> [String] in
            switch slot {
            case .loose(let id): [id]
            case .group(_, let members): members
            }
        }
    }

    private mutating func renumber() {
        var index = 0
        for slot in sidebar {
            switch slot {
            case .loose(let id):
                rows[id]?.sidebarIndex = index
                rows[id]?.group = nil
                index += 1
            case .group(let group, let members):
                for id in members {
                    rows[id]?.sidebarIndex = index
                    rows[id]?.group = groups[group]
                    index += 1
                }
            }
        }
    }

    // MARK: Rows

    private static let groupNames = ["Ship", "Docs", "Infra", "iOS", "Web", "Research", "Fleet", "Design"]
    private static let projects = ["cmux", "cmux.com", "cmux-next-ios", "fleet", "ghostty", "release", "design system", "blog",
                                   "acpmux", "webviews", "billing", "docs"]
    private static let tasks = ["Fix pricing page", "Refactor transport layer", "Audit runner labels", "Port the dialer to Rust",
                                "Write release notes", "Speed up first paint", "Trim the Feed's rows", "Add pull to refresh",
                                "Cache the group folds", "Add backoff to the uploads", "Split the god object", "Measure the fling"]

    private mutating func makeRow(_ serial: Int, group: Int?) -> String {
        let id = "\(Self.idPrefix)\(serial)"
        let project = Self.projects[serial % Self.projects.count]
        // One row in five has no branch and no folder: idle, it is one line; working, two.
        let bare = serial % 5 == 2
        var row = Workspace(
            id: id, macID: Self.macID, title: "\(project) \(serial)", directory: bare ? "" : "~/Development/\(project)",
            branch: bare || serial % 3 == 0 ? nil : "feat-\(serial % 41)",
            tabs: [WorkspaceTab(id: "\(id)-agent", kind: .agent, title: Self.tasks[serial % Self.tasks.count],
                                harness: serial % 2 == 0 ? "codex" : "claude"),
                   WorkspaceTab(id: "\(id)-term", kind: .terminal, title: "zsh", subtitle: "~/Development/\(project)")],
            lastActivityAt: start.addingTimeInterval(-Double(serial % 400) * 90), hasUnread: false,
            colorHex: nil, icon: nil
        )
        row.activeTabID = "\(id)-agent"
        if let group { row.group = groups[group] }
        rows[id] = row
        ids.append(id)
        return id
    }

    private mutating func task() -> String {
        titleSerial += 1
        let base = Self.tasks[Int(random.next() % UInt64(Self.tasks.count))]
        return "\(base) (\(titleSerial % 97))"
    }

    private static func withAgent(_ row: Workspace, status: WorkspaceTab.AgentStatus?, task: String?) -> Workspace {
        var row = row
        if let index = row.tabs.firstIndex(where: { $0.kind == .agent }) {
            row.tabs[index].agentStatus = status
            if let task { row.tabs[index].title = task }
        }
        return row
    }

    static func working(_ row: Workspace, task: String, now: Date? = nil) -> Workspace {
        var row = withAgent(row, status: .working, task: task)
        row.isWorking = true
        row.needsAttention = false
        if let now { row.lastActivityAt = now }
        return row
    }

    static func retitled(_ row: Workspace, task: String, now: Date) -> Workspace {
        var row = withAgent(row, status: .working, task: task)
        row.lastActivityAt = now
        return row
    }

    static func done(_ row: Workspace, task: String, now: Date? = nil) -> Workspace {
        var row = withAgent(row, status: nil, task: task)
        row.isWorking = false
        row.needsAttention = false
        row.hasUnread = true
        if let now { row.lastActivityAt = now }
        return row
    }

    static func needsYou(_ row: Workspace, now: Date? = nil) -> Workspace {
        var row = withAgent(row, status: .waiting, task: nil)
        row.isWorking = false
        row.needsAttention = true
        row.hasUnread = true
        if let now { row.lastActivityAt = now }
        return row
    }

    /// splitmix64: small, fast and the same on every platform.
    struct SplitMix {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            return Self.mix(state)
        }
        /// splitmix64's finalizer: every input bit moves every output bit.
        static func mix(_ value: UInt64) -> UInt64 {
            var z = value
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}
#endif
