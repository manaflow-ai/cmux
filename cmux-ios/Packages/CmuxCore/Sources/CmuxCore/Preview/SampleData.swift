import Foundation

/// Sample data for previews, tests and the first builds of the app, before the live link lands.
public enum SampleData {
    public static let account = Account(id: "acct-1", name: "Aziz Albahar", email: "aziz@example.com")

    public static let teams = [
        Team(id: "personal", name: "Personal", colorHex: "#8E8E93", isPersonal: true),
        Team(id: "manaflow", name: "Manaflow", colorHex: "#0A84FF"),
        Team(id: "sideproject", name: "Side Project", colorHex: "#5E5CE6", glyph: "🚀"),
    ]

    public static let macs = [
        Mac(id: "mbp", name: "Aziz's MacBook Pro", teamID: "manaflow", isOnline: true),
        Mac(id: "mini", name: "Mac mini", teamID: "manaflow", isOnline: true),
        Mac(id: "studio", name: "Studio", teamID: "personal", isOnline: false),
    ]

    public static func conversations(now: Date = .now) -> [Conversation] {
        [
            Conversation(id: "chief", title: "Chief", preview: "Three agents finished overnight. One needs a decision on the migration.", kind: .chief, isPinned: true, isUnread: true, updatedAt: now.addingTimeInterval(-120)),
            Conversation(id: "c1", title: "Fix the flaky login test", preview: "The retry was masking a race in the token refresh. Patched and green on five runs.", kind: .agent, isPinned: false, isUnread: true, updatedAt: now.addingTimeInterval(-900)),
            Conversation(id: "c2", title: "Design system audit", preview: "Listed every one-off color and the token each should use.", kind: .agent, isPinned: false, isUnread: false, updatedAt: now.addingTimeInterval(-5400)),
            Conversation(id: "c3", title: "Release notes for 1.2", preview: "Draft is ready for a read.", kind: .agent, isPinned: false, isUnread: false, updatedAt: now.addingTimeInterval(-86400)),
            Conversation(id: "c4", title: "Bump the Rust toolchain", preview: "Two crates need a lint fix first.", kind: .agent, isPinned: false, isUnread: false, updatedAt: now.addingTimeInterval(-172_800)),
        ]
    }

    public static func workspaces(now: Date = .now) -> [Workspace] {
        [
            Workspace(id: "w1", title: "cmux", macID: "mbp", detail: "~/Development/cmux · feat-ios-rebuild", activity: .working, tabCount: 4, isUnread: false, updatedAt: now.addingTimeInterval(-60)),
            Workspace(id: "w2", title: "api", macID: "mbp", detail: "~/Development/api · main", activity: .needsYou, tabCount: 2, isUnread: true, updatedAt: now.addingTimeInterval(-600)),
            Workspace(id: "w3", title: "docs", macID: "mini", detail: "~/Sites/docs · main", activity: .finished, tabCount: 1, isUnread: true, updatedAt: now.addingTimeInterval(-3600)),
            Workspace(id: "w4", title: "infra", macID: "mini", detail: "~/Development/infra · deploy-fix", activity: .failed, tabCount: 3, isUnread: false, updatedAt: now.addingTimeInterval(-7200)),
            Workspace(id: "w5", title: "scratch", macID: "mbp", detail: "~/tmp", activity: .idle, tabCount: 1, isUnread: false, updatedAt: now.addingTimeInterval(-90000)),
        ]
    }

    public static func feed(now: Date = .now) -> [FeedItem] {
        [
            FeedItem(id: "f1", title: "Allow `git push`?", detail: "Claude wants to push feat-ios-rebuild to origin.", workspaceTitle: "cmux", kind: .needsYou, isRead: false, date: now.addingTimeInterval(-90)),
            FeedItem(id: "f2", title: "Which database should the migration target?", detail: "Staging has two candidates.", workspaceTitle: "api", kind: .needsYou, isRead: false, date: now.addingTimeInterval(-600)),
            FeedItem(id: "f3", title: "Docs build finished", detail: "42 pages, no broken links.", workspaceTitle: "docs", kind: .finished, isRead: false, date: now.addingTimeInterval(-3600)),
            FeedItem(id: "f4", title: "Deploy failed", detail: "terraform apply exited 1: quota exceeded in us-east-1.", workspaceTitle: "infra", kind: .failed, isRead: true, date: now.addingTimeInterval(-7200)),
            FeedItem(id: "f5", title: "Tests passed", detail: "318 passed, 0 failed.", workspaceTitle: "cmux", kind: .finished, isRead: true, date: now.addingTimeInterval(-10800)),
        ]
    }
}

extension Dependencies {
    /// Sample data behind every client, with a short delay so loading states show.
    /// `startsSignedIn` picks what `restore` returns.
    public static func sample(startsSignedIn: Bool = false, delay: Duration = .milliseconds(350)) -> Dependencies {
        let read = ReadStore()
        return Dependencies(
            session: SessionClient(
                restore: { startsSignedIn ? .signedIn(SampleData.account) : .signedOut },
                requestCode: { _ in try await Task.sleep(for: delay) },
                verifyCode: { email, _ in
                    try await Task.sleep(for: delay)
                    return Account(id: SampleData.account.id, name: SampleData.account.name, email: email)
                },
                signOut: {}
            ),
            directory: DirectoryClient(
                teams: { try await Task.sleep(for: delay); return SampleData.teams },
                macs: { try await Task.sleep(for: delay); return SampleData.macs }
            ),
            conversations: ConversationsClient(list: { try await Task.sleep(for: delay); return SampleData.conversations() }),
            workspaces: WorkspacesClient(list: { try await Task.sleep(for: delay); return SampleData.workspaces() }),
            feed: FeedClient(
                list: {
                    try await Task.sleep(for: delay)
                    return await read.apply(to: SampleData.feed())
                },
                markRead: { id, isRead in await read.set(id, isRead) }
            ),
            isSampleData: true
        )
    }
}

/// The sample Feed's read marks, so a change survives a reload.
private actor ReadStore {
    private var overrides: [FeedItem.ID: Bool] = [:]

    func set(_ id: FeedItem.ID, _ isRead: Bool) {
        overrides[id] = isRead
    }

    func apply(to items: [FeedItem]) -> [FeedItem] {
        items.map { item in
            var item = item
            if let isRead = overrides[item.id] { item.isRead = isRead }
            return item
        }
    }
}
