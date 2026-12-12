// DEBUG and Demo builds only: the phone's own stress fleet (Settings > Developer > Stress, the
// `stress.mockAgents` switch). A paired phone gets its busy Mac from `cmux dev stress-mock`.
#if DEBUG
import Foundation

/// What the phone's stress fleet seeds and how it keeps the lists moving, decided without I/O: N
/// workspaces of Codex chats over a few Macs (each its own list) and sidebar groups, and the
/// change one activity tick makes. Seeded, so a run is repeatable. The rows are plain Codex tabs:
/// their chats come from the stress peer in CmuxMobileLive, which speaks acpmux's protocol, so
/// nothing that shows them knows they are not a Mac's.
public enum StressMockPlan {
    /// The id prefix of every seeded workspace (Clear removes exactly these).
    public static let prefix = "ws-stress-"
    /// The harness of a seeded chat: Codex, as a Mac's Codex chat is listed.
    public static let harness = "codex"
    /// The id prefix of every seeded tab.
    public static let tabPrefix = "t-stress-"
    public static let defaultCount = 500
    public static let maxCount = 4000
    /// The Mac row `index` is on: two of three on the mock data's online Mac Studio, one on its
    /// offline MacBook Pro, so the Workspaces page has a list per Mac.
    public static func mac(_ index: Int) -> String { index % 3 == 2 ? "mbp" : "mac-studio" }
    static let groupNames = ["Stress Alpha", "Stress Bravo", "Stress Charlie", "Stress Delta", "Stress Echo",
                             "Stress Foxtrot", "Stress Golf", "Stress Hotel"]
    static let colors = ["red", "green", "yellow", "purple", "cyan", "orange", "pink", "blue"]
    /// Every `looseEvery`th row is in no group.
    static let looseEvery = 10
    /// What the Codex chats are asked (the Rust mock's `content::PROMPTS`, abridged).
    public static let prompts = [
        "Fix the flaky reconnect test in the link dialer", "Add retry with backoff to the uploader",
        "Why does the sidebar jump when a row is added?", "Bump the websocket crate and fix the audit",
        "Write tests for the frame decoder", "Make the settings sheet remember its tab",
        "Profile the workspace list at 1000 rows", "Rename Session to Chat everywhere",
        "Port the diff viewer's wrap toggle", "Explain the auth refresh path",
        "Find why the build is slow on CI", "Split the godfile in the tab strip",
    ]
    static let branches = ["feature", "fix", "chore", "perf"]
    static let titles = ["api-server", "dialer", "sidebar", "uploader", "frame-codec", "settings", "list-perf",
                         "auth", "ci-speed", "tab-strip", "diff-view", "billing"]

    /// `count` workspaces over `groups` groups (1...8) and both mock Macs, each with `tabsEach`
    /// Codex tabs (the first is the one the lists show and the ticks move).
    public static func workspaces(count: Int, groups: Int = 6, seed: UInt64 = 1, now: Date = Date(), tabsEach: Int = 1) -> [Workspace] {
        let count = min(max(count, 0), maxCount)
        let groupCount = min(max(groups, 1), groupNames.count)
        var rng = StressRandom(seed: seed)
        return (0..<count).map { index in
            let mac = mac(index)
            let title = titles[index % titles.count]
            let working = rng.chance(20)
            let waiting = !working && rng.chance(6)
            let tab = WorkspaceTab(
                id: "\(tabPrefix)\(index)", kind: .agent, title: "Codex", subtitle: prompts[rng.below(prompts.count)],
                harness: harness, agentStatus: working ? .working : (waiting ? .waiting : nil),
                waitingFor: waiting ? .permission : nil)
            // More tabs take no random draw, so the first tab of a seed is the same with any `tabsEach`.
            let more = (1..<max(tabsEach, 1)).map { extra in
                WorkspaceTab(id: "\(tabPrefix)\(count * extra + index)", kind: .agent, title: "Codex",
                             subtitle: prompts[(index + extra) % prompts.count], harness: harness, agentStatus: nil, waitingFor: nil)
            }
            var workspace = Workspace(
                id: "\(prefix)\(index)", macID: mac, title: "\(title) #\(String(format: "%03d", index))",
                directory: "~/Development/\(title)", branch: "\(branches[index % branches.count])/\(title)-\(index)", tabs: [tab] + more,
                lastActivityAt: now.addingTimeInterval(-Double(rng.below(86_400))),
                needsAttention: waiting, isWorking: working, hasUnread: rng.chance(30))
            if index % looseEvery != looseEvery - 1 {
                let g = (index / 3) % groupCount
                workspace.group = MacWorkspaceGroup(id: "grp-stress-\(mac)-\(g)", name: groupNames[g], color: colors[g], index: g)
            }
            return workspace
        }
    }

    /// One tick of activity on `workspace`: an idle chat starts a turn (a new prompt, working),
    /// a working one finishes (unread) or stops on an approval (needs you), a waiting one is
    /// answered and works again.
    public static func tick(_ workspace: Workspace, rng: inout StressRandom, now: Date = Date()) -> Workspace {
        var next = workspace
        guard var tab = next.tabs.first else { return next }
        switch tab.agentStatus {
        case nil:
            tab.agentStatus = .working
            tab.subtitle = prompts[rng.below(prompts.count)]
        case .working?:
            if rng.chance(15) {
                tab.agentStatus = .waiting
                tab.waitingFor = .permission
            } else {
                tab.agentStatus = nil
                next.hasUnread = true
            }
        case .waiting?:
            tab.agentStatus = .working
            tab.waitingFor = nil
        }
        next.tabs[0] = tab
        next.isWorking = tab.agentStatus == .working
        next.needsAttention = tab.agentStatus == .waiting
        next.lastActivityAt = now
        return next
    }

    /// Whether `id` is a seeded workspace.
    public static func isSeeded(_ id: String) -> Bool { id.hasPrefix(prefix) }

    /// The acpmux session of seeded tab `tabID` (a uuid, as acpmux names a chat), nil for any other tab.
    public static func sessionID(forTab tabID: String) -> String? {
        guard tabID.hasPrefix(tabPrefix), let index = Int(tabID.dropFirst(tabPrefix.count)), index >= 0 else { return nil }
        return String(format: "0199c0de-5eed-7000-8000-%012x", index)
    }

    /// The seeded tab whose chat is acpmux session `sessionID` (``sessionID(forTab:)`` reversed).
    public static func tabID(forSession sessionID: String) -> String? {
        let head = "0199c0de-5eed-7000-8000-"
        guard sessionID.hasPrefix(head), let index = Int(sessionID.dropFirst(head.count), radix: 16) else { return nil }
        return "\(tabPrefix)\(index)"
    }
}

/// splitmix64: the same seeded numbers on every run (the Rust mock's `rng::Rng`).
public struct StressRandom: Sendable {
    private var state: UInt64

    public init(seed: UInt64) { state = seed }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// 0..<n (0 for n <= 0).
    public mutating func below(_ n: Int) -> Int { n <= 0 ? 0 : Int(next() % UInt64(n)) }

    /// True `percent` times in 100.
    public mutating func chance(_ percent: Int) -> Bool { below(100) < percent }
}
#endif
