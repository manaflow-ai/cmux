import Foundation

extension CmuxWidgetSnapshot {
    /// A full snapshot for previews, tests and the app's mock mode: two Macs, agents in every
    /// state, open PRs with each check result, and questions waiting.
    public static func sample(now: Date = Date()) -> CmuxWidgetSnapshot {
        func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
        return CmuxWidgetSnapshot(
            takenAt: now,
            connected: true,
            macs: ["Studio", "MacBook Pro"],
            workspaces: [
                .init(id: "w1", name: "cmux-next", mac: "Studio", branch: "feat/ios-widgets",
                      pullRequest: .init(number: 58412, title: "iOS Agent Widgets", state: "open", checks: "pending", url: "https://github.com/manaflow-ai/cmux/pull/58412"),
                      unread: 2, agents: 2, updatedAt: ago(3)),
                .init(id: "w2", name: "billing", mac: "Studio", branch: "fix/proration",
                      pullRequest: .init(number: 58377, title: "Prorate plan changes", state: "open", checks: "failing"),
                      unread: 1, agents: 1, updatedAt: ago(12)),
                .init(id: "w3", name: "website", mac: "MacBook Pro", branch: "docs/widgets",
                      pullRequest: .init(number: 58290, title: "Widgets docs page", state: "open", checks: "passing"),
                      unread: 0, agents: 1, updatedAt: ago(40)),
                .init(id: "w4", name: "terminal-perf", mac: "MacBook Pro", branch: "perf/scrollback",
                      pullRequest: .init(number: 58105, title: "Scrollback window", state: "draft", checks: "passing"),
                      unread: 0, agents: 1, updatedAt: ago(95)),
                .init(id: "w5", name: "dotfiles", mac: "Studio", branch: "main", unread: 0, agents: 0, updatedAt: ago(300)),
            ],
            agents: [
                .init(id: "a1", name: "Widget runtime", kind: "claude", state: "running", workspace: "cmux-next", mac: "Studio", lastMessage: "Running the JSC sandbox tests…", updatedAt: ago(1)),
                .init(id: "a2", name: "Proration fix", kind: "codex", state: "waiting", workspace: "billing", mac: "Studio", lastMessage: "Can I run the migration on staging?", updatedAt: ago(4)),
                .init(id: "a3", name: "Docs page", kind: "claude", state: "running", workspace: "website", mac: "MacBook Pro", lastMessage: "Writing the screenshots section", updatedAt: ago(6)),
                .init(id: "a4", name: "Scrollback bench", kind: "codex", state: "done", workspace: "terminal-perf", mac: "MacBook Pro", lastMessage: "p50 down 38% on the 10k-line bench", updatedAt: ago(22)),
                .init(id: "a5", name: "Chief", kind: "chief", state: "idle", mac: "Studio", lastMessage: "All quiet.", updatedAt: ago(60)),
                .init(id: "a6", name: "Flaky test hunt", kind: "claude", state: "failed", workspace: "cmux-next", mac: "Studio", lastMessage: "Simulator didn't boot", updatedAt: ago(75)),
            ],
            notifications: [
                .init(id: "n1", title: "Proration fix", body: "Can I run the migration on staging?", kind: "permission", at: ago(4)),
                .init(id: "n2", title: "Widget runtime", body: "Keep the 1.5 s deadline or raise it to 3 s?", kind: "question", at: ago(9)),
                .init(id: "n3", title: "Scrollback bench", body: "Finished: p50 down 38%", kind: "completed", at: ago(22)),
                .init(id: "n4", title: "Docs page", body: "Which screenshot should lead the page?", kind: "question", at: ago(31)),
            ]
        )
    }
}
