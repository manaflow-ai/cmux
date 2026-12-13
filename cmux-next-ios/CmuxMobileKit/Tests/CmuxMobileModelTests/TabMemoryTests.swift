import Foundation
import Testing
@testable import CmuxMobileModel

@MainActor @Suite struct TabMemoryTests {
    @Test func lastTabSurvivesARelaunch() throws {
        let url = Self.file()
        let database = WorkspaceMemoryDatabase(url: url)
        let first = AppStore.mock(tabMemory: TabMemory(database: database, account: { "user-a" }))
        let ws = first.workspaces[0]
        first.noteOpened(tabID: "t-docs", in: ws.id)
        database.flush()

        // A new store over the same database file is a relaunch: the tab on screen is
        // remembered (the relaunch restore asks for it), but a plain open no longer
        // starts there (`OpeningTabTests`).
        let relaunched = AppStore.mock(tabMemory: TabMemory(database: WorkspaceMemoryDatabase(url: url), account: { "user-a" }))
        #expect(relaunched.lastTabByWorkspace[ws.id] == "t-docs")
        #expect(relaunched.openingTab(for: relaunched.workspaces[0])?.id == "t-claude")
    }

    @Test func forgottenTabFallsBackToFirst() {
        let store = AppStore.mock(tabMemory: .inMemory(["ws-cmux": "gone"]))
        #expect(store.openingTab(for: store.workspaces[0])?.id == "t-claude")
    }

    @Test func closingTheRememberedTabRemembersItsNeighbor() {
        let store = AppStore.mock(tabMemory: .inMemory())
        store.noteOpened(tabID: "t-zsh", in: "ws-cmux")
        let next = store.removeTab("t-zsh", from: "ws-cmux")
        #expect(next?.id == "t-docs")
        #expect(store.lastTabByWorkspace["ws-cmux"] == "t-docs")
        store.removeTab("t-docs", from: "ws-cmux")
        #expect(store.lastTabByWorkspace["ws-cmux"] == "t-claude")
        store.removeTab("t-claude", from: "ws-cmux")
        #expect(store.lastTabByWorkspace["ws-cmux"] == nil)
        #expect(store.workspace(id: "ws-cmux")?.tabs.isEmpty == true)
    }

    @Test func closingAnotherTabKeepsTheRememberedOne() {
        let store = AppStore.mock(tabMemory: .inMemory())
        store.noteOpened(tabID: "t-docs", in: "ws-cmux")
        store.removeTab("t-zsh", from: "ws-cmux")
        #expect(store.lastTabByWorkspace["ws-cmux"] == "t-docs")
    }

    @Test func appendedTabsGoLast() {
        let store = AppStore.mock(tabMemory: .inMemory())
        store.appendTab(WorkspaceTab(id: "n", kind: .terminal, title: "zsh"), to: "ws-web")
        #expect(store.workspace(id: "ws-web")?.tabs.last?.id == "n")
    }
}

/// The last tabs on disk: rows of the workspace memory database, a row a workspace, under the
/// account that opened them. They were one dictionary in the preferences, written whole each time
/// a tab came on screen (Aziz, 2026-12-07: what grows with the workspace list is never written
/// to the preferences).
extension TabMemoryTests {
    /// Who is signed in, as the app's `AccountPreferences` says it.
    final class Who {
        var id: String?
        init(_ id: String? = nil) { self.id = id }
    }

    static func file() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "workspace-memory-\(UUID().uuidString)", directoryHint: .isDirectory)
            .appending(path: "memory.sqlite")
    }

    private func preferences() throws -> (UserDefaults, String) {
        let suite = "cmuxMobile.tests.\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: suite)), suite)
    }

    @Test func eachAccountHasItsOwnLastTabs() {
        let who = Who("user-a")
        let store = AppStore.mock(tabMemory: TabMemory(database: WorkspaceMemoryDatabase(url: Self.file()), account: { who.id }))
        store.noteOpened(tabID: "t-docs", in: "ws-cmux")

        // Another account signs in on this phone: none of the first one's tabs.
        who.id = "user-b"
        store.reloadTabMemory()
        #expect(store.lastTabByWorkspace.isEmpty, "one account read another's last tabs")
        store.noteOpened(tabID: "t-zsh", in: "ws-cmux")

        who.id = "user-a"
        store.reloadTabMemory()
        #expect(store.lastTabByWorkspace == ["ws-cmux": "t-docs"])
        // Nobody signed in: rows of no account.
        who.id = nil
        store.reloadTabMemory()
        #expect(store.lastTabByWorkspace.isEmpty)
    }

    /// The update from a build that kept the map in the preferences: it becomes the account's
    /// rows, it leaves the preferences, and nothing is written there again.
    @Test func anOlderBuildsLastTabsMoveToTheDatabase() throws {
        let (defaults, suite) = try preferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["ws-cmux": "t-docs", "ws-closed": "t-9"], forKey: TabMemory.olderKey)
        let url = Self.file()
        let database = WorkspaceMemoryDatabase(url: url)
        let store = AppStore.mock(tabMemory: TabMemory(database: database, account: { "user-a" }, olderIn: defaults))
        #expect(store.lastTabByWorkspace == ["ws-cmux": "t-docs", "ws-closed": "t-9"])
        #expect(defaults.object(forKey: TabMemory.olderKey) == nil, "the older build's map stayed in the preferences")

        store.noteOpened(tabID: "t-zsh", in: "ws-cmux")
        #expect(defaults.object(forKey: TabMemory.olderKey) == nil, "a tab that came on screen was written to the preferences")
        database.flush()
        let relaunched = AppStore.mock(tabMemory: TabMemory(database: WorkspaceMemoryDatabase(url: url), account: { "user-a" }, olderIn: defaults))
        #expect(relaunched.lastTabByWorkspace == ["ws-cmux": "t-zsh", "ws-closed": "t-9"])
    }

    /// The first launch after the update reads the store before it knows its account: the older
    /// build's map waits in the preferences until the account is known.
    @Test func anOlderBuildsLastTabsWaitForTheAccount() throws {
        let (defaults, suite) = try preferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["ws-cmux": "t-docs"], forKey: TabMemory.olderKey)
        let who = Who()
        let store = AppStore.mock(tabMemory: TabMemory(database: WorkspaceMemoryDatabase(url: Self.file()), account: { who.id }, olderIn: defaults))
        #expect(store.lastTabByWorkspace.isEmpty)
        #expect(defaults.dictionary(forKey: TabMemory.olderKey) != nil, "the map was taken with nobody to give it to")

        who.id = "user-a"
        store.reloadTabMemory()
        #expect(store.lastTabByWorkspace == ["ws-cmux": "t-docs"])
        #expect(defaults.object(forKey: TabMemory.olderKey) == nil)
    }

    /// An account that signed out on an older build: its map was put away with its preferences
    /// (`AccountPreferences`), and its next sign-in brings it back as its own rows.
    @Test func aSignedOutAccountsOlderLastTabsComeBackAtItsSignIn() throws {
        let (defaults, suite) = try preferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        let accounts = AccountPreferences(defaults: defaults)
        accounts.activate(userID: "user-a")
        defaults.set(["ws-cmux": "t-docs"], forKey: TabMemory.olderKey)
        accounts.stash(userID: "user-a")
        #expect(defaults.object(forKey: TabMemory.olderKey) == nil)

        let memory = TabMemory(database: WorkspaceMemoryDatabase(url: Self.file()), account: { accounts.currentUserID }, olderIn: defaults)
        let store = AppStore.mock(tabMemory: memory)
        #expect(store.lastTabByWorkspace.isEmpty)
        // Another account first: none of it is theirs.
        accounts.activate(userID: "user-b")
        store.reloadTabMemory()
        #expect(store.lastTabByWorkspace.isEmpty, "one account read another's last tabs")
        accounts.stash(userID: "user-b")

        accounts.activate(userID: "user-a")
        store.reloadTabMemory()
        #expect(store.lastTabByWorkspace == ["ws-cmux": "t-docs"])
        #expect(defaults.object(forKey: TabMemory.olderKey) == nil, "the map stayed in the preferences")
    }

    @Test func forgettingAWorkspaceRemovesItsRow() {
        let memory = TabMemory(database: WorkspaceMemoryDatabase(url: Self.file()), account: { "user-a" })
        memory.set("t-docs", for: "ws-cmux")
        memory.set("t-dev", for: "ws-web")
        memory.set(nil, for: "ws-cmux")
        #expect(memory.load() == ["ws-web": "t-dev"])
    }

    @Test func aDeletedAccountsLastTabsGo() {
        let who = Who("user-a")
        let memory = TabMemory(database: WorkspaceMemoryDatabase(url: Self.file()), account: { who.id })
        memory.set("t-docs", for: "ws-cmux")
        who.id = "user-b"
        memory.set("t-zsh", for: "ws-cmux")
        memory.forget(account: "user-a")
        #expect(memory.load() == ["ws-cmux": "t-zsh"])
        who.id = "user-a"
        #expect(memory.load().isEmpty)
    }

    /// The rows are capped per account: past the cap, the tabs opened longest ago go, and a
    /// relaunch goes on counting from where the file left off.
    @Test func pastTheCapTheTabsOpenedLongestAgoGo() {
        let url = Self.file()
        let database = WorkspaceMemoryDatabase(url: url, lastTabCap: 3)
        for index in 0..<5 { database.setLastTab("t-\(index)", workspace: "ws-\(index)", account: "user-a") }
        database.setLastTab("t-0b", workspace: "ws-0", account: "user-a") // opened again: the newest now
        database.setLastTab("t", workspace: "other", account: "user-b") // another account's row counts for that account
        #expect(database.lastTabs(account: "user-a") == ["ws-0": "t-0b", "ws-3": "t-3", "ws-4": "t-4"])

        let relaunched = WorkspaceMemoryDatabase(url: url, lastTabCap: 3)
        relaunched.setLastTab("t-9", workspace: "ws-9", account: "user-a")
        #expect(relaunched.lastTabs(account: "user-a") == ["ws-0": "t-0b", "ws-4": "t-4", "ws-9": "t-9"])
        #expect(relaunched.lastTabs(account: "user-b") == ["other": "t"])
    }

    @Test func aFileThatIsNotADatabaseIsReplaced() throws {
        let url = Self.file()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x78, count: 8_192).write(to: url)
        let database = WorkspaceMemoryDatabase(url: url)
        #expect(database.lastTabs(account: "user-a").isEmpty)
        database.setLastTab("t-docs", workspace: "ws-cmux", account: "user-a")
        database.flush()
        #expect(WorkspaceMemoryDatabase(url: url).lastTabs(account: "user-a") == ["ws-cmux": "t-docs"])
    }

    @Test func aDatabaseOfAnotherVersionIsReplaced() throws {
        let url = Self.file()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let other = try #require(SQLiteFile(url: url))
        #expect(other.run("CREATE TABLE last_tab(workspace TEXT PRIMARY KEY)"))
        other.version = WorkspaceMemoryDatabase.formatVersion + 1
        other.close()

        let database = WorkspaceMemoryDatabase(url: url)
        database.setLastTab("t-docs", workspace: "ws-cmux", account: "user-a")
        #expect(database.lastTabs(account: "user-a") == ["ws-cmux": "t-docs"])
    }
}
