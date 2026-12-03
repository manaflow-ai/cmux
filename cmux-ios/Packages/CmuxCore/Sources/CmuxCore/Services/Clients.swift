import Foundation

// The app's services, each a small value of closures. A feature takes only the clients it uses,
// so it can be built, previewed and tested with any implementation: the live link to a Mac, the
// sample data in `Preview/`, or a test's own closures.

/// Who is signed in.
public enum SessionState: Sendable, Hashable {
    case signedOut
    case signedIn(Account)
}

/// Sign-in and sign-out.
public struct SessionClient: Sendable {
    /// The session restored at launch.
    public var restore: @Sendable () async -> SessionState
    /// Sends a sign-in code to an email address.
    public var requestCode: @Sendable (_ email: String) async throws -> Void
    /// Trades the emailed code for a session.
    public var verifyCode: @Sendable (_ email: String, _ code: String) async throws -> Account
    public var signOut: @Sendable () async -> Void

    public init(
        restore: @escaping @Sendable () async -> SessionState,
        requestCode: @escaping @Sendable (String) async throws -> Void,
        verifyCode: @escaping @Sendable (String, String) async throws -> Account,
        signOut: @escaping @Sendable () async -> Void
    ) {
        self.restore = restore
        self.requestCode = requestCode
        self.verifyCode = verifyCode
        self.signOut = signOut
    }
}

/// The person's teams and the Macs in them.
public struct DirectoryClient: Sendable {
    public var teams: @Sendable () async throws -> [Team]
    public var macs: @Sendable () async throws -> [Mac]

    public init(teams: @escaping @Sendable () async throws -> [Team], macs: @escaping @Sendable () async throws -> [Mac]) {
        self.teams = teams
        self.macs = macs
    }
}

/// Home's conversations.
public struct ConversationsClient: Sendable {
    public var list: @Sendable () async throws -> [Conversation]

    public init(list: @escaping @Sendable () async throws -> [Conversation]) {
        self.list = list
    }
}

/// Workspaces on the person's Macs.
public struct WorkspacesClient: Sendable {
    public var list: @Sendable () async throws -> [Workspace]

    public init(list: @escaping @Sendable () async throws -> [Workspace]) {
        self.list = list
    }
}

/// The Feed.
public struct FeedClient: Sendable {
    public var list: @Sendable () async throws -> [FeedItem]
    public var markRead: @Sendable (_ id: FeedItem.ID, _ isRead: Bool) async throws -> Void

    public init(
        list: @escaping @Sendable () async throws -> [FeedItem],
        markRead: @escaping @Sendable (FeedItem.ID, Bool) async throws -> Void
    ) {
        self.list = list
        self.markRead = markRead
    }
}

/// Every client, handed to the app shell once at launch.
public struct Dependencies: Sendable {
    public var session: SessionClient
    public var directory: DirectoryClient
    public var conversations: ConversationsClient
    public var workspaces: WorkspacesClient
    public var feed: FeedClient
    /// True when the clients serve sample data: the app says so in Settings.
    public var isSampleData: Bool

    public init(
        session: SessionClient,
        directory: DirectoryClient,
        conversations: ConversationsClient,
        workspaces: WorkspacesClient,
        feed: FeedClient,
        isSampleData: Bool
    ) {
        self.session = session
        self.directory = directory
        self.conversations = conversations
        self.workspaces = workspaces
        self.feed = feed
        self.isSampleData = isSampleData
    }
}
