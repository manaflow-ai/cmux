import Foundation

/// Where the last-used tab per workspace is kept on this device. The app keeps a row per
/// workspace in the workspace memory database, under the signed-in account
/// (`WorkspaceMemoryDatabase`); tests use an in-memory store.
///
/// It was one dictionary in `UserDefaults`, written whole each time a tab came on screen, and it
/// grows with every workspace opened on the phone (Aziz, 2026-12-07: what grows with the
/// workspace list is never written to the preferences). A change is one row now.
public final class TabMemory: @unchecked Sendable {
    private let lock = NSLock()
    private let read: () -> [String: String]
    private let write: (_ workspaceID: String, _ tabID: String?) -> Void
    private let forgetAccount: (String) -> Void

    /// `set`: remembers the tab for the workspace; a nil tab forgets the workspace.
    public init(load: @escaping () -> [String: String], set: @escaping (_ workspaceID: String, _ tabID: String?) -> Void,
                forget: @escaping (_ account: String) -> Void = { _ in }) {
        read = load
        write = set
        forgetAccount = forget
    }

    public func load() -> [String: String] { lock.withLock { read() } }

    /// Remembers `tabID` as the workspace's last tab (nil: forgets the workspace). One row.
    public func set(_ tabID: String?, for workspaceID: String) { lock.withLock { write(workspaceID, tabID) } }

    /// The account is deleted: what was kept under it goes.
    public func forget(account: String) { lock.withLock { forgetAccount(account) } }

    /// The key builds before the database kept the whole map under, in `UserDefaults`.
    public static let olderKey = "cmuxMobile.lastTabByWorkspace"

    /// Rows of `database` under the account `account` names when it is asked (nobody signed in:
    /// rows of no account, which no account reads).
    ///
    /// `older`: where an older build kept the map. While an account is live there, the map is its
    /// own (`AccountPreferences`): a load adds it to the account's rows and removes it from there.
    public convenience init(database: WorkspaceMemoryDatabase, account: @escaping () -> String?, olderIn older: UserDefaults? = nil) {
        self.init(
            load: { () -> [String: String] in
                let user = account() ?? ""
                if let older, !user.isEmpty, older.object(forKey: TabMemory.olderKey) != nil {
                    let kept = older.dictionary(forKey: TabMemory.olderKey) as? [String: String] ?? [:]
                    if kept.isEmpty || database.addLastTabs(kept, account: user) { older.removeObject(forKey: TabMemory.olderKey) }
                }
                return database.lastTabs(account: user)
            },
            set: { workspaceID, tabID in database.setLastTab(tabID, workspace: workspaceID, account: account() ?? "") },
            forget: { database.forgetLastTabs(account: $0) })
    }

    /// The app's store: survives relaunches.
    public static let standard = TabMemory(database: .standard, account: { AccountPreferences.standard.currentUserID }, olderIn: .standard)

    /// A fresh store that forgets everything at deinit.
    public static func inMemory(_ initial: [String: String] = [:]) -> TabMemory {
        var map = initial
        return TabMemory(load: { map }, set: { map[$0] = $1 })
    }
}

extension AppStore {
    /// Reads the last tabs again, for the account that is signed in now. The store reads them
    /// once when it is made, which is before a launch knows its account: a sign-in, and the first
    /// launch after a build that kept them in the preferences, end here.
    public func reloadTabMemory() {
        let loaded = tabMemory.load()
        if loaded != lastTabByWorkspace { lastTabByWorkspace = loaded }
    }
}
