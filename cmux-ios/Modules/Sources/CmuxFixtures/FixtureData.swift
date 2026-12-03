import CmuxDomain
import Foundation

/// Made-up rows, the same on every run (no randomness), so screenshots and tests are stable.
public enum FixtureData {
    private static let chiefNames = ["Chief", "Release Chief", "Infra Chief", "Docs Chief", "Design Chief", "Triage Chief"]
    private static let chiefPreviews = [
        "The nightly is green. Two PRs are waiting on your review; I can merge the dependency bump on my own if you like.",
        "Which of the two migration plans do you want? I wrote both out with the risks.",
        "Done: the flaky list test is fixed and the build is on your phone.",
        "I started three agents on the settings rework. I'll tell you when the first PR is up.",
        "Can't reach the Mac Studio right now. I'll pick this up when it's back.",
        "Here's the summary of yesterday: 14 PRs merged, 1 revert, no incidents.",
    ]

    /// `count` Chiefs, newest first. The first few cover every row state.
    public static func chiefs(_ count: Int = 240, now: Date = .now) -> [Chief] {
        (0..<count).map { index in
            Chief(
                id: "chief-\(index)",
                name: index < chiefNames.count ? chiefNames[index] : "Chief \(index + 1)",
                home: index.isMultiple(of: 3) ? .mac(id: "mac-studio", name: "Ada's Mac Studio") : .cloud,
                preview: index == 4 ? nil : chiefPreviews[index % chiefPreviews.count],
                lastActivity: now.addingTimeInterval(-age(index)),
                unreadCount: index == 0 ? 3 : (index == 2 ? 1 : 0),
                needsYou: index == 1,
                isTyping: index == 3,
                isMuted: index == 5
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

    /// `count` workspaces, most recent activity first, spread over the connected Macs. The first
    /// few cover every status.
    public static func workspaces(_ count: Int = 1200, macs: [Mac] = FixtureMacDirectory.sample, now: Date = .now) -> [Workspace] {
        let hosts = macs.filter(\.link.isConnected)
        guard !hosts.isEmpty else { return [] }
        return (0..<count).map { index in
            let mac = hosts[index % hosts.count]
            let agent = agents[index % agents.count]
            let status: Workspace.Status = switch index % 7 {
            case 0: .needsYou(agent: agent, ask: "Allow \(agent) to run the migration?")
            case 1, 2: .working(agent: agent, task: tasks[index % tasks.count])
            case 3: .finished(agent: agent, summary: "Opened a pull request")
            default: .idle
            }
            return Workspace(
                id: "ws-\(index)", macID: mac.id, macName: mac.name,
                name: index < workspaceNames.count ? workspaceNames[index] : "workspace-\(index + 1)",
                group: index % 5 == 0 ? "cmux" : nil,
                status: status,
                lastActivity: now.addingTimeInterval(-age(index)),
                tabs: tabs(index, agent: agent),
                colorHex: index % 11 == 0 ? "#30D158" : nil
            )
        }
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
