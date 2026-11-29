/// What a window's sidebar shows while its machines are still loading
/// (snapshot-first launch): the live sections, with each section that is
/// still loading and has no rows filled from the window's saved sidebar
/// (`SidebarRowState.stale`), or, for another machine, with placeholder
/// rows when nothing was saved. While the app is launching, saved sections the live sidebar
/// does not list yet (pinned, Cloud machines before the machine list
/// arrives) keep their place. A section whose machine has not loaded its rows
/// yet (`unloaded`) is still loading, after the launch too: its saved rows
/// never give way to an empty section before the live ones. A section that
/// stopped loading spends its saved rows, so they never come back later. A section given placeholders
/// at launch keeps them through the launch grace period. Once the launch has
/// settled, an empty or unavailable machine section stays empty until live
/// workspaces arrive. The bars wait out `grace` first, so a machine that
/// connects at once never shows them.
public struct SidebarSeed {
    /// Placeholder rows in a loading section with nothing saved, shown from
    /// the launch only (never on a later Cloud reconnect).
    static let placeholderCount = 3

    public private(set) var sections: [SidebarSection]
    /// Once the launch has settled, a later reconnect must not resurrect the
    /// launch-only placeholder bars.
    private var settled = false
    /// A failed first connection is terminal for this seed. If a transient
    /// status callback still says `connecting`, it must not re-arm the bars.
    private var suppressedSections: Set<String> = []
    public let grace: SidebarPlaceholderGrace
    /// Keeps automatic connection labels quiet while retaining the saved rows (`holdingConnectingLabels`).
    public let connecting: SidebarPlaceholderGrace

    public init(sections: [SidebarSection] = [], grace: SidebarPlaceholderGrace = SidebarPlaceholderGrace(),
                connecting: SidebarPlaceholderGrace = SidebarPlaceholderGrace(wait: SidebarPlaceholderGrace.connectingDelay)) {
        self.sections = sections
        self.grace = grace
        self.connecting = connecting
    }

    /// `live` with loading sections filled in. `launching` is true until the
    /// app restored its windows (or the local daemon is unavailable).
    /// `failed` lists machines whose first connection gave up while their
    /// header still says connecting: their placeholders end and do not
    /// reappear during a later connecting callback.
    /// `unloaded` lists machines whose rows have not been loaded yet (no first tree from their daemon).
    /// Decided by `sidebar_rules` `seed_merge` (cmux-layout-reducer); the grace waits and the rows stay here.
    public mutating func merge(_ live: [SidebarSection], launching: Bool, failed: Set<MachineID> = [],
                               unloaded: Set<MachineID> = []) -> [SidebarSection] {
        struct State: Codable { var saved: [String]; var settled: Bool; var suppressed: [String] }
        struct Request: Encodable {
            let rule = "seed_merge"
            let state: State
            let live: [Wire]
            let launching: Bool
            let failed: [String]
            let unloaded: [String]
        }
        struct Step: Decodable { let reset_grace: Bool; let fill: String }
        struct Entry: Decodable { let live: Int?; let saved: String? }
        struct Plan: Decodable { let state: State; let settle_now: Bool; let steps: [Step]; let order: [Entry]; let keep_listed: Bool }
        let request = Request(state: State(saved: sections.map { Self.key($0.id) }, settled: settled,
                                           suppressed: suppressedSections.sorted()),
                              live: live.map(Wire.init), launching: launching, failed: failed.map(\.rawValue),
                              unloaded: unloaded.map(\.rawValue))
        guard let plan = RustSidebarClient.call("sidebar_rules", request, as: Plan.self), plan.steps.count == live.count else {
            return live
        }
        // Cancel a pending grace callback before it can repopulate rows from the launch-only projection.
        if plan.settle_now { grace.keep([]) }
        let saved = Dictionary(sections.map { (Self.key($0.id), $0) }, uniquingKeysWith: { first, _ in first })
        var filled: [SidebarSection] = []
        for (section, step) in zip(live, plan.steps) {
            if step.reset_grace { grace.reset(section.id) }
            var shown = section
            switch step.fill {
            case "saved":
                if let saved = saved[Self.key(section.id)] { shown.nodes = saved.nodes }
            case "placeholders_if_allowed":
                // Only another machine shows placeholder bars: this Mac's daemon answers within the launch,
                // so its section stays empty until its rows come, never a loading look (Lawrence 2026-10-16).
                if let machine = section.machine, grace.allows(section.id) {
                    shown.nodes = Self.placeholders(machine: machine.id).map(SidebarNode.workspace)
                }
            default:
                break
            }
            filled.append(shown)
        }
        settled = plan.state.settled
        suppressedSections = Set(plan.state.suppressed)
        sections = plan.state.saved.compactMap { saved[$0] }
        let result: [SidebarSection] = plan.order.compactMap { entry in
            if let index = entry.live { return filled.indices.contains(index) ? filled[index] : nil }
            return entry.saved.flatMap { saved[$0] }
        }
        if plan.keep_listed { grace.keep(Set(live.map(\.id))) }
        return result
    }

    /// Whether a launch shows the sidebar now (`LaunchReveal`'s `.sidebar`): once `shown` has
    /// real rows, or when no saved rows stand in for them (a fresh profile, or a saved sidebar
    /// with no workspaces: what is drawn is what was saved), so a launch never draws glass
    /// alone where the sidebar goes (`sidebar_rules` `seed_ready`).
    public func isReadyForReveal(_ shown: [SidebarSection], launching: Bool) -> Bool {
        struct Request: Encodable { let rule = "seed_ready"; let launching: Bool; let saved_has_rows: Bool; let shown_has_real_rows: Bool }
        struct Reply: Decodable { let ready: Bool }
        let request = Request(launching: launching, saved_has_rows: !sections.allSatisfy(\.workspaces.isEmpty),
                              shown_has_real_rows: shown.contains { $0.workspaces.contains { $0.rowState != .placeholder } })
        return RustSidebarClient.call("sidebar_rules", request, as: Reply.self)?.ready ?? true
    }

    /// The local machine (and the pinned area, which holds its rows) loads
    /// until the launch ends; another machine while it connects (`sidebar_rules` `seed_loading`).
    static func isLoading(_ section: SidebarSection, launching: Bool) -> Bool {
        struct Request: Encodable { let rule = "seed_loading"; let section: Wire; let launching: Bool }
        struct Reply: Decodable { let loading: Bool }
        return RustSidebarClient.call("sidebar_rules", Request(section: Wire(section), launching: launching), as: Reply.self)?.loading
            ?? launching
    }

    /// A section's id on the `sidebar_rules` wire.
    static func key(_ id: SectionID) -> String {
        switch id {
        case .pinned: "pinned"
        case let .machine(machine): "machine:\(machine.rawValue)"
        case let .custom(section): "custom:\(section)"
        }
    }

    /// A live section on the `sidebar_rules` wire.
    private struct Wire: Encodable {
        struct Machine: Encodable { let id: String; let local: Bool; let status: String; let needs_attention: Bool }
        let id: String
        let machine: Machine?
        let has_workspaces: Bool

        init(_ section: SidebarSection) {
            id = SidebarSeed.key(section.id)
            machine = section.machine.map {
                Machine(id: $0.id.rawValue, local: $0.kind == .local, status: $0.status.rawValue, needs_attention: $0.status.needsAttention)
            }
            has_workspaces = !section.workspaces.isEmpty
        }
    }

    /// Placeholder rows of machine `machine`; their ids never collide with
    /// a daemon workspace id.
    static func placeholders(machine: MachineID) -> [SidebarWorkspace] {
        (0..<placeholderCount).map { index in
            SidebarWorkspace(id: WorkspaceID("placeholder:\(machine.rawValue):\(index)"), machineID: machine, title: "",
                             rowState: .placeholder)
        }
    }
}
