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
    /// `settled`: once the launch has settled, a later reconnect must not resurrect the launch-only placeholder bars.
    /// `suppressed`: a failed first connection is terminal for this seed; a transient `connecting` callback must not
    /// re-arm the bars. Its `saved` is filled from `sections` at each merge.
    private var state = RustSidebarRules.SeedState()
    /// The last `seed_merge` request and its plan. The rule is a pure function of the request and every sidebar
    /// show asks it, mostly with nothing changed; an equal request reuses the plan instead of a JSON round trip
    /// through `cmux_layout_reducer_json` on the main thread (field hang a2c77fb9fe).
    private var seedMemo: (request: SeedRequest, plan: RustSidebarRules.SeedPlan)?
    struct SeedRequest: Equatable {
        var state: RustSidebarRules.SeedState, live: [RustSidebarRules.SeedSection], launching: Bool, failed: [String], unloaded: [String]
    }
    /// How many `seed_merge` calls reached Rust (tests).
    private(set) var seedRustCalls = 0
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
    public mutating func merge(_ live: [SidebarSection], launching: Bool, failed: Set<MachineID> = [],
                               unloaded: Set<MachineID> = []) -> [SidebarSection] {
        var request = RustSidebarRules.Request("seed_merge")
        state.saved = sections.map { RustSidebarRules.key($0.id) }
        request.state = state
        request.launching = launching
        request.failed = failed.map(\.rawValue).sorted()
        request.unloaded = unloaded.map(\.rawValue).sorted()
        request.live = live.map { section in
            .init(id: RustSidebarRules.key(section.id), machine: section.machine.map {
                .init(id: $0.id.rawValue, local: $0.kind == .local, status: $0.status.rawValue, needs_attention: $0.status.needsAttention)
            }, has_workspaces: !section.workspaces.isEmpty)
        }
        let key = SeedRequest(state: state, live: request.live ?? [], launching: launching, failed: request.failed ?? [],
                              unloaded: request.unloaded ?? [])
        let plan: RustSidebarRules.SeedPlan
        if let memo = seedMemo, memo.request == key {
            plan = memo.plan
        } else {
            seedRustCalls += 1
            guard let answer = RustSidebarRules.seed(request) else { return live }
            seedMemo = (key, answer)
            plan = answer
        }
        guard plan.steps.count == live.count else { return live }
        // Cancel a pending grace callback before it can repopulate rows from the launch-only projection.
        if plan.settle_now { grace.keep([]) }
        var filled = live
        for (index, step) in plan.steps.enumerated() {
            if step.reset_grace { grace.reset(live[index].id) }
            switch step.fill {
            case "saved":
                if let saved = sections.first(where: { $0.id == live[index].id }) { filled[index].nodes = saved.nodes }
            case "placeholders_if_allowed":
                // Only another machine shows placeholder bars: this Mac's daemon answers within the launch,
                // so its section stays empty until its rows come, never a loading look (Lawrence 2026-10-16).
                if let machine = live[index].machine, grace.allows(live[index].id) {
                    filled[index].nodes = Self.placeholders(machine: machine.id).map(SidebarNode.workspace)
                }
            default:
                break
            }
        }
        let byID = Dictionary(sections.map { (RustSidebarRules.key($0.id), $0) }, uniquingKeysWith: { first, _ in first })
        var result: [SidebarSection] = []
        for entry in plan.order {
            if let index = entry.live { result.append(filled[index]) } else if let id = entry.saved, let saved = byID[id] { result.append(saved) }
        }
        sections = plan.state.saved.compactMap { byID[$0] }
        state = plan.state
        if plan.keep_listed { grace.keep(Set(live.map(\.id))) }
        return result
    }

    /// Whether a launch shows the sidebar now (`LaunchReveal`'s `.sidebar`): once `shown` has
    /// real rows, or when no saved rows stand in for them (a fresh profile, or a saved sidebar
    /// with no workspaces: what is drawn is what was saved), so a launch never draws glass
    /// alone where the sidebar goes.
    public func isReadyForReveal(_ shown: [SidebarSection], launching: Bool) -> Bool {
        !launching || sections.allSatisfy(\.workspaces.isEmpty) || shown.contains { $0.workspaces.contains { $0.rowState != .placeholder } }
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
