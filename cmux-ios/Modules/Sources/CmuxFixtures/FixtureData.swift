import CmuxDomain
import Foundation

/// Made-up rows, the same on every run (no randomness), so screenshots and tests are stable.
public enum FixtureData {
    private static let chiefPreviews = [
        "The nightly is green. Two PRs are waiting on your review; I can merge the dependency bump on my own if you like.",
        "Which of the two migration plans do you want? I wrote both out with the risks.",
        "Done: the flaky list test is fixed and the build is on your phone.",
        "I started three agents on the settings rework. I'll tell you when the first PR is up.",
        "Can't reach the Mac Studio right now. I'll pick this up when it's back.",
        "Here's the summary of yesterday: 14 PRs merged, 1 revert, no incidents.",
    ]

    private static let studio = Chief.Home.mac(id: "mac-studio", name: "Ada's Mac Studio")

    /// The first rows, one per state the Chiefs list draws. Pinned Chiefs come first, as a
    /// repository lists them: the list draws those as tiles (unread with its preview bubble,
    /// typing, muted, plain), then rows that need the person, are unread, typing, muted, new
    /// (no message, no time) or long.
    private static func chiefStates(now: Date) -> [Chief] {
        func at(_ index: Int) -> Date { now.addingTimeInterval(-age(index)) }
        return [
            Chief(id: "chief-0", name: "Chief", home: studio, preview: chiefPreviews[0], lastActivity: at(0),
                  unreadCount: 2, isPinned: true, isMain: true, avatar: "C"),
            Chief(id: "chief-1", name: "Release Chief", home: studio, preview: chiefPreviews[2], lastActivity: at(1),
                  isTyping: true, isPinned: true),
            Chief(id: "chief-2", name: "Infra Chief", home: studio, preview: chiefPreviews[4], lastActivity: at(2),
                  isMuted: true, isPinned: true),
            Chief(id: "chief-3", name: "Docs Chief", home: studio, preview: chiefPreviews[5], lastActivity: at(3),
                  isPinned: true),
            Chief(id: "chief-4", name: "Design Chief", home: .cloud, preview: chiefPreviews[1], lastActivity: at(4),
                  needsYou: true),
            Chief(id: "chief-5", name: "Triage Chief", home: studio, preview: chiefPreviews[3], lastActivity: at(5),
                  unreadCount: 3),
            Chief(id: "chief-6", name: "Support Chief", home: .cloud, preview: chiefPreviews[2], lastActivity: at(6),
                  isTyping: true),
            Chief(id: "chief-7", name: "Billing Chief", home: studio, preview: chiefPreviews[5], lastActivity: at(7),
                  isMuted: true),
            Chief(id: "chief-8", name: "New Chief", home: .cloud),
            Chief(id: "chief-9", name: "Quarterly Planning and Roadmap Review Chief", home: .cloud,
                  preview: chiefPreviews[0], lastActivity: at(9), unreadCount: 1, isMuted: true),
        ]
    }

    /// `count` Chiefs, the pinned ones first and then newest first. The first few cover every row
    /// state (``chiefStates(now:)``).
    public static func chiefs(_ count: Int = 240, now: Date = .now) -> [Chief] {
        let states = chiefStates(now: now)
        return (0..<count).map { index in
            if index < states.count { return states[index] }
            return Chief(
                id: "chief-\(index)",
                name: "Chief \(index + 1)",
                home: index.isMultiple(of: 3) ? studio : .cloud,
                preview: chiefPreviews[index % chiefPreviews.count],
                lastActivity: now.addingTimeInterval(-age(index))
            )
        }
    }

    private static let workspaceNames = [
        "paged-list-rewrite", "ios-design-system", "fleet-queue", "billing-webhooks", "docs-site", "terminal-wide-view",
        "sync-engine", "onboarding", "release-1.3", "crash-triage", "browser-tabs", "voice-notes",
    ]
    private static let agents = ["Claude", "Codex", "Claude", "Gemini"]
    private static let tasks = [
        "Rewriting the list controller", "Running the test suite", "Reviewing PR #482", "Bisecting a regression",
        "Drafting the migration", "Updating snapshots",
    ]

    /// A group of the sample Mac's sidebar.
    static let cmuxGroup = WorkspaceGroup(id: "group-cmux", name: "cmux", color: "green", count: 3)
    static let experimentsGroup = WorkspaceGroup(id: "group-experiments", name: "Experiments", color: "purple", isCollapsed: true, count: 2)

    /// The first rows, one per state the Workspaces list draws, in the order a repository lists
    /// them: the ones that need the person (asking permission, with a question, just waiting),
    /// the pinned ones, then the rest (working, done, quiet with a branch, a folder, or neither,
    /// colored, with a symbol or an emoji icon, being created, unread, with the short menu, with a
    /// long name), an open group and a collapsed one.
    private static func workspaceStates(on mac: Mac, now: Date) -> [Workspace] {
        var index = 0
        func row(
            _ name: String, _ status: Workspace.Status = .idle, waiting: Workspace.Waiting? = nil, branch: String? = nil,
            directory: String? = "~/code/cmux", icon: String? = nil, colorName: String? = nil, colorHex: String? = nil,
            isPinned: Bool = false, isUnread: Bool = false, isCreating: Bool = false, group: WorkspaceGroup? = nil,
            actions: WorkspaceActions = .all
        ) -> Workspace {
            defer { index += 1 }
            return Workspace(
                id: "ws-\(index)", macID: mac.id, macName: mac.name, name: name, group: group?.name, status: status,
                lastActivity: isCreating ? nil : now.addingTimeInterval(-age(index)), tabs: tabs(index, agent: agents[index % agents.count]),
                colorHex: colorHex, colorName: colorName, isPinned: isPinned, isUnread: isUnread, waiting: waiting,
                branch: branch, directory: directory, icon: icon, isCreating: isCreating, groupDetail: group,
                actions: actions, publicID: "ws_\(String(index + 4096, radix: 16))"
            )
        }
        return [
            row("paged-list-rewrite", .needsYou(agent: "Claude", ask: "Run the database migration"), waiting: .permission,
                branch: "paged-list", icon: "apple.terminal"),
            row("billing-webhooks", .needsYou(agent: "Codex", ask: "Which retry policy do you want?"), waiting: .question, branch: "webhooks"),
            row("docs-site", .needsYou(agent: "Claude", ask: "Refactor transport layer"), branch: "main"),
            row("ios-design-system", .working(agent: "Claude", task: "Redesign the workspaces list"), branch: "tokens-v2",
                icon: "iphone", isPinned: true),
            row("release-1.3", branch: "release/1.3", colorName: "blue", isPinned: true),
            row("fleet-queue", .working(agent: "Codex", task: "Fix pricing page layout"), branch: "queue", icon: "server.rack"),
            row("crash-triage", .finished(agent: "Claude", summary: "Audit runner labels"), branch: "triage"),
            row("sync-engine", branch: "tokens-v2"),
            row("onboarding", directory: "~"),
            row("browser-tabs", directory: nil, icon: "🧪"),
            row("terminal-wide-view", branch: "main", colorHex: "#30D158"),
            row("voice-notes", directory: "~/code/voice-notes", isCreating: true),
            row("inbox-zero", branch: "main", directory: "~/code/inbox", isUnread: true),
            row("read-only-mirror", branch: "main", directory: "~/code/mirror", actions: .standard),
            row("A workspace with a name long enough that the row has to cut it short",
                .working(agent: "Gemini", task: "Bisecting a regression that only shows up on the second launch after an update"),
                branch: "bisect/second-launch"),
            row("cmux-app", .working(agent: "Claude", task: "Running the test suite"), branch: "main", group: cmuxGroup),
            row("cmux-daemon", branch: "daemon", colorName: "orange", group: cmuxGroup),
            row("cmux-web", .finished(agent: "Codex", summary: "Opened a pull request"), branch: "web", group: cmuxGroup),
            row("spike-wasm", branch: "spike/wasm", directory: "~/code/spikes", group: experimentsGroup),
            row("spike-metal", branch: "spike/metal", directory: "~/code/spikes", group: experimentsGroup),
        ]
    }

    /// `count` workspaces in the order the Workspaces list shows them (``WorkspaceRepository/list(_:)``),
    /// spread over the connected Macs, then three last known workspaces for each offline Mac. The
    /// first few cover every row state (``workspaceStates(on:now:)``).
    public static func workspaces(_ count: Int = 1200, macs: [Mac] = FixtureMacDirectory.sample, now: Date = .now) -> [Workspace] {
        let hosts = macs.filter(\.link.isConnected)
        guard !hosts.isEmpty else { return [] }
        let states = workspaceStates(on: hosts[0], now: now)
        let live = (0..<count).map { index in
            if index < states.count { return states[index] }
            let mac = hosts[index % hosts.count]
            let agent = agents[index % agents.count]
            let status: Workspace.Status = switch index % 7 {
            case 1, 2: .working(agent: agent, task: tasks[index % tasks.count])
            case 3: .finished(agent: agent, summary: "Opened a pull request")
            default: .idle
            }
            return Workspace(
                id: "ws-\(index)", macID: mac.id, macName: mac.name,
                name: "workspace-\(index + 1)",
                status: status,
                lastActivity: now.addingTimeInterval(-age(index)),
                tabs: tabs(index, agent: agent),
                colorHex: index % 11 == 0 ? "#30D158" : nil,
                branch: index % 4 == 0 ? "main" : "feature/\(index)",
                directory: "~/code/\(workspaceNames[index % workspaceNames.count])",
                actions: .all, publicID: "ws_\(String(index + 4096, radix: 16))"
            )
        }
        let lastKnown = macs.filter { !$0.link.isOnline }.flatMap { mac in
            (0..<3).map { index in
                Workspace(
                    id: "ws-\(mac.id)-\(index)", macID: mac.id, macName: mac.name, name: workspaceNames[index + 4],
                    status: index == 0 ? .working(agent: "Claude", task: tasks[0]) : .idle,
                    lastActivity: (mac.lastSeen ?? now).addingTimeInterval(-TimeInterval(index) * 3600),
                    tabs: tabs(index, agent: "Claude"), colorName: index == 1 ? "red" : nil,
                    branch: index == 2 ? nil : "main", directory: "~/code/\(workspaceNames[index + 4])"
                )
            }
        }
        return live + lastKnown
    }

    private static func tabs(_ index: Int, agent: String) -> [WorkspaceTab] {
        var tabs = [WorkspaceTab(id: "ws-\(index)-term", kind: .terminal, title: "zsh", subtitle: "~/code")]
        if index % 2 == 0 { tabs.append(WorkspaceTab(id: "ws-\(index)-chat", kind: .agentChat, title: agent, subtitle: "Agent chat")) }
        if index % 3 == 0 { tabs.append(WorkspaceTab(id: "ws-\(index)-web", kind: .browser, title: "localhost:3000", subtitle: "Preview")) }
        return tabs
    }

    /// Seconds since the row's last activity: minutes for the first rows, then hours, days, weeks.
    private static func age(_ index: Int) -> TimeInterval {
        switch index {
        case 0: 20
        case 1..<6: TimeInterval(index * 7 * 60)
        case 6..<14: TimeInterval(index * 3600)
        case 14..<40: TimeInterval(index) * 86_400 / 4
        default: TimeInterval(index) * 86_400 / 2
        }
    }
}
