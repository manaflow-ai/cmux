import Observation

/// Everything the signed-in part of the app reads and writes, for one account.
///
/// A new one is made each time an account signs in, so nothing of one account can show under
/// another: the shell rebuilds its tabs from scratch when `account.id` changes.
@MainActor
public struct AccountScope {
    public let account: Account
    public let macs: any MacDirectory
    public let chiefs: any ChiefRepository
    public let workspaces: any WorkspaceRepository
    /// The conversation with each Chief. Nil while an adapter cannot open one yet: the shell then
    /// says so on the page a Chief opens, instead of showing a conversation that does nothing.
    public let conversations: (any ChiefConversations)?

    public init(
        account: Account,
        macs: any MacDirectory,
        chiefs: any ChiefRepository,
        workspaces: any WorkspaceRepository,
        conversations: (any ChiefConversations)? = nil
    ) {
        self.account = account
        self.macs = macs
        self.chiefs = chiefs
        self.workspaces = workspaces
        self.conversations = conversations
    }
}

/// The app's ports, handed to the shell by the composition root (the app target).
///
/// The shell and the features know only this protocol and CmuxDomain. Whether the ports are live
/// (CmuxLiveBridge) or in memory (CmuxFixtures) is the composition root's choice.
@MainActor
public protocol AppEnvironment: AnyObject, Observable {
    var session: any SessionService { get }
    var build: BuildInfo { get }
    /// The signed-in account's ports. Nil while restoring or signed out.
    var scope: AccountScope? { get }
    /// True when the data is made up (the offline demo, UI tests). The shell says so on screen.
    var isSampleData: Bool { get }
}
